import Foundation

/// Result of a materialization run.
public struct MaterializeResult: Sendable, Equatable {
    /// Frames that have a crop after the run — cache hits INCLUDED.
    public var succeeded: Int = 0
    public var failed: Int = 0
    public var skippedCloud: Int = 0
    /// The subset of `succeeded` that was already on disk before the run.
    public var cached: Int = 0
    /// Crops this run actually rendered (0 = a pure cache-hit resume).
    public var newlyRendered: Int { succeeded - cached }
    /// Count of outcomes/errors (diagnostics; includes "ok"/"inCloud").
    public var failureReasons: [String: Int] = [:]
    public init() {}
}

/// What happened to one frame in a materialization run.
public enum MaterializeOutcome: Sendable, Equatable {
    /// The frame has its crop: rendered now, or already on disk (`cached`).
    case ok(cached: Bool)
    /// The original is only in iCloud and was not downloaded.
    case inCloud
    /// Loading or rendering failed; the text says why.
    case failed(String)
}

/// One finished frame, as `CropCache.materialize` reports it.
public struct MaterializeProgress: Sendable {
    /// Frames finished so far, this one included.
    public let done: Int
    public let total: Int
    /// Running totals, snapshotted when this frame finished.
    public let running: MaterializeResult
    public let frame: Frame
    /// This frame's own outcome. Use it, not the change in `running` since
    /// the last report: workers report concurrently, so reports can reach
    /// another thread out of order.
    public let outcome: MaterializeOutcome
}

/// One per-frame materialization outcome line (JSONL log entry).
public struct MaterializeLogEntry: Codable {
    public let ts: Double
    public let faceUUID: String
    public let assetUUID: String
    public let dateUNIX: Double
    public let outcome: String   // "ok" | "failed" | "inCloud" | "unavailable"
    public let error: String?
}

/// Versioned on-disk format of a landmark sidecar next to a raw crop.
/// `version` future-proofs the file: a format change ships as version 2,
/// and older decoders simply treat unreadable sidecars as cache misses.
public struct LandmarkSidecar: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public let version: Int
    public let points: [CGPoint]
    public init(version: Int = LandmarkSidecar.currentVersion, points: [CGPoint]) {
        self.version = version
        self.points = points
    }
}

/// Dense landmark sidecar (morphs use FacePoints) written by tools/mp_realign.py --dense-root:
/// MediaPipe FaceMesh points 0..467 (478 minus the two iris sets — iris
/// must not warp with the eye), crop-pixel space, y-down. Consumed by the
/// morph mesh (player + exporter) for nostril/mouth/brow-grade
/// correspondence; falls back to the 76-pt Vision sidecar when absent.
public struct DenseLandmarkSidecar: Codable, Equatable, Sendable {
    public static let expectedCount = 468
    /// The pixel space every sidecar is measured in. Crops can be served
    /// larger (relit ones are 1024), so geometry must be scaled by this, not
    /// by the size of whatever image is on screen.
    public static let space = CGSize(width: 512, height: 512)
    public let points: [[Double]]
    public let source: String

    public init(points: [[Double]], source: String = "mediapipe-468") {
        self.points = points
        self.source = source
    }

    private enum CodingKeys: String, CodingKey { case points, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        points = try c.decode([[Double]].self, forKey: .points)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "mediapipe-468"
    }
}

/// Two-tier on-disk crop cache, keyed by face UUID:
///   raw/        — aligned canonical crops as rendered (color untouched)
///   fixed/      — color-normalized variants the player/export consumes
/// Raw survives re-coloring; fixed is recreated at any strength cheaply.
///
/// Threading: materialize runs `concurrency` workers on distinct strided
/// subsets (cache writes never collide). Shared counters use small boxes +
/// one lock. UI feedback is callback-based (`onStart`/`onProgress`); the
/// caller marshals to the main thread itself.
public final class CropCache: @unchecked Sendable {
    public let directory: URL
    private let workerQueue = DispatchQueue(label: "facelapse.cropcache.worker",
                                            qos: .userInitiated, attributes: .concurrent)

    final class CounterBox { var value = 0 }
    final class ResultBox { var value = MaterializeResult() }

    /// Loads a frame's original for `ensureCropped`. Tests swap it to stand
    /// in for Photos (an iCloud-only original, a missing asset); set it
    /// before materializing, never during.
    var imageLoader: (_ assetUUID: String, _ maxSize: Int, _ allowNetwork: Bool) throws -> CGImage = {
        try AssetLoader.loadImage(assetUUID: $0, maxSize: $1, allowNetwork: $2)
    }

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support")
            self.directory = base.appendingPathComponent("Facelapse/cache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(
            at: self.directory.appendingPathComponent("raw", isDirectory: true),
            withIntermediateDirectories: true)
    }

    // MARK: - Paths

    private func tierURL(_ tier: String, for frame: Frame) -> URL {
        let prefix = String(frame.faceUUID.prefix(1))
        return directory
            .appendingPathComponent(tier, isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(frame.faceUUID).jpg", isDirectory: false)
    }

    /// Cached crop URL by faceUUID alone (table previews; the DB is not
    /// consulted). Same layout as tierURL(_:for:).
    public func cropURL(faceUUID: String, tier: String = "raw") -> URL {
        let prefix = String(faceUUID.prefix(1))
        return directory
            .appendingPathComponent(tier, isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(faceUUID).jpg", isDirectory: false)
    }

    /// When false (default), playback prefers the graded fixed/ tier.
    /// true = stream the uncorrected raw/ tier instantly (UI color OFF).
    public static var preferRawTier = true

    public func canonicalURL(for frame: Frame) -> URL { tierURL("canonical", for: frame) }
    public func hasCanonical(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: canonicalURL(for: frame).path)
    }

    /// The `even` tier: frontal crops re-toned for luminance/color
    /// consistency across the timeline (tools/even_pass.py — face-hull
    /// Lab percentiles retargeted to the LOCAL timeline median; B&W frames
    /// keep only the tone curve). Derived FROM frontal pixels, so it is
    /// served only inside the frontal (pose-normalize) view.
    public static var preferEvenTier = true

    public func evenURL(for frame: Frame) -> URL { tierURL("even", for: frame) }
    public func hasEven(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: evenURL(for: frame).path)
    }

    /// The `relit` tier: frontal crops re-rendered under a CONSTANT lighting
    /// recipe via LBM (tools/relight_tier.py — generative, MPS-fp32; B&W
    /// frames guarded at bake). Derived from frontal pixels, served inside
    /// the frontal (pose-normalize) view. The spike verdict (2026-10-11)
    /// was that the recipe gives the timeline a consistent "same studio"
    /// light with identity intact.
    public static var preferRelitTier = true

    /// Strangeness gate (V3): frames whose dense landmarks deviate from the
    /// person median template more than `strangenessThreshold` are demoted
    /// from frontal/relit/even to fixed/raw — the "strange face" renders
    /// stop being served. Scores+threshold come from
    /// cache/raw/strangeness-<pk>.json (tools/strangeness.py).
    public static var strangenessGateOn = true
    public static var strangenessScores: [String: Double] = [:]
    public static var strangenessThreshold: Double = .infinity

    /// Which recipe tier the player serves: relit-window / relit-shade /
    /// relit-golden / relit-softbox (each accumulates independently —
    /// switching is an instant view flip, no re-bake).
    public static var relitTarget = "shade"

    public func relitURL(for frame: Frame) -> URL {
        tierURL("relit-\(Self.relitTarget)", for: frame)
    }
    public func rawURL(for frame: Frame) -> URL { tierURL("raw", for: frame) }
    /// Low-res catch-up rung (relit-<target>-512, size ladder 2026-10-12):
    /// the serve chain falls through to it while the full-res rung fills.
    public func lowRungURL(for frame: Frame, target: String) -> URL {
        tierURL("relit-\(target)-512", for: frame)
    }
    public func relitURL(for frame: Frame, target: String) -> URL {
        tierURL("relit-\(target)", for: frame)
    }
    public func hasRelit(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: relitURL(for: frame).path)
    }

    /// Per-person canonical landmark template (the dense-set median the
    /// canonical tier was baked against). Also what the feature-dots
    /// overlay draws in canonical view — dots identical every frame.
    public func canonicalTemplateURL(personPK: Int64) -> URL {
        directory.appendingPathComponent("raw", isDirectory: true)
            .appendingPathComponent("canonical-template-\(personPK).json", isDirectory: false)
    }

    public func saveCanonicalTemplate(_ points: [CGPoint], personPK: Int64) {
        if let data = try? JSONEncoder().encode(LandmarkSidecar(points: points)) {
            try? data.write(to: canonicalTemplateURL(personPK: personPK), options: .atomic)
        }
    }

    public func canonicalTemplate(personPK: Int64) -> [CGPoint]? {
        guard let data = try? Data(contentsOf: canonicalTemplateURL(personPK: personPK)),
              let sidecar = try? JSONDecoder().decode(LandmarkSidecar.self, from: data)
        else { return nil }
        return sidecar.points
    }

    public func fixedURL(for frame: Frame) -> URL { tierURL("fixed", for: frame) }
    /// Pose-normalized tier (S3 LivePortrait batch). Present only for faces
    /// whose |ZPOSEYAW| exceeded the frontalize gate when the batch ran.
    public func frontalURL(for frame: Frame) -> URL { tierURL("frontal", for: frame) }
    public func hasFrontal(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: frontalURL(for: frame).path)
    }
    public func hasFrontalByUUID(_ faceUUID: String) -> Bool {
        FileManager.default.fileExists(atPath: frontalURL(for: Frame.stub(faceUUID: faceUUID)).path)
    }
    /// Write a landmark sidecar explicitly (used by the S3 batch harvest —
    /// frontal crops get sidecars derived from the ALIGNED frontal image).
    public func storeLandmarks(faceUUID: String, points: [CGPoint]) {
        if let encoded = try? JSONEncoder().encode(LandmarkSidecar(points: points)) {
            try? encoded.write(to: landmarksURL(for: faceUUID), options: .atomic)
        }
    }

    /// Best-tier preference — quality order: fixed > raw. Pass preferRaw
    /// while a materialization run is active so the player stays on ONE
    /// consistent tier (fixed/raw mixing = visible color strobing).
    /// S3 view toggle: when false, playback skips the pose-normalized tier
    /// entirely (raw/fixed only) — a pure view flip, the tier stays on disk.
    public static var preferFrontalTier = true
    /// EXPERIMENTAL canonical view: when true (and covered by the bake),
    /// playback serves template-warped crops whose landmarks are IDENTICAL
    /// every frame — consistent feature dots, texture-only morphs. Baked by
    /// `facelapse canonical NAME`; expressions flatten (the known 2D
    /// canonicalization trade-off, now opt-in and dense-landmark-driven).
    public static var preferCanonicalTier = false

    /// `pinTier` (tier-play compare sessions, 2026-10-12): pin the stream
    /// to ONE tier directory — "fixed", "frontal", "relit-window" … —
    /// regardless of the serving statics, falling through to the serve
    /// chain for frames the tier doesn't cover. Frontal-derived pins (the
    /// tiers the strangeness gate protects) respect the gate exactly like
    /// the serving chain; fixed/raw pins are gate-independent.
    public func playbackURL(for frame: Frame, preferRaw: Bool = false,
                            pinTier: String? = nil) -> URL {
        if let pin = pinTier {
            let gateApplies = pin == "frontal" || pin == "even"
                || pin.hasPrefix("relit-")
            let score = Self.strangenessScores[frame.faceUUID]
            let strange = Self.strangenessGateOn
                && (score.map { $0 > Self.strangenessThreshold } ?? false)
            if !(gateApplies && strange) {
                let pinned = tierURL(pin, for: frame)
                if FileManager.default.fileExists(atPath: pinned.path) {
                    return pinned
                }
            }
            // pin misses / gated -> serve chain
        }
        if let room = Self.room, hasRoom(frame, room: room) { return roomURL(for: frame, room: room) }
        // Canonical template bake wins when present and wanted: identical
        // landmark geometry every frame (the morph becomes a pure texture
        // dissolve inside a stable mesh). Standalone view: canonical
        // (baked FROM frontal pixels) > frontal > fixed > raw. Requiring
        // preferFrontalTier here too made the canonical toggle a silent
        // no-op whenever pose-normalize was off — 2026-10-10 UX trap.
        if Self.preferCanonicalTier,
           hasCanonical(frame) { return canonicalURL(for: frame) }
        // Pose-normalized tier wins when present and wanted: it is the same
        // aligned crop, re-rendered frontal AND realigned to the canonical
        // eye line (realign-v2) — strictly better for the timeline.
        if Self.preferFrontalTier {
            // Strangeness gate: a frame whose measured geometry deviates
            // too far from the person median skips ALL frontal-derived
            // tiers (its frontal render is likely a bad one) and falls
            // through to fixed/raw.
            let score = Self.strangenessScores[frame.faceUUID]
            let strange = Self.strangenessGateOn
                && (score.map { $0 > Self.strangenessThreshold } ?? false)
            if !strange {
                // The even tier is frontal pixels re-toned — an enhancement
                // of the frontal view, not a separate view, hence nested here.
                // (The 512 "catch-up rung" is RETIRED 2026-10-13: the LBM
                // checkpoint is resolution-locked — 512-inference renders
                // dark mud (face-core luma ~47 vs ~116 at native 1024²) —
                // so there is no cheap rung to serve; the TIMELINE-SCOPED
                // 1024 sweep is the fast path (~5 min) and it's automatic.)
                if Self.preferRelitTier, hasRelit(frame) { return relitURL(for: frame) }
                if Self.preferEvenTier, hasEven(frame) { return evenURL(for: frame) }
                if hasFrontal(frame) { return frontalURL(for: frame) }
            }
        }
        if !preferRaw {
            let fixed = fixedURL(for: frame)
            if FileManager.default.fileExists(atPath: fixed.path) { return fixed }
        }
        return rawURL(for: frame)
    }

    public func has(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: rawURL(for: frame).path)
    }
    public func hasFixed(_ frame: Frame) -> Bool {
        FileManager.default.fileExists(atPath: fixedURL(for: frame).path)
    }
    public func hasAnyTier(_ frame: Frame) -> Bool {
        has(frame) || hasFixed(frame)
    }

    /// Render + cache the full-quality aligned crop unless it exists.
    @discardableResult
    public func ensureCropped(
        for frame: Frame,
        imageMaxSize: Int = 1200,
        allowNetwork: Bool = false
    ) throws -> URL {
        let destination = rawURL(for: frame)
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        let image = try imageLoader(
            frame.assetUUID, decodeSize(for: frame, floor: imageMaxSize), allowNetwork)
        let aligned = try FaceAligner.align(frame: frame, image: image)
        // raw tier = aligned GEOMETRY only, colors untouched — the grade
        // lives exclusively in the fixed tier so the UI toggle is a true A/B.
        let data = try ImageOutput.jpegData(from: aligned.image)
        return try writeAtomic(data, to: destination)
    }

    /// Adaptive decode: the face must occupy ≥~450px in the decoded image,
    /// else the canonical crop is a mushy upscale. Floor 1200, capped by
    /// the original's dimensions (face fraction is vs original max dim).
    func decodeSize(for frame: Frame, floor: Int = 1200) -> Int {
        let needed = Int((450.0 / max(0.04, frame.size)).rounded())
        return max(floor, min(needed, max(frame.pixelWidth, frame.pixelHeight)))
    }

    func writeAtomic(_ data: Data, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Landmark sidecars

    /// Landmark sidecar URL for a face: `<dir>/raw/<prefix>/<uuid>.landmarks.json`,
    /// sitting next to the raw crop it describes.
    public func landmarksURL(for faceUUID: String) -> URL {
        let prefix = String(faceUUID.prefix(1))
        return directory
            .appendingPathComponent("raw", isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(faceUUID).landmarks.json", isDirectory: false)
    }

    /// Dense landmark sidecar (MediaPipe 468-pt, written by
    /// tools/mp_realign.py --dense-root). Read-only here: generated by the
    /// batch pass (`facelapse dense NAME`), never lazily.
    public func denseLandmarksURL(for faceUUID: String) -> URL {
        let prefix = String(faceUUID.prefix(1))
        return directory
            .appendingPathComponent("raw", isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(faceUUID).dense.json", isDirectory: false)
    }

    /// Dense landmark set in crop-pixel space (468 points, iris excluded),
    /// or nil when the batch pass hasn't covered this face.
    public func denseLandmarks(faceUUID: String) -> [CGPoint]? {
        guard let data = try? Data(contentsOf: denseLandmarksURL(for: faceUUID)),
              let sidecar = try? JSONDecoder().decode(DenseLandmarkSidecar.self, from: data),
              sidecar.points.count == DenseLandmarkSidecar.expectedCount
        else { return nil }
        return sidecar.points.map { CGPoint(x: $0[0], y: $0[1]) }
    }

    /// Memoized 76-point landmarks for a face's raw crop, keyed by faceUUID.
    /// Reads the JSON sidecar when it decodes to a non-empty point list;
    /// otherwise runs Vision extraction on the cached crop JPEG once and
    /// writes the sidecar (atomic, same pattern as crop writes) so the
    /// extraction never repeats for this crop. Returns nil when there is no
    /// readable crop or Vision finds no usable face (no sidecar is written
    /// for failures, so a later call retries).
    public func cropLandmarks(faceUUID: String) -> [CGPoint]? {
        let sidecarURL = landmarksURL(for: faceUUID)
        if let data = try? Data(contentsOf: sidecarURL),
           let sidecar = try? JSONDecoder().decode(LandmarkSidecar.self, from: data),
           !sidecar.points.isEmpty {
            return sidecar.points
        }
        // Extraction tier: prefer the pose-normalized crop when present —
        // its landmarks describe the geometry playback actually shows.
        let source = hasFrontalByUUID(faceUUID)
            ? cropURL(faceUUID: faceUUID, tier: "frontal")
            : cropURL(faceUUID: faceUUID)
        guard let cropData = try? Data(contentsOf: source),
              let points = FaceLandmarks.extract(fromCropData: cropData)
        else { return nil }
        if let encoded = try? JSONEncoder().encode(LandmarkSidecar(points: points)) {
            _ = try? writeAtomic(encoded, to: sidecarURL)
        }
        return points
    }

    /// Frame-facing convenience — landmarks are keyed by faceUUID alone.
    public func cropLandmarks(for frame: Frame) -> [CGPoint]? {
        cropLandmarks(faceUUID: frame.faceUUID)
    }

    // MARK: - Materialization

    /// Parallel, resumable materialization of full-quality crops.
    /// `onProgress` runs on a worker thread once per finished frame.
    public func materialize(
        frames: [Frame],
        imageMaxSize: Int = 1200,
        allowNetwork: Bool = false,
        concurrency: Int = 6,
        logURL: URL? = nil,
        onStart: @escaping (Int, Frame) -> Void = { _, _ in },
        onProgress: @escaping (MaterializeProgress) -> Void = { _ in },
        shouldStop: @escaping () -> Bool = { false }
    ) -> MaterializeResult {
        let resultBox = ResultBox()
        let done = CounterBox()
        let resultLock = NSLock()
        var logHandle: FileHandle?
        if let logURL {
            try? FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            logHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? logHandle?.seekToEnd()
        }
        let workers = max(1, min(concurrency, frames.count))
        let group = DispatchGroup()
        let cache = self
        for worker in 0..<workers {
            group.enter()
            workerQueue.async {
                defer { group.leave() }
                cache.workLoop(
                    worker: worker, count: workers, frames: frames,
                    result: resultBox, resultLock: resultLock, done: done,
                    imageMaxSize: imageMaxSize, allowNetwork: allowNetwork,
                    logHandle: logHandle,
                    onStart: onStart, onProgress: onProgress, shouldStop: shouldStop)
            }
        }
        group.wait()
        logHandle?.closeFile()
        return resultBox.value
    }

    private func workLoop(
        worker: Int,
        count workers: Int,
        frames: [Frame],
        result: ResultBox,
        resultLock: NSLock,
        done: CounterBox,
        imageMaxSize: Int,
        allowNetwork: Bool,
        logHandle: FileHandle?,
        onStart: @escaping (Int, Frame) -> Void,
        onProgress: @escaping (MaterializeProgress) -> Void,
        shouldStop: @escaping () -> Bool
    ) {
        for index in stride(from: worker, to: frames.count, by: workers) {
            if shouldStop() { break }
            let frame = frames[index]
            onStart(worker, frame)

            let entryDate = Date().timeIntervalSince1970
            let wasCached = has(frame)
            let outcome: MaterializeOutcome
            do {
                _ = try ensureCropped(
                    for: frame, imageMaxSize: imageMaxSize, allowNetwork: allowNetwork)
                outcome = .ok(cached: wasCached)
            } catch AssetLoadError.inCloud(_) {
                outcome = .inCloud
            } catch AssetLoadError.notFound(_) {
                outcome = .failed(
                    "asset/\(frame.assetUUID.prefix(8)): not found in library index")
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            let outcomeName: String
            let errorText: String?
            resultLock.lock()
            switch outcome {
            case .ok(let cached):
                outcomeName = "ok"
                errorText = nil
                result.value.succeeded += 1
                if cached { result.value.cached += 1 }
                result.value.failureReasons["ok", default: 0] += 1
            case .inCloud:
                outcomeName = "inCloud"
                errorText = "original only in iCloud (not downloaded)"
                result.value.skippedCloud += 1
                result.value.failureReasons["inCloud", default: 0] += 1
            case .failed(let why):
                outcomeName = "failed"
                errorText = why
                result.value.failed += 1
                result.value.failureReasons[why, default: 0] += 1
            }
            if let logHandle, let entryData = try? JSONEncoder().encode(
                MaterializeLogEntry(
                    ts: entryDate, faceUUID: frame.faceUUID,
                    assetUUID: frame.assetUUID, dateUNIX: frame.dateUNIX,
                    outcome: outcomeName, error: errorText)) {
                try? logHandle.write(contentsOf: entryData + Data("\n".utf8))
            }
            done.value += 1
            let d = done.value
            // Snapshot INSIDE the lock: the struct holds a dictionary other
            // workers mutate, and copying it unlocked crashed under load.
            let snapshot = result.value
            resultLock.unlock()
            onProgress(MaterializeProgress(
                done: d, total: frames.count, running: snapshot, frame: frame,
                outcome: outcome))
        }
    }

    // MARK: - Color tier

    /// Present while a person's color pass is running. Surviving into the
    /// next open means the pass was interrupted: the fixed tier may mix old
    /// and new grades even though every file exists.
    private func colorPassMarkerURL(personPK: Int64) -> URL {
        directory.appendingPathComponent(
            "colorpass-\(personPK).inprogress", isDirectory: false)
    }

    public func beginColorPass(personPK: Int64) {
        try? Data().write(to: colorPassMarkerURL(personPK: personPK), options: .atomic)
    }

    public func endColorPass(personPK: Int64) {
        try? FileManager.default.removeItem(at: colorPassMarkerURL(personPK: personPK))
    }

    /// Whether a materialize run has to be followed by a color pass: new
    /// crops, crops without a graded twin, or an interrupted earlier pass.
    public func needsColorPass(
        personPK: Int64, after result: MaterializeResult, cachedFrames: [Frame]
    ) -> Bool {
        result.newlyRendered > 0
            || FileManager.default.fileExists(
                atPath: colorPassMarkerURL(personPK: personPK).path)
            || cachedFrames.contains { !hasFixed($0) }
    }

    /// (Re-)create the `fixed/` color tier from `raw/` crops. Two modes:
    /// a single global reference, or per-frame ROLLING targets (color flow —
    /// anchors every N frames, interpolation + smoothing between them).
    /// Recomputing at a new strength is cheap (no photo/Vision work).
    public func recolor(
        frames: [Frame],
        reference: ColorReference? = nil,
        targets: [ChannelStats?]? = nil,
        strength: Double,
        onProgress: @escaping (Int, Int, Int, Frame) -> Void = { _, _, _, _ in },
        shouldStop: @escaping () -> Bool = { false }
    ) throws -> Int {
        var done = 0
        var failures = 0
        for (frameIndex, frame) in frames.enumerated() {
            if shouldStop() { break }
            defer { done += 1; onProgress(done, frames.count, failures, frame) }
            let raw = rawURL(for: frame)
            guard let data = try? Data(contentsOf: raw),
                  let image = CGImageSourceDecode(data)
            else { failures += 1; continue }
            guard let stats = ColorNormalizer.stats(forDecoded: image) else {
                failures += 1; continue
            }
            let corrected: CGImage
            if let target = targets?[frameIndex], strength > 0 {
                corrected = try ColorNormalizer.apply(
                    to: image, cropStats: stats,
                    reference: ColorReference(mean: target.mean, std: target.std),
                    strength: strength)
            } else if let reference, strength > 0 {
                corrected = try ColorNormalizer.apply(
                    to: image, cropStats: stats,
                    reference: reference, strength: strength)
            } else {
                corrected = image
            }
            _ = try writeAtomic(try ImageOutput.jpegData(from: corrected), to: fixedURL(for: frame))
        }
        return failures
    }

    // MARK: - Reference + logs

    /// Reference location for a playlist (person-cluster keyed).
    public func referenceURL(personPK: Int64) -> URL {
        directory.appendingPathComponent("colorref-\(personPK).json", isDirectory: false)
    }

    /// Standard log file (timestamped) for a person's materialization run.
    public func logURL(personPK: Int64) -> URL {
        let logs = directory.appendingPathComponent("logs", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970)
        return logs.appendingPathComponent(
            "materialize-pk\(personPK)-\(stamp).jsonl", isDirectory: false)
    }

    private func CGImageSourceDecode(_ data: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return nil }
        return image
    }
}

import ImageIO

extension CropCache {
    public var diskUsage: Int64 {
        CropCache.fileTreeSize(directory)
    }

    public var cachedCount: Int {
        CropCache.fileCount(directory.appendingPathComponent("raw", isDirectory: true))
    }

    public var fixedCount: Int {
        CropCache.fileCount(directory.appendingPathComponent("fixed", isDirectory: true))
    }

    static func fileTreeSize(_ dir: URL) -> Int64 {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? dir.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total: Int64 = 0
        if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for entry in entries { total += fileTreeSize(entry) }
        }
        return total
    }

    static func fileCount(_ dir: URL) -> Int {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
        else { return 0 }
        return entries.reduce(0) { sum, entry in
            sum + (isDirectory(entry) ? fileCount(entry) : 1)
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}
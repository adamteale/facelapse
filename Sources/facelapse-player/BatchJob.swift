import AppKit
import Combine
import FacelapseCore
import Foundation

// MARK: - Row / worker bookkeeping (moved from AppModel — now per-job)

/// One row of the materialization table (live view of the run).
struct MaterializeRow: Identifiable, Equatable {
    let faceUUID: String
    let assetUUID: String
    let dateLabel: String
    var status: String        // waiting | working | ok | failed | inCloud
    var fraction: Double      // estimated 0–1 for "working"
    var error: String?
    var id: String { faceUUID }
}

/// Main-thread-confined live state of one worker (materialization bars).
struct WorkerFrame: Equatable {
    let faceUUID: String
    let startedAt: Double
}

/// Thread-safe cancellation flag. Set from the main thread (panel ✕ / job
/// cancel); polled from CropCache worker threads via `shouldStop`.
final class CancelFlag {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return value
    }
    func cancel() {
        lock.lock(); value = true; lock.unlock()
    }
}

// MARK: - BatchJob

/// One per-person batch: either a materialize (DB fetch → download/render →
/// recolor) or a pose-normalize (LivePortrait python fan-out) run. Owns ALL
/// per-run state (rows, worker bookkeeping, python processes) so parallel
/// batches for different people never share mutable state — switching persons
/// cannot cancel or corrupt a running batch. The filesystem (CropCache tiers)
/// remains the resume state for both kinds.
///
/// Threading: all @Published mutations happen on the main thread (jobs hop via
/// DispatchQueue.main.async / MainActor.run, same pattern AppModel used);
/// heavy work runs on background queues.
final class BatchJob: ObservableObject, Identifiable {
    enum JobKind {
        case materialize
        case frontalize

        var symbol: String {
            switch self {
            case .materialize: return "⇣"
            case .frontalize: return "⌖"
            }
        }

        /// What the job is doing, in the user's words.
        var activity: String {
            switch self {
            case .materialize: return "Preparing photos"
            case .frontalize: return "Straightening faces"
            }
        }
    }

    /// waiting = queued behind the concurrency cap; running = active;
    /// done/failed/cancelled = terminal.
    enum JobPhase: Equatable {
        case waiting
        case running
        case done
        case failed
        case cancelled

        var isTerminal: Bool {
            switch self {
            case .done, .failed, .cancelled: return true
            case .waiting, .running: return false
            }
        }
        var label: String {
            switch self {
            case .waiting: return "queued"
            case .running: return "running"
            case .done: return "done"
            case .failed: return "failed"
            case .cancelled: return "cancelled"
            }
        }
    }

    /// Events forwarded through BatchCenter to the app. The app refreshes the
    /// playlist ONLY when the job belongs to the current person.
    enum Pulse {
        case rowsChanged     // frames/rows (re)published — rebind + throttled playlist refresh
        case harvest         // frontal crops moved into the tier — refresh + purge textures
        case phaseChanged    // terminal/running transition — mirrors + tier pin
    }

    let id = UUID()
    let kind: JobKind
    let person: Person

    @Published private(set) var phase: JobPhase = .waiting
    /// Materialize table rows (kind: .materialize).
    @Published private(set) var rows: [MaterializeRow] = []
    /// Hard-filtered frame list for this person (both kinds; feeds the
    /// current-person playlist and pose-normalize eligibility).
    @Published private(set) var frames: [Frame] = []
    /// Mean-color vectors for this person's cached crops (smooth-path input).
    @Published private(set) var looks: [String: FaceLook] = [:]
    /// One-line progress (rate/ETA for materialize; worker markers + outcome
    /// for frontalize; failure reason when failed).
    @Published private(set) var progressText = ""
    /// True while cache.materialize is in flight — the window the player is
    /// pinned to the raw tier (fixed files get rewritten right after).
    @Published private(set) var materializing = false
    // Frontalize live counters (kind: .frontalize).
    @Published private(set) var doneCount = 0
    @Published private(set) var totalCount = 0
    /// Live per-worker frame index parsed from the driver's "[k/N]" stream —
    /// during the render phase doneCount is the sum of these (harvest snaps
    /// it to the adopted count when workers exit). Main-thread only.
    private var frontalWorkerProgress: [Int: Int] = [:]
    /// "[k/N] file: t" per rendered frame. The previous pattern was an
    /// unterminated character class (invalid regex) so no marker ever
    /// matched — progress text and bar never moved during rendering.
    private static let driverProgressRegex =
        (try? NSRegularExpression(pattern: #"\[(\d+)/(\d+)\]"#))

    /// Set when a materialize run completes with zero sourceable frames —
    /// the app then behaves like the old flow (message + back to picker).
    private(set) var emptyResult = false
    /// Whether macOS let the last run load photos.
    var photosAccess = PhotosAccess.working

    var personPK: Int64 { person.id }
    var isActive: Bool { phase == .waiting || phase == .running }

    /// Terminal rows (ok/inCloud/failed) for the panel progress bar.
    var settledCount: Int {
        rows.lazy.filter { $0.status != "waiting" && $0.status != "working" }.count
    }

    /// Where a live job is. Both kinds keep working after their count is
    /// full (matching colours can take minutes), so that stage has a name.
    var stageText: String {
        switch phase {
        case .waiting: return "waiting for another batch to finish"
        case .done, .failed, .cancelled: return progressText
        case .running: break
        }
        switch kind {
        case .materialize:
            if rows.isEmpty { return "reading your library" }
            return materializing ? Self.count(settledCount, of: rows.count) : "matching colours"
        case .frontalize:
            if totalCount == 0 { return "getting ready" }
            return doneCount < totalCount
                ? Self.count(doneCount, of: totalCount) : "checking the results"
        }
    }

    /// 0...1 while there is a count to show; nil when the end isn't known.
    var stageFraction: Double? {
        guard phase == .running else { return nil }
        switch kind {
        case .materialize:
            return materializing && !rows.isEmpty
                ? Double(settledCount) / Double(rows.count) : nil
        case .frontalize:
            return doneCount < totalCount ? Double(doneCount) / Double(totalCount) : nil
        }
    }

    private static func count(_ done: Int, of total: Int) -> String {
        "\(done.formatted()) of \(total.formatted())"
    }

    // Per-run worker bookkeeping (main thread only).
    fileprivate var workerFrames: [Int: WorkerFrame] = [:]
    fileprivate var expectedSeconds: Double = 4.0
    fileprivate var rowIndex: [String: Int] = [:]
    fileprivate var runStart: Double = 0
    fileprivate var lastStatusUpdate: Double = 0
    fileprivate var frontalProcesses: [Process] = []
    fileprivate var frontalStaging: URL?
    /// The pose run's preparation (frame list → staging → workers). Kept so
    /// tests can wait for it to end.
    private(set) var frontalPreparation: Task<Void, Never>?
    fileprivate var frontalDone = 0
    fileprivate var frontalTotal = 0
    fileprivate var cancelFlag = CancelFlag()
    fileprivate weak var center: BatchCenter?

    init(kind: JobKind, person: Person) {
        self.kind = kind
        self.person = person
    }

    /// Shared eligibility rule for pose-normalize (turned face, has raw crop,
    /// not yet frontal). Used by the job's work list AND the current-person
    /// "⌖ pose-normalize (N)" button count.
    static func frontalEligible(_ frame: Frame, cache: CropCache) -> Bool {
        cache.has(frame)
            && abs(frame.yaw) > 5 * .pi / 180
            && !cache.hasFrontal(frame)
    }

    // MARK: Lifecycle

    /// Kick off the batch. No-op unless waiting (called by BatchCenter when a
    /// concurrency slot is free).
    func start() {
        guard phase == .waiting, !cancelFlag.isCancelled else {
            if cancelFlag.isCancelled { finish(.cancelled, "cancelled") }
            return
        }
        phase = .running
        switch kind {
        case .materialize:
            runMaterialize()
        case .frontalize:
            runFrontalize()
        }
    }

    /// Cancel cleanly: materialize workers stop between frames (shouldStop);
    /// python drivers get SIGTERM and their handlers finish the job once the
    /// last process is gone. Waiting jobs finish right here.
    func cancel() {
        guard isActive else { return }
        cancelFlag.cancel()
        switch kind {
        case .materialize:
            if phase == .waiting { finish(.cancelled, "cancelled before start") }
            // A running run finishes itself via shouldStop → runMaterialize.
        case .frontalize:
            for p in frontalProcesses { p.terminate() }
            if phase == .waiting || frontalProcesses.isEmpty {
                cleanupStaging()
                finish(.cancelled, "pose-normalize cancelled — resumable, rerun to retry")
            }
        }
    }

    /// Reset a terminal job for a fresh run (select == re-materialize; the
    /// cache makes that a cheap resume). Main thread only.
    func resetForRestart() {
        guard phase.isTerminal else { return }
        phase = .waiting
        rows = []
        frames = []
        looks = [:]
        progressText = ""
        materializing = false
        doneCount = 0
        totalCount = 0
        emptyResult = false
        workerFrames = [:]
        expectedSeconds = 4.0
        rowIndex = [:]
        runStart = 0
        lastStatusUpdate = 0
        frontalDone = 0
        frontalTotal = 0
        frontalWorkerProgress = [:]
        cancelFlag = CancelFlag()
    }

    /// Terminal transition. Main thread only.
    fileprivate func finish(_ endPhase: JobPhase, _ text: String) {
        phase = endPhase
        progressText = text
        materializing = false
        center?.pulse(self, .phaseChanged)
    }

    fileprivate func cleanupStaging() {
        if let staging = frontalStaging {
            try? FileManager.default.removeItem(atPath: staging.path)
            frontalStaging = nil
        }
    }

    // MARK: Kind .materialize — moved from AppModel.select(person:)

    private func runMaterialize() {
        guard let center, let db = center.database else {
            finish(.failed, "library index unavailable")
            return
        }
        let personID = person.id
        let cache = center.cache
        let colorSettings = center.colorSettings
        let checkPhotos = center.checkPhotos
        materializing = true
        runStart = Date().timeIntervalSince1970
        Task.detached(priority: .userInitiated) { [weak self, weak center] in
            guard let self, let center else { return }
            do {
                let frames = try db.frames(personPK: personID)
                let hardFiltered = FrameCurator.hardFiltered(
                    frames, config: FilterSettings.acquisitionConfig)
                // What the photo picker matches on, for crops already here.
                let initialLooks = cache.looks(for: hardFiltered)
                // Said right away, not after every photo has failed.
                let access = hardFiltered.allSatisfy(cache.has)
                    ? .working : checkPhotos(hardFiltered.map(\.assetUUID))
                // Publish the full frame list as the initial "queued" table.
                await MainActor.run {
                    self.photosAccess = access
                    self.frames = hardFiltered
                    self.looks = initialLooks
                    self.rows = hardFiltered.map {
                        MaterializeRow(
                            faceUUID: $0.faceUUID,
                            assetUUID: $0.assetUUID,
                            dateLabel: isoDayLabel($0.dateUNIX),
                            status: "waiting", fraction: 0, error: nil)
                    }
                    self.rowIndex = Dictionary(
                        uniqueKeysWithValues: self.rows.enumerated()
                            .map { ($1.faceUUID, $0) })
                    center.pulse(self, .rowsChanged)
                }

                let start = Date()
                let result = cache.materialize(
                    frames: hardFiltered,
                    imageMaxSize: 1200,
                    allowNetwork: true,          // downloads where originals are remote
                    concurrency: 6,
                    logURL: cache.logURL(personPK: personID),
                    onStart: { worker, frame in
                        let frameCopy = frame
                        DispatchQueue.main.async {
                            self.workerFrames[worker] = WorkerFrame(
                                faceUUID: frameCopy.faceUUID,
                                startedAt: Date().timeIntervalSince1970)
                        }
                    },
                    onProgress: { progress in
                        // EVERYTHING runs on the main thread (state lives there);
                        // the callback forwards copies only — no cross-thread reads.
                        let frameCopy = progress.frame
                        let runningCopy = progress.running
                        let doneCopy = progress.done
                        let totalCopy = progress.total
                        // The frame's own outcome: reports from the workers
                        // can reach main out of order, so nothing is inferred
                        // from the running counters.
                        let outcome: (String, String?)
                        switch progress.outcome {
                        case .ok: outcome = ("ok", nil)
                        case .inCloud: outcome = ("inCloud", "original only available in iCloud")
                        case .failed(let why): outcome = ("failed", why)
                        }
                        DispatchQueue.main.async {
                            // EWMA of per-frame duration → bar expectations.
                            if let workerID = self.workerFrames.first(
                                where: { $1.faceUUID == frameCopy.faceUUID })?.key,
                               let wf = self.workerFrames[workerID] {
                                let duration = Date().timeIntervalSince1970 - wf.startedAt
                                self.expectedSeconds = max(
                                    2.0, self.expectedSeconds * 0.7 + duration * 0.3)
                                self.workerFrames.removeValue(forKey: workerID)
                            }

                            if let i = self.rowIndex[frameCopy.faceUUID],
                               i < self.rows.count {
                                self.rows[i].status = outcome.0
                                self.rows[i].fraction = 1
                                self.rows[i].error = outcome.1
                            }

                            // Live signals: the app refreshes the playlist from
                            // cache on row pulses (throttled to ≥1.5s there).
                            center.pulse(self, .rowsChanged)

                            // Throttled aggregate status (4 Hz).
                            let now = Date().timeIntervalSince1970
                            if now - self.lastStatusUpdate >= 0.25 || doneCopy == totalCopy {
                                self.lastStatusUpdate = now
                                let rate = doneCopy > 0
                                    ? Double(doneCopy) / max(0.001, now - self.runStart) : 0
                                let eta = rate > 0.5
                                    ? " · ~\(Int((Double(totalCopy - doneCopy) / rate) / 60)) min left"
                                    : ""
                                self.progressText = "Materializing \(doneCopy)/\(totalCopy) · \(String(format: "%.1f/s", rate))\(eta) · ok \(runningCopy.succeeded) · iCloud \(runningCopy.skippedCloud) · failed \(runningCopy.failed) — now: \(isoDayLabel(frameCopy.dateUNIX))"
                            }
                        }
                    },
                    shouldStop: { self.cancelFlag.isCancelled })

                // Cancelled mid-run? Stop before the recolor pass; the crops
                // already rendered stay (filesystem resume state).
                if self.cancelFlag.isCancelled {
                    await MainActor.run {
                        self.finish(.cancelled,
                                    "cancelled — \(result.succeeded) crops kept, resume by reopening")
                    }
                    return
                }

                await MainActor.run { self.materializing = false }
                // Color pass over everything cached. Color flow: rolling
                // anchors + interpolation; off: one global reference.
                //
                // SKIP on a pure cache-hit resume (2026-10-13): crops are
                // already graded with the current color settings — a
                // SETTINGS change is the ↻ re-grade button's job, not every
                // person-open's. needsColorPass guards the skip: new crops,
                // a missing fixed-tier file, or an interrupted pass force
                // it so the tier can't resume inconsistent (strobing). This
                // turns a 10-min-per-open recolor + a pinned-raw player
                // (every toggle reading inert) into a seconds-cheap open.
                let colorStart = Date()
                let cachedFrames = hardFiltered.filter { cache.has($0) }
                let colorSeconds: Int
                if !cache.needsColorPass(
                    personPK: personID, after: result, cachedFrames: cachedFrames) {
                    colorSeconds = 0
                } else {
                cache.beginColorPass(personPK: personID)
                var statsList: [ChannelStats?] = []
                for frame in cachedFrames {
                    if let data = try? Data(contentsOf: cache.rawURL(for: frame)),
                       let s = ColorNormalizer.stats(forCropData: data) {
                        statsList.append(s)
                    } else {
                        statsList.append(nil)
                    }
                }
                if colorSettings.flow {
                    let targets = ColorNormalizer.computeTargets(
                        stats: statsList, anchorEvery: colorSettings.anchorEvery)
                    _ = try cache.recolor(
                        frames: cachedFrames, targets: targets,
                        strength: colorSettings.strength)
                } else if let reference = ColorReference.compute(
                    from: statsList.compactMap({ $0 })) {
                    try ColorNormalizer.saveReference(
                        reference, to: cache.referenceURL(personPK: personID))
                    _ = try cache.recolor(
                        frames: cachedFrames, reference: reference,
                        strength: colorSettings.strength)
                }
                cache.endColorPass(personPK: personID)
                colorSeconds = Int(Date().timeIntervalSince(colorStart))
                }
                let newLooks = cache.looks(
                    for: cachedFrames.filter { initialLooks[$0.faceUUID] == nil })
                let materializeSeconds = Int(Date().timeIntervalSince(start))
                // Access can also be lost, or given, along the way.
                let accessAfter = result.failed == 0
                    ? .working : checkPhotos(hardFiltered.map(\.assetUUID))

                await MainActor.run {
                    self.photosAccess = accessAfter
                    // Color tier now consistent: publish the looks of the crops
                    // this run added, for the playlist rebuild.
                    self.looks.merge(newLooks) { _, new in new }
                    if cachedFrames.isEmpty {
                        self.emptyResult = true
                        self.finish(.failed, accessAfter == .working
                            ? "None of \(self.person.displayName)'s photos could be loaded"
                            : "No access to Photos")
                    } else {
                        self.finish(
                            .done,
                            "\(result.succeeded.formatted()) photos ready")
                    }
                }
            } catch {
                await MainActor.run {
                    self.finish(.failed, "Preparation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Working rows grow toward the average expectation (2 Hz, from the
    /// BatchCenter ticker). Moved verbatim from AppModel.
    fileprivate func growWorkingRows() {
        let now = Date().timeIntervalSince1970
        for (_, wf) in workerFrames {
            let elapsed = now - wf.startedAt
            guard elapsed > 0.2 else { continue }
            if let i = rowIndex[wf.faceUUID], i < rows.count,
               rows[i].status == "waiting" {
                rows[i].status = "working"
            }
            if let i = rowIndex[wf.faceUUID], i < rows.count,
               rows[i].status == "working" {
                // Expectation floor of 8s keeps download bars moving slowly
                // instead of parking at the cap after fast local skips.
                rows[i].fraction = min(0.95, elapsed / max(8.0, expectedSeconds))
            }
        }
    }

    // MARK: Kind .frontalize — moved verbatim from AppModel (runFrontalize /
    // spawnFrontalDriver / harvestFrontalBatch / finishFrontalRun)

    private var livePortraitRepo: String { center?.livePortraitRepo ?? "" }

    /// Run the LivePortrait batch fully in-app: pick the driving frame,
    /// write batch lists, fan out K python drivers (models load once per
    /// process), harvest results into the frontal tier as each process
    /// finishes. The filesystem is the resume state — reruns skip done faces.
    private func runFrontalize() {
        guard let center, let db = center.database else {
            finish(.failed, "pose-normalize: library index unavailable")
            return
        }
        let cache = center.cache
        let personID = person.id
        // cancel() finishes a job that has no workers yet on the spot, so
        // every main-thread step below checks this run's flag before acting.
        // cancel() runs on main too, so nothing slips in between the check
        // and the act. The flag is captured: a rerun installs a fresh one,
        // and this run must still see its own cancel.
        let cancelFlag = self.cancelFlag
        frontalPreparation = Task.detached(priority: .userInitiated) { [weak self, weak center] in
            guard let self, let center else { return }
            // Job-owned frame list: independent of the UI's current selection.
            let hardFiltered: [Frame]
            do {
                hardFiltered = FrameCurator.hardFiltered(
                    try db.frames(personPK: personID),
                    config: FilterSettings.acquisitionConfig)
            } catch {
                await MainActor.run {
                    guard !cancelFlag.isCancelled else { return }
                    self.finish(.failed, "pose-normalize: \(error.localizedDescription)")
                }
                return
            }
            await MainActor.run {
                guard !cancelFlag.isCancelled else { return }
                self.frames = hardFiltered
                center.pulse(self, .rowsChanged)
            }
            let todo = hardFiltered.filter { BatchJob.frontalEligible($0, cache: cache) }
            guard !todo.isEmpty else {
                await MainActor.run {
                    guard !cancelFlag.isCancelled else { return }
                    self.finish(.done, "pose-normalize: nothing to do (no turned faces pending)")
                }
                return
            }
            // Disk check: ~50-150 KB per crop; require 1 GB headroom.
            if let free = (try? cache.directory.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage, free < 1_000_000_000 {
                await MainActor.run {
                    guard !cancelFlag.isCancelled else { return }
                    self.finish(
                        .failed,
                        "pose-normalize: only \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free — need ≥ 1 GB")
                }
                return
            }
            // Driving frame: the most frontal cached face (defines the pose).
            guard let driving = hardFiltered.filter({ $0.quality >= 0.45 && cache.has($0) })
                .min(by: { abs($0.yaw) < abs($1.yaw) })
            else {
                await MainActor.run {
                    guard !cancelFlag.isCancelled else { return }
                    self.finish(.failed, "pose-normalize: no driving frame available")
                }
                return
            }
            let venvPython = self.livePortraitRepo + "/.venv/bin/python"
            guard FileManager.default.fileExists(atPath: venvPython) else {
                await MainActor.run {
                    guard !cancelFlag.isCancelled else { return }
                    self.finish(.failed, "Straightening isn't installed; see the README")
                }
                return
            }

            let staging = NSTemporaryDirectory() + "facelapse-frontal-\(personID)-\(Int(Date().timeIntervalSince1970))"
            try? FileManager.default.createDirectory(
                atPath: staging, withIntermediateDirectories: true)
            let drivingPath = cache.rawURL(for: driving).path
            await MainActor.run {
                guard !cancelFlag.isCancelled else {
                    // Cancelled while preparing: cancel() already finished
                    // the job. Launch nothing, and take back the staging
                    // folder made just above.
                    try? FileManager.default.removeItem(atPath: staging)
                    return
                }
                self.frontalStaging = URL(fileURLWithPath: staging)
                self.frontalDone = 0
                self.frontalTotal = todo.count
                self.totalCount = todo.count
                self.doneCount = 0
                self.progressText = "starting…"
                center.pulse(self, .phaseChanged)

                let jobs = min(2, todo.count)
                for j in 0..<jobs {
                    let batch = todo.enumerated()
                        .filter { $0.offset % jobs == j }.map(\.element)
                    guard !batch.isEmpty else { continue }
                    self.spawnFrontalDriver(
                        batch: batch, drivingPath: drivingPath, staging: staging,
                        tag: j, venvPython: venvPython)
                }
            }
        }
    }

    private func spawnFrontalDriver(
        batch: [Frame], drivingPath: String, staging: String, tag: Int,
        venvPython: String
    ) {
        let cache = center?.cache
        let listPath = "\(staging)/sources-\(tag).txt"
        let lines = batch.map { cache?.rawURL(for: $0).path ?? "" }.joined(separator: "\n")
        try? lines.write(toFile: listPath, atomically: true, encoding: .utf8)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: venvPython)
        p.arguments = [
            ToolPaths.script("run_frontalize.py"),
            drivingPath, listPath, staging,
        ]
        // MERGE into the inherited environment (HOME/PATH needed by the
        // python stack) and force unbuffered stdout — piped python blocks
        // output until exit, which looked like "stuck at starting…".
        p.environment = ProcessInfo.processInfo.environment.merging([
            "PYTORCH_ENABLE_MPS_FALLBACK": "1",
            "PYTHONPATH": livePortraitRepo,
            "FACELAPSE_TOOLS": ToolPaths.root().path,
            "PYTHONUNBUFFERED": "1",
        ]) { _, new in new }
        p.currentDirectoryURL = URL(fileURLWithPath: livePortraitRepo)

        var output = ""
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = outPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            output += String(data: data, encoding: .utf8) ?? ""
            // Driver prints "[k/N] file: t" per frame — surface the LATEST
            // marker: the live bar sums each worker's k, and the status text
            // shows this worker's k/N. (FAIL lines from the resilient python
            // driver are tolerated — the harvest only moves files that
            // actually landed.)
            if let regex = Self.driverProgressRegex {
                let full = NSRange(output.startIndex..., in: output)
                var last: NSTextCheckingResult?
                regex.enumerateMatches(in: output, range: full) { m, _, _ in last = m }
                if let m = last, m.numberOfRanges >= 3,
                   let kR = Range(m.range(at: 1), in: output),
                   let nR = Range(m.range(at: 2), in: output),
                   let k = Int(output[kR]), let n = Int(output[nR]) {
                    let tagCopy = tag
                    DispatchQueue.main.async { [weak self] in
                        self?.frontalWorkerProgress[tagCopy] = k
                        let rendered = self?.frontalWorkerProgress.values.reduce(0, +) ?? 0
                        self?.doneCount = min(self?.totalCount ?? 0, rendered)
                        self?.progressText = "worker \(tagCopy): \(k)/\(n)"
                    }
                }
            }
        }
        p.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Worker accounting moves into the harvest completion: the
                // realign-v2 mediapipe pass consumes staging ASYNC after the
                // driver exits, and finishFrontalRun() deletes staging — it
                // must never fire while a realign pass is still reading it.
                guard !self.cancelFlag.isCancelled else {
                    self.frontalProcesses.removeAll { $0 === process }
                    if self.frontalProcesses.isEmpty {
                        self.cleanupStaging()
                        self.finish(.cancelled,
                                    "pose-normalize cancelled — resumable, rerun to retry")
                    }
                    return
                }
                self.harvestFrontalBatch(
                    batch: batch, staging: staging, workerTag: tag,
                    exitStatus: process.terminationStatus) { [weak self] in
                        guard let self else { return }
                        self.frontalProcesses.removeAll { $0 === process }
                        if self.frontalProcesses.isEmpty {
                            if self.cancelFlag.isCancelled {
                                self.cleanupStaging()
                                self.finish(.cancelled,
                                            "pose-normalize cancelled — resumable, rerun to retry")
                            } else {
                                self.finishFrontalRun()
                            }
                        }
                    }
            }
        }
        frontalProcesses.append(p)
        do { try p.run() } catch {
            progressText = "pose-normalize failed to launch: \(error.localizedDescription)"
            frontalProcesses.removeAll { $0 === p }
            if frontalProcesses.isEmpty {
                finish(.failed, progressText)
            }
        }
    }

    /// Move a finished worker's outputs from staging into the frontal tier,
    /// then pulse so the CURRENT person's playlist rebinds and upgraded
    /// frames go live immediately.
    ///
    /// realign-v2: when the mediapipe toolchain is available, staged
    /// renders are first measured and RIGIDLY warped onto the canonical eye
    /// line (tools/mp_realign.py — the pasteback legitimately displaces the
    /// face inside the preserved framing; see FrontalRealign). Rejected renders fall back to
    /// raw exactly as before. `onDone` fires on the main thread once
    /// staging is fully consumed — the caller must not clean up staging or
    /// finish the run before it.
    private func harvestFrontalBatch(
        batch: [Frame], staging: String, workerTag: Int, exitStatus: Int32,
        onDone: @escaping () -> Void
    ) {
        let fm = FileManager.default
        guard let cache = center?.cache else { onDone(); return }
        let staged = (try? fm.contentsOfDirectory(atPath: staging)) ?? []
        let pending = batch.filter { frame in
            !cache.hasFrontal(frame)
                && staged.contains(where: { $0.hasPrefix(frame.faceUUID) })
        }
        guard !pending.isEmpty else { onDone(); return }

        guard FrontalRealign.isAvailable else {
            adoptLegacyVision(
                batch: batch, staging: staging, workerTag: workerTag,
                exitStatus: exitStatus)
            onDone()
            return
        }

        progressText = "worker \(workerTag): mediapipe realign (\(pending.count))…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let report = FrontalRealign.realignStaging(at: staging)
            DispatchQueue.main.async { [weak self] in
                self?.adoptRealigned(
                    report, batch: batch, staging: staging,
                    workerTag: workerTag, exitStatus: exitStatus)
                onDone()
            }
        }
    }

    /// Main thread. Move mediapipe-approved renders into the frontal tier.
    /// NO sidecar writes: sidecars stay raw-space geometry (the shared
    /// per-face slot — the old frontal-space writes poisoned raw-tier
    /// consumers after a tier clear).
    private func adoptRealigned(
        _ report: FrontalRealign.Report?, batch: [Frame], staging: String,
        workerTag: Int, exitStatus: Int32
    ) {
        let fm = FileManager.default
        guard let cache = center?.cache else { return }
        let staged = (try? fm.contentsOfDirectory(atPath: staging)) ?? []
        var moved = 0
        var rejected = 0
        for frame in batch {
            guard !cache.hasFrontal(frame),
                  let hit = staged.first(where: { $0.hasPrefix(frame.faceUUID) })
            else { continue }
            let src = URL(fileURLWithPath: staging).appendingPathComponent(hit)
            // Unmeasured or gated-out renders are not trusted framing-wise
            // — raw fallback (deleting the staged file keeps resume honest).
            guard let result = report?.result(forUUID: frame.faceUUID),
                  result.adoptable else {
                try? fm.removeItem(at: src)
                rejected += 1
                continue
            }
            let dst = cache.frontalURL(for: frame)
            try? fm.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: src, to: dst)
            // The sidecar (if any) was measured on the pre-realign render —
            // its geometry no longer matches the canonical pixels, and the
            // mesh morph warps by it (measured-once-forever cache). Drop it;
            // the next cropLandmarks call re-extracts from the adopted crop.
            try? fm.removeItem(at: cache.landmarksURL(for: frame.faceUUID))
            moved += 1
            frontalDone += 1
            doneCount = frontalDone
        }
        center?.pulse(self, .harvest)
        var text = "worker \(workerTag): +\(moved) frontalized"
        if let report { text += " — \(report.summary)" }
        if rejected > 0 { text += ", \(rejected) → raw fallback" }
        progressText = text
        if exitStatus != 0 {
            progressText =
                "pose-normalize: worker \(workerTag) exited \(exitStatus) (resumable — rerun to retry)"
        }
    }

    /// Degraded-env fallback (no mediapipe venv): the pre-realign-v2 Vision
    /// path, byte-for-byte behavior. Vision landmarks on neural renders
    /// carry constant ~1-inter-eye errors — prefer the mediapipe path.
    private func adoptLegacyVision(
        batch: [Frame], staging: String, workerTag: Int, exitStatus: Int32
    ) {
        let fm = FileManager.default
        guard let cache = center?.cache else { return }
        let staged = (try? fm.contentsOfDirectory(atPath: staging)) ?? []
        var moved = 0
        for frame in batch {
            guard !cache.hasFrontal(frame),
                  let hit = staged.first(where: { $0.hasPrefix(frame.faceUUID) })
            else { continue }
            let src = URL(fileURLWithPath: staging).appendingPathComponent(hit)
            let dst = cache.frontalURL(for: frame)
            try? fm.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: src, to: dst)
            // Rigid alignment + frontal-space landmark sidecar.
            if let data = try? Data(contentsOf: dst),
               let srcCG = CGImageSourceCreateWithData(data as CFData, nil),
               let img = CGImageSourceCreateImageAtIndex(srcCG, 0, nil) {
                if let aligned = FaceAligner.realignToCanonical(image: img),
                   let pts = FaceLandmarks.extract(from: aligned) {
                    let rep = NSBitmapImageRep(cgImage: aligned)
                    try? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])?
                        .write(to: dst, options: .atomic)
                    cache.storeLandmarks(faceUUID: frame.faceUUID, points: pts)
                } else {
                    try? fm.removeItem(at: dst)
                    try? fm.removeItem(at: cache.landmarksURL(for: frame.faceUUID))
                }
            }
            moved += 1
            frontalDone += 1
            doneCount = frontalDone
        }
        center?.pulse(self, .harvest)
        progressText = "worker \(workerTag): +\(moved) frontalized"
        if exitStatus != 0 {
            progressText =
                "pose-normalize: worker \(workerTag) exited \(exitStatus) (resumable — rerun to retry)"
        }
    }

    private func finishFrontalRun() {
        cleanupStaging()
        finish(.done, "\(frontalDone) of \(frontalTotal) faces straightened; the rest keep the original")
    }
}

// MARK: - BatchCenter

/// Owns every per-person batch (materialize + pose-normalize), caps
/// concurrent RUNNING jobs, and queues the rest. Person switches never
/// cancel work — jobs live here, independent of the workspace selection.
///
/// Threading: mutated on the main thread only (SwiftUI actions + job main-
/// thread pulses).
final class BatchCenter: ObservableObject {
    /// Max concurrently RUNNING jobs (of any kind). Extras stay "waiting"
    /// and start automatically as slots free.
    static let maxConcurrent = 2

    @Published private(set) var jobs: [BatchJob] = []

    /// App-side event sink: AppModel refreshes the playlist only for the
    /// current person's job pulses. Set once at AppModel init.
    var onJobPulse: ((BatchJob, BatchJob.Pulse) -> Void)?

    /// Library index — attached after bootstrap (AppModel owns the strong ref).
    fileprivate(set) var database: PhotoLibraryDB?
    func attach(database: PhotoLibraryDB) { self.database = database }

    let cache: CropCache
    /// LivePortrait checkout (with its .venv) the pose workers run from.
    var livePortraitRepo = ToolPaths.livePortrait
    /// Tests have no Photos library to ask.
    var checkPhotos: @Sendable ([String]) -> PhotosAccess = { PhotosAccess.check($0) }
    /// Recolor settings read by materialize jobs at start.
    var colorSettings: (flow: Bool, anchorEvery: Int, strength: Double) = (true, 25, 0.6)

    private var tickerTask: Task<Void, Never>?

    init(cache: CropCache) {
        self.cache = cache
    }

    // MARK: Panel counts

    var runningCount: Int { jobs.filter { $0.phase == .running }.count }
    var waitingCount: Int { jobs.filter { $0.phase == .waiting }.count }
    /// Jobs worth a badge/capsule: queued or running.
    var activeJobs: [BatchJob] { jobs.filter { $0.isActive } }

    func job(for person: Person, kind: BatchJob.JobKind) -> BatchJob? {
        jobs.first { $0.personPK == person.id && $0.kind == kind }
    }

    // MARK: Job lifecycle

    /// Materialize job for person, created/resumed as needed. A terminal job
    /// is RESET and re-enqueued (select == re-materialize, exactly the old
    /// flow; the cache makes it a cheap resume). A waiting/running job is
    /// returned untouched — switching persons never cancels or restarts work.
    @discardableResult
    func ensureMaterializeJob(person: Person) -> BatchJob {
        if let job = job(for: person, kind: .materialize) {
            if job.phase.isTerminal {
                job.resetForRestart()
                schedule()
            }
            return job
        }
        let job = BatchJob(kind: .materialize, person: person)
        append(job)
        schedule()
        return job
    }

    /// Pose-normalize for person: one active job per person; a click while
    /// one is waiting/running is a no-op; after done/cancel a fresh job runs
    /// (filesystem resume skips already-frontal faces).
    @discardableResult
    func startFrontalize(person: Person) -> BatchJob? {
        if let job = job(for: person, kind: .frontalize), job.isActive { return job }
        // Superseded terminal jobs leave the list: one pose job per person
        // (the Batches list showed a pile of old pose rows otherwise —
        // '3 entries for pose-normalize').
        jobs.removeAll { $0.personPK == person.id && $0.kind == .frontalize && !$0.isActive }
        let job = BatchJob(kind: .frontalize, person: person)
        append(job)
        schedule()
        return job
    }

    func cancel(_ job: BatchJob) { job.cancel() }

    private func append(_ job: BatchJob) {
        job.center = self
        jobs.append(job)
    }

    /// Start waiting jobs (FIFO) while running slots are free.
    private func schedule() {
        var running = runningCount
        for job in jobs where job.phase == .waiting {
            guard running < Self.maxConcurrent else { break }
            job.start()
            running += 1
        }
        ensureTicker()
    }

    /// Job → center → app. Main thread only (jobs pulse via main hops).
    func pulse(_ job: BatchJob, _ event: BatchJob.Pulse) {
        // Counts and lists of running work follow every person's jobs.
        if case .phaseChanged = event { objectWillChange.send() }
        onJobPulse?(job, event)
        if job.phase.isTerminal { schedule() }   // slot freed → next waiting starts
    }

    // MARK: Bar-growth ticker (2 Hz, main actor)

    /// One shared ticker grows every running materialize job's working-row
    /// bars. Idles at ~2 Hz while any job exists; exits when none do.
    private func ensureTicker() {
        guard tickerTask == nil else { return }
        tickerTask = Task { @MainActor [weak self] in
            while let self {
                for job in self.jobs where job.kind == .materialize && job.materializing {
                    job.growWorkingRows()
                }
                if self.runningCount == 0 && self.waitingCount == 0 {
                    self.tickerTask = nil
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
}

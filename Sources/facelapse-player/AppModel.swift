import AppKit
import Foundation
import FacelapseCore
import Photos
import ImageIO
import ImageIO

/// A person for the picker grid, with its pre-rendered thumbnail.
struct PersonRow: Identifiable {
    let person: Person
    let thumbnail: NSImage?
    var id: Int64 { person.id }
}

enum AppPhase: Equatable {
    case booting
    /// The Photos library couldn't be read.
    case noAccess
    case pickPerson
    /// Person workspace: player + live materialization table side by side.
    case personWorkspace
}

/// Per-person persisted player state (written on every change).
struct PersistedPlayerSettings: Codable {
    var filters: FilterSettings
    var showLabels: Bool
    var colorBalanceOn: Bool
    var poseNormalizeOn: Bool
    var canonicalView: Bool
    var evenOn: Bool?
    var relitOn: Bool?
    var relitTarget: String?
    var room: Room?
    /// Absent in files older than 2026-12-23, which carry the two below.
    var pacing: Pacing?
    var contentFPS: Double?
    var fadeFrames: Double?
}

/// Live selection controls (direction + quality + density). Codable =
/// persisted per person (settings-<pk>.json) across launches.
struct FilterSettings: Codable, Equatable {
    var maxYawDegrees: Double = 20
    var minQuality: Double = 0.45
    var perMonthKeep: Int = 2
    /// Smooth-path penalty for frames whose crop window hangs past the image
    /// edges (flat-wedge territory). 0 = off.
    var oobWeight: Double = 0
    /// Penalize at-camera faces whose EYES look away or are SQUINTED
    /// (landmark geometry, computed progressively in the background).
    var preferEyeContact: Bool = true
    /// Linear pass through time (uniform slots) vs calendar-month density.
    var evenPacing: Bool = true
    /// Penalize sunglasses faces (ZGLASSESTYPE 2) out of the timeline.
    var excludeSunglasses: Bool = false
    /// Timeline date range (nil bound = unbounded). Filters the playlist,
    /// not the materialize queue.
    var startDate: Date?
    var endDate: Date?

    /// Widened hard-filter used to ACQUIRE (materialize queue + candidate
    /// pool). Must be a superset of every slider position below, otherwise
    /// the sliders are half-dead (raising yaw past 20° used to do nothing —
    /// those frames were never in the pool). Live sliders then cut within
    /// this superset in BOTH directions; new band frames materialize
    /// progressively (playlist only shows cache-hit frames anyway).
    static var acquisitionConfig: CurationConfig { .acquisition }

    var curationConfig: CurationConfig {
        var config = CurationConfig()
        config.maxAbsYaw = max(0.02, maxYawDegrees * .pi / 180)
        config.minQuality = minQuality
        config.perMonthKeep = perMonthKeep
        return config
    }

    var smoothPathConfig: SmoothPathConfig {
        var config = SmoothPathConfig()
        config.wOutOfFrame = oobWeight
        config.wEyesOffCamera = preferEyeContact ? 0.4 : 0
        config.wSquint = preferEyeContact ? 0.35 : 0
        config.evenPacing = evenPacing
        return config
    }
}

/// App state. (MaterializeRow/WorkerFrame moved to BatchJob.swift — per-run
/// state now lives on BatchJob, not here.) Published mutations happen on the main thread; heavy work
/// (DB reads, crop rendering, downloads) runs on background queues.
final class AppModel: ObservableObject {
    @Published var phase: AppPhase = .booting
    @Published var people: [PersonRow] = []
    @Published var status: String = "Opening library snapshot…"
    @Published var playlist: [Frame] = [] {
        didSet {
            // A held length survives photos coming and going.
            var refitted = pacing
            refitted.refit(count: playlist.count)
            if refitted != pacing { pacing = refitted }
        }
    }
    @Published var playlistMeta: (ready: Int, raw: Int, era: String) = (0, 0, "")
    /// Frames actually materialized (cache-hit) within the acquisition set —
    /// the honest progress number for the Materializing badge. (The DP
    /// playlist count stalls when new frames land in already-covered
    /// months, so it can't be the progress signal.)
    @Published private(set) var materializedCount = 0
    /// Bumped on USER-driven re-curation (sliders, strip delete). The next
    /// playlist rebind then resets the player to the first frame. Materialize
    /// growth rebinds keep position instead.
    @Published var playlistResetEpoch = 0
    private var pendingPositionReset = false
    func consumePositionReset() -> Bool {
        defer { pendingPositionReset = false }
        return pendingPositionReset
    }
    private func requestPositionReset() {
        pendingPositionReset = true
        playlistResetEpoch += 1
    }
    @Published var currentFrameDate: String = ""
    @Published var selectedPersonLabel: String = ""
    /// Camera drift: slow zoom + pan within the crop margin (no background
    /// fill needed). Renderer flag.
    @Published var cameraDrift: Bool = false
    /// Date + age overlay on the video.
    @Published var showLabels: Bool = true {
        didSet { saveSettings() }
    }
    /// EXPERIMENTAL canonical view: serve template-warped crops (identical
    /// landmark geometry every frame — consistent feature dots, texture-only
    /// morphs). Baked by `facelapse canonical NAME`; expressions flatten.
    @Published var canonicalView: Bool = false {
        didSet {
            guard canonicalView != oldValue else { return }
            CropCache.preferCanonicalTier = canonicalView
            overlayTemplatePoints = canonicalView
                ? cache.canonicalTemplate(personPK: lastPersonPK) : nil
            tierEpoch += 1
            if canonicalView {
                let covered = rawFrames.filter { cache.hasCanonical($0) }.count
                status = canonicalViewStatus(covered: covered, total: rawFrames.count)
            }
            saveSettings()
        }
    }

    /// Coverage line for the status bar when canonical view flips on.
    private func canonicalViewStatus(covered: Int, total: Int) -> String {
        guard total > 0 else { return "canonical view: no frames" }
        let pct = Int((Double(covered) / Double(total) * 100).rounded())
        return "canonical view: \(covered)/\(total) frames (\(pct)%) — dots identical every frame; rest raw"
    }
    /// The person's canonical template — what the feature-dots overlay
    /// draws in canonical view (identical every frame by construction).
    var overlayTemplatePoints: [CGPoint]?
    /// Hook the renderer consults for overlay template geometry.
    var overlayTemplateProvider: (() -> [CGPoint]?)?
    /// Per-person player settings (filters + view toggles), persisted to
    /// settings-<pk>.json. Restoring suppresses save-back.
    private var restoringSettings = false

    func loadSettings(personPK: Int64) {
        restoringSettings = true
        defer { restoringSettings = false }
        room = nil   // also stops the last person's
        let url = cache.directory
            .appendingPathComponent("settings-\(personPK).json", isDirectory: false)
        if let data = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(PersistedPlayerSettings.self, from: data) {
            filters = s.filters
            showLabels = s.showLabels
            colorBalanceOn = s.colorBalanceOn
            poseNormalizeOn = s.poseNormalizeOn
            canonicalView = s.canonicalView
            evenOn = s.evenOn ?? true
            relitOn = s.relitOn ?? true
            relitTarget = s.relitTarget ?? Lights.standard
            room = s.room
            pacing = s.pacing
                ?? Pacing(legacySpeed: s.contentFPS, legacyFadeFrames: s.fadeFrames)
        } else {
            filters = FilterSettings()
            showLabels = true
            colorBalanceOn = false
            poseNormalizeOn = true
            canonicalView = false
            evenOn = true
            relitOn = true
            relitTarget = Lights.standard
            room = nil
            pacing = Pacing()
        }
        CropCache.preferCanonicalTier = canonicalView
        overlayTemplatePoints = canonicalView
            ? cache.canonicalTemplate(personPK: personPK) : nil
        loadStrangenessScores(personPK: personPK)
    }

    /// Strangeness gate data: per-frame landmark deviation from the person
    /// median (tools/strangeness.py); threshold defaults to that sidecar's
    /// own p95, so the gate self-calibrates per person.
    func loadStrangenessScores(personPK: Int64) {
        CropCache.strangenessScores = [:]
        CropCache.strangenessThreshold = .infinity
        let url = cache.directory
            .appendingPathComponent("raw", isDirectory: true)
            .appendingPathComponent("strangeness-\(personPK).json", isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scores = obj["scores"] as? [String: Double]
        else { return }
        CropCache.strangenessScores = scores
        if let p95 = obj["p95"] as? Double {
            CropCache.strangenessThreshold = p95
        }
        refreshRelitBadges()   // gate state feeds the strip's yellow dots
    }

    func saveSettings() {
        guard !restoringSettings, lastPersonPK != 0 else { return }
        let s = PersistedPlayerSettings(
            filters: filters, showLabels: showLabels,
            colorBalanceOn: colorBalanceOn, poseNormalizeOn: poseNormalizeOn,
            canonicalView: canonicalView, evenOn: evenOn, relitOn: relitOn,
            relitTarget: relitTarget, room: room, pacing: pacing)
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(
                to: cache.directory.appendingPathComponent(
                    "settings-\(lastPersonPK).json", isDirectory: false),
                options: .atomic)
        }
    }
    /// The person's birthday (drives the age label). Persisted per person
    /// in birthdays.json.
    @Published var birthday: Date?
    @Published var currentFrameUNIX: Double?

    private var birthdays: [Int64: Double] = [:]

    func loadBirthdays(personPK: Int64) {
        let url = cache.directory.appendingPathComponent("birthdays.json")
        if let data = try? Data(contentsOf: url),
           let dict = try? JSONDecoder().decode([Int64: Double].self, from: data) {
            birthdays = dict
        } else {
            birthdays = [:]
        }
        birthday = birthdays[personPK].map { Date(timeIntervalSince1970: $0) }
    }

    func saveBirthday() {
        guard lastPersonPK != 0 else { return }
        if let b = birthday { birthdays[lastPersonPK] = b.timeIntervalSince1970 }
        else { birthdays[lastPersonPK] = nil }
        if let data = try? JSONEncoder().encode(birthdays) {
            try? data.write(
                to: cache.directory.appendingPathComponent("birthdays.json"),
                options: .atomic)
        }
    }
    // MARK: - S3 pose-normalize (LivePortrait batch, via BatchCenter)

    /// Faces needing frontalization right now (turned, has raw crop, not
    /// yet done). Feeds the button label.
    @Published private(set) var frontalEligible = 0
    /// Mirrors of the CURRENT person's frontalize batch job (UI bindings —
    /// the actual run state lives on the BatchJob).
    @Published private(set) var frontalRunning = false
    @Published private(set) var frontalProgressText = ""

    func refreshFrontalEligibility() {
        frontalEligible = rawFrames.filter {
            BatchJob.frontalEligible($0, cache: cache)
        }.count
    }

    /// ⌖ button: pose-normalize the CURRENT person, routed through
    /// BatchCenter (queued/started per the concurrency cap; one active
    /// frontalize job per person).
    func startFrontalizeCurrent() {
        guard let person = currentPerson else { return }
        batches.startFrontalize(person: person)
        syncFrontalMirror()
    }

    /// Clear this person's pose-normalized crops (direct file deletion).
    func clearFrontalTier() {
        guard !frontalRunning else { return }
        var n = 0
        var bytes: Int64 = 0
        for f in rawFrames where cache.hasFrontal(f) {
            let u = cache.frontalURL(for: f)
            bytes += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            try? FileManager.default.removeItem(at: u)
            n += 1
        }
        refreshPlaylistFromCache()
        status = "Deleted \(n) straightened photos (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))"
    }

    /// Textures are keyed by faceUUID — a fresh frontal crop needs the old
    /// raw texture evicted so playback picks up the upgrade.
    private func rendererPurgeTextures() {
        rendererRefreshHook?()
    }

    /// Set by RootView: hands the renderer's reloadTextures() to the model
    /// without AppModel owning the renderer.
    var rendererRefreshHook: (() -> Void)?

    /// Playback tempo, persisted per person. PlayerScreen hands it to the
    /// renderer, which the exporter reads.
    @Published var pacing = Pacing() {
        didSet { saveSettings() }
    }
    @Published var filters = FilterSettings() {
        didSet {
            saveSettings()
            // Re-curation is milliseconds (pure metadata); run it on the
            // main thread — @Published state must never mutate off-main.
            Task { @MainActor [weak self] in
                self?.recurateMain()
            }
        }
    }

    @Published var recolorProgress: (done: Int, total: Int)?
    @Published var recolorNote: String = ""
    /// Transient "+N frames" toast when the playlist grows mid-playback.
    @Published var updateToast: String?

    /// Photos the timeline may show: on disk, in the date range, not excluded.
    private func playlistCandidates() -> [Frame] {
        let dated = FrameCurator.filterByDate(
            rawFrames,
            from: filters.startDate?.timeIntervalSince1970,
            to: filters.endDate?.timeIntervalSince1970)
        let allowed = filters.excludeSunglasses
            ? FrameCurator.excludingGlassesTypes(
                dated, values: SmoothPathConfig.defaultSunglassesValues)
            : dated
        return allowed.filter {
            if room != nil {
                guard cache.has($0), roomNotes.allows($0), !roomMissing.contains($0.faceUUID)
                else { return false }
            }
            return cache.hasAnyTier($0) && !excludedFaces.contains($0.faceUUID)
        }
    }

    /// The timeline: "/mo" sets how many photos it holds, and the smooth path
    /// picks them from every candidate within the quality and turn sliders,
    /// matching tilt, expression and light from one to the next. Month-stack
    /// pins ride in as a large per-frame bonus, so a pinned photo wins its
    /// slot whatever the sliders say.
    private func buildPlaylist() -> [Frame] {
        let candidates = playlistCandidates()
        refreshEyeStats(
            for: FrameCurator.hardFiltered(candidates, config: filters.curationConfig))
        var pathConfig = filters.smoothPathConfig
        for uuid in pinnedFaces { pathConfig.perFrameBonus[uuid] = Self.pinBonus }
        let picks = SmoothPath.timeline(
            from: candidates, curation: filters.curationConfig,
            looks: looks, eyeStats: eyeStats, config: pathConfig).frames
        guard let room else { return picks }
        roomPicks = picks
        makeRoomPicks()
        // Only finished ones: a photo in its own place would break the scene.
        return picks.filter { cache.hasRoom($0, room: room) }
    }

    // MARK: - Same room

    /// The room everyone is shown in; nil shows photos where they were taken.
    /// It replaces the other looks, which stay as they were for when it's off.
    @Published var room: Room? {
        didSet {
            guard room != oldValue else { return }
            CropCache.room = room
            roomWork?.stopped = true
            roomWork = nil
            roomMissing = []
            roomStuck = false
            roomPicks = []
            guard !restoringSettings else { return }
            applyTierPreference()
            saveSettings()
            requestPositionReset()
            refreshPlaylistFromCache()
        }
    }
    /// What the timeline will hold once every photo is in the room.
    @Published private(set) var roomPicks: [Frame] = []
    /// None of the originals could be loaded, so it isn't trying any more.
    @Published private(set) var roomStuck = false
    private var roomNotes = CropCache.RoomNotes()
    /// Originals that couldn't be loaded; tried again next time.
    private var roomMissing: Set<String> = []
    private final class RoomWork { var stopped = false, refreshed = Date() }
    private var roomWork: RoomWork?

    /// What makes them; tests put their own here.
    lazy var roomMaker: (
        _ personPK: Int64, _ frames: [Frame], _ everyone: [Frame], _ room: Room,
        _ onProgress: @escaping (Int, Int) -> Void, _ shouldStop: @escaping () -> Bool
    ) -> CropCache.RoomResult = { [cache] in
        cache.makeRooms(personPK: $0, frames: $1, everyone: $2, room: $3,
                        allowNetwork: true, onProgress: $4, shouldStop: $5)
    }

    /// Puts the picked photos in the room, a round at a time: photos that
    /// turn out not to work are replaced by the next best, which need making
    /// too. Ends because each round makes a photo or rules it out for good.
    private func makeRoomPicks() {
        guard let room, roomWork == nil, !roomStuck, phase == .personWorkspace else { return }
        let person = lastPersonPK
        guard currentJob?.isActive != true || cache.hasRoomLight(personPK: person),
              roomPicks.contains(where: { !cache.hasRoom($0, room: room) }) else { return }
        let work = RoomWork(), picks = roomPicks, everyone = rawFrames.filter { cache.has($0) }
        let make = roomMaker
        roomWork = work
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = make(person, picks, everyone, room, { _, _ in
                DispatchQueue.main.async {
                    guard !work.stopped, Date().timeIntervalSince(work.refreshed) > 1.5 else { return }
                    work.refreshed = Date()
                    self?.refreshPlaylistFromCache()
                }
            }, { work.stopped })
            await MainActor.run {
                guard let self, !work.stopped else { return }
                self.roomWork = nil
                self.roomNotes = result.notes
                if result.made == 0, result.missing.count > 2,
                   result.missing.count == picks.filter({
                       result.notes.allows($0) && !self.cache.hasRoom($0, room: room)
                   }).count {
                    self.roomStuck = true
                } else {
                    self.roomMissing.formUnion(result.missing)
                }
                self.refreshPlaylistFromCache()
            }
        }
    }

    /// Background eye-stats (gaze offset + openness) computation for frames
    /// not yet analyzed. Progressive: merges every 25 frames so long first
    /// runs apply early.
    ///
    /// Must terminate: finishing refreshes the playlist, which calls back in
    /// here. So `todo` only takes frames that can make progress — they have a
    /// crop to read, and Vision hasn't already failed on it. (Frames without
    /// a crop come back through the materialize pulses once theirs lands.)
    private func refreshEyeStats(for frames: [Frame]) {
        guard !eyeStatsInFlight else { return }
        let todo = frames.filter {
            eyeStats[$0.faceUUID] == nil
                && !eyeStatsUnavailable.contains($0.faceUUID)
                && (cache.has($0) || cache.hasFrontal($0))
        }
        guard !todo.isEmpty else { return }
        eyeStatsInFlight = true
        let cache = self.cache
        Task.detached(priority: .utility) { [weak self] in
            var out: [String: GazeAnalysis.EyeStats] = [:]
            var unavailable: Set<String> = []
            for frame in todo {
                if let pts = cache.cropLandmarks(faceUUID: frame.faceUUID),
                   let stats = GazeAnalysis.eyeStats(pts) {
                    out[frame.faceUUID] = stats
                } else {
                    unavailable.insert(frame.faceUUID)
                }
                if out.count % 25 == 0, !out.isEmpty {
                    let batch = out
                    out = [:]
                    DispatchQueue.main.async { [weak self] in
                        self?.eyeStats.merge(batch) { _, new in new }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                if !out.isEmpty { self?.eyeStats.merge(out) { _, new in new } }
                self?.eyeStatsUnavailable.formUnion(unavailable)
                self?.eyeStatsInFlight = false
                self?.refreshPlaylistFromCache()
                if self?.pumpAfterEyeStats == true {
                    self?.pumpAfterEyeStats = false
                    self?.pumpAutoChain()
                }
            }
        }
    }

    func setExcluded(_ faceUUID: String, excluded: Bool) {
        if excluded {
            excludedFaces.insert(faceUUID)
        } else {
            excludedFaces.remove(faceUUID)
        }
        persistExclusions()
        requestPositionReset()
        refreshPlaylistFromCache()
    }

    func isExcluded(_ faceUUID: String) -> Bool {
        excludedFaces.contains(faceUUID)
    }

    func loadExclusions(personPK: Int64) {
        let url = cache.directory
            .appendingPathComponent("excluded-\(personPK).json", isDirectory: false)
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            excludedFaces = Set(list)
        } else {
            excludedFaces = []
        }
        loadPins(personPK: personPK)
    }

    /// Month-stack pins (2026-10-11): "use THIS image for this
    /// month". A pinned frame gets a large selection bonus in the smooth
    /// path, so it wins its month while the DP still routes around it
    /// (honest transition costs). Persisted per person like exclusions.
    @Published private(set) var pinnedFaces: Set<String> = []
    static let pinBonus: Double = 10.0

    func togglePin(_ faceUUID: String) {
        if pinnedFaces.contains(faceUUID) {
            pinnedFaces.remove(faceUUID)
        } else {
            pinnedFaces.insert(faceUUID)
        }
        persistPins()
        requestPositionReset()
        refreshPlaylistFromCache()
    }

    func isPinned(_ faceUUID: String) -> Bool {
        pinnedFaces.contains(faceUUID)
    }

    /// Calendar-month key (yyyy-MM) for timeline segmentation + month
    /// stack candidates.
    static func monthKey(_ unix: Double) -> String {
        let c = Calendar.current.dateComponents([.year, .month],
                                               from: Date(timeIntervalSince1970: unix))
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// All materialized candidates for a month (the stack behind the
    /// playlist frame) — oldest first, exclusions INCLUDED (shown dimmed
    /// in the picker; the curation already drops them).
    func candidates(inMonth key: String) -> [Frame] {
        rawFrames
            .filter { Self.monthKey($0.dateUNIX) == key }
            .sorted { $0.dateUNIX < $1.dateUNIX }
    }

    private func loadPins(personPK: Int64) {
        let url = cache.directory
            .appendingPathComponent("pins-\(personPK).json", isDirectory: false)
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            pinnedFaces = Set(list)
        } else {
            pinnedFaces = []
        }
    }

    private func persistPins() {
        guard lastPersonPK != 0 else { return }
        let url = cache.directory
            .appendingPathComponent("pins-\(lastPersonPK).json", isDirectory: false)
        try? JSONEncoder().encode(Array(pinnedFaces)).write(to: url, options: .atomic)
    }

    /// The CURRENT timeline as the single source of truth for relight
    /// bakes (2026-10-13: bake only what's watched — the playlist is
    /// curation+filters+pins+exclusions, far smaller than the candidate
    /// set). tools/relight_tier.py reads back playlist-<pk>.json.
    private func persistPlaylist() {
        guard lastPersonPK != 0, phase == .personWorkspace else { return }
        let url = cache.directory
            .appendingPathComponent("playlist-\(lastPersonPK).json", isDirectory: false)
        let payload: [String: Any] = [
            "generatedAt": Date().timeIntervalSince1970,
            "uuids": playlist.map { $0.faceUUID }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func persistExclusions() {
        guard lastPersonPK != 0 else { return }
        let url = cache.directory
            .appendingPathComponent("excluded-\(lastPersonPK).json", isDirectory: false)
        try? JSONEncoder().encode(Array(excludedFaces)).write(to: url, options: .atomic)
    }

    /// Playlist = curated subset of frames now in cache. When
    /// startPlaybackIfReady, flip to the player on the first playable set.
    /// Refresh playlist + progress counters from cache ground truth.
    /// materializedCount is RECOUNTED (not accumulated): the per-frame "ok"
    /// stream double-counts already-cached frames, which produced nonsense
    /// like 3701/2771. Cost: ~2 FileManager stats per frame at ≥1.5s throttle.
    func refreshPlaylistFromCache(startPlaybackIfReady: Bool = false) {
        refreshFrontalEligibility()
        let ready = buildPlaylist()
        SelectDebug.log("refresh: rawFrames=\(rawFrames.count) ready=\(ready.count) materialized=\(materializedCount) phase=\(phase) pk=\(lastPersonPK)")
        playlist = ready
        persistPlaylist()
        playlistMeta.ready = ready.count
        materializedCount = min(
            rawFrames.filter { cache.hasAnyTier($0) }.count,
            rawFrames.count)
        playlistMeta.raw = rawFrames.count
        func year(_ d: Double) -> Int {
            Calendar(identifier: .gregorian)
                .component(.year, from: Date(timeIntervalSince1970: d))
        }
        if let first = ready.first, let last = ready.last {
            playlistMeta.era = "\(year(first.dateUNIX))–\(year(last.dateUNIX))"
        } else if let first = rawFrames.first {
            playlistMeta.era = "\(year(first.dateUNIX))–…"
        }
    }

    let cache: CropCache
    let colorStrength: Double = 0.6
    /// Color balance ON = player shows the graded fixed/ tier; OFF (default)
    /// = the uncorrected raw/ tier instantly (pure view flip, no re-bake).
    @Published var colorBalanceOn: Bool = false {
        didSet {
            guard colorBalanceOn != oldValue else { return }
            applyTierPreference()
            saveSettings()
        }
    }
    /// `even` pass ON (default) = playback serves the even/ tier (frontal
    /// crops re-toned for timeline luminance/color consistency, baked by
    /// tools/even_pass.py) wherever a file exists. Off = plain frontal.
    @Published var evenOn: Bool = true {
        didSet {
            guard evenOn != oldValue else { return }
            applyTierPreference()
            tierEpoch += 1
            saveSettings()
        }
    }
    /// `relit` pass ON (default) = playback serves the relit/ tier (frontal
    /// crops re-rendered under a constant lighting recipe via LBM, baked by
    /// tools/relight_tier.py). Off = plain frontal/even.
    @Published var relitOn: Bool = true {
        didSet {
            guard relitOn != oldValue else { return }
            applyTierPreference()
            tierEpoch += 1
            saveSettings()
        }
    }
    /// Which relit recipe tier the player serves (relit-window, …).
    /// Switching is an instant flip — per-recipe tiers accumulate.
    @Published var relitTarget: String = Lights.standard {
        didSet {
            guard relitTarget != oldValue else { return }
            applyTierPreference()
            tierEpoch += 1
            saveSettings()
        }
    }
    /// Pose-normalize ON (default) = playback prefers the S3 frontal/ tier
    /// (retargeted + realigned crops). OFF = the pre-S3 view (raw/fixed
    /// only) — a pure texture-source flip, the tier stays on disk.
    @Published var poseNormalizeOn: Bool = true {
        didSet {
            guard poseNormalizeOn != oldValue else { return }
            CropCache.preferFrontalTier = poseNormalizeOn
            tierEpoch += 1
            saveSettings()
        }
    }
    /// TEMP feature overlay (diagnostic for morph/sidecar alignment):
    /// when on, the renderer pushes the current frame's landmark points
    /// (dense 468-pt when available, else 76-pt) as normalized coords.
    @Published var showFeatureOverlay = false
    @Published var overlayPoints: [SIMD2<Float>] = []
    /// Bumped whenever the tier preference flips (user toggle or materialize
    /// pin/unpin) — RootView reloads renderer textures on change.
    @Published var tierEpoch = 0
    /// Relit-bake progress, read from the bake's state file
    /// (relit-<target>/bake-state-<pk>.json, written by
    /// tools/relight_tier.py every 25 frames). Person-AGNOSTIC: any running
    /// bake is shown (the operations strip is every-batch by design). nil
    /// when none is running.
    @Published var relitBakeProgress: (pk: Int64, total: Int, done: Int, bw: Int, target: String, recipe: String)?
    private var relitBakePollTick = 0

    /// True while a relit bake is alive, for ANY person. Gate launches on
    /// this, not on relitBakeProgress: it already holds in the seconds
    /// before a bake writes its first state.
    var relitBakeInFlight: Bool {
        relitBakeProgress != nil || RelitBakeState.livePID(cache: cache.directory) != nil
    }

    /// "Name · " when the running bake belongs to someone other than the
    /// open person; empty otherwise.
    var relitBakeOwnerPrefix: String {
        guard let bake = relitBakeProgress, bake.pk != lastPersonPK else { return "" }
        let name = people.first { $0.id == bake.pk }?.person.displayName
        return "\(name ?? "pk \(bake.pk)") · "
    }

    /// Called from the root poll loop (~every 2s). Enumerates the relit
    /// state files; one small read per file, only while a bake is alive.
    func refreshRelitBakeProgress() {
        guard lastPersonPK != 0 else { return }
        relitBakePollTick += 1
        guard relitBakePollTick % 8 == 0 else { return }  // ~2s at 250ms ticks
        let live = RelitBakeState.live(in: cache.directory)
        let found = live.map {
            (pk: $0.pk, total: $0.total, done: $0.done, bw: $0.bwGuarded ?? 0,
             target: $0.target, recipe: $0.recipe ?? "")
        }
        // tuple != isn't synthesized; compare fields to avoid republish spam
        let wasRunning = relitBakeProgress != nil
        let changed = (found?.pk, found?.total, found?.done, found?.bw,
                       found?.target, found?.recipe)
            != (relitBakeProgress?.pk, relitBakeProgress?.total,
                relitBakeProgress?.done, relitBakeProgress?.bw,
                relitBakeProgress?.target, relitBakeProgress?.recipe)
        if changed { relitBakeProgress = found }
        relitBakeWantedOnly = live?.wantedOnly == true
        // Bake START (current person's bakes): capture that tier's coverage
        // signature — the pump's loop guard only re-bakes a tier when its
        // coverage has changed since this signature. (Not for a handful of
        // photos in the light chooser: the timeline still needs its sweep.)
        if !wasRunning, !relitBakeWantedOnly, let b = relitBakeProgress, b.pk == lastPersonPK {
            relitBakeSigs[bakeSigKey(b.target)] =
                relitRecipeCoverage[b.target]
        }
        // Bake finished -> the GPU freed: continue the auto-chain (a pose
        // pass may have been waiting on the bake, or relit coverage of the
        // current person still has a delta).
        if wasRunning, relitBakeProgress == nil { relitBakeEnded = true }
        // Its last state write comes a moment before it lets go of the lock.
        if relitBakeEnded, !relitBakeInFlight {
            relitBakeEnded = false
            refreshRelitBadges()
            if let light = lightToMake {
                lightToMake = nil
                startRelitBake(target: light)
            } else {
                pumpAutoChain()
            }
        }

        // coverage + strip badges for the selected person (one stats pass;
        // recomputed while a bake lands new files every poll)
        if !rawFrames.isEmpty {
            refreshRelitBadges()
        }
    }

    /// Relit coverage for the SELECTED person (baked/total frontal frames),
    /// refreshed with the bake poll — makes "no relit tier for this person"
    /// visible instead of a silently-inert toggle.
    @Published var relitCoverage: (done: Int, total: Int)?

    /// Per-frame relit badges for the timeline strip: cachedUUIDs have a
    /// relit-<currentTarget> file (green dot), gatedUUIDs are demoted to
    /// fixed/raw by the strangeness gate despite cache (yellow dot).
    /// Sets rather than per-thumb stats — the LazyHStack does O(1)
    /// lookups; recomputed on person switch, tier-preference change, and
    /// the bake poll (files land continuously during a bake).
    @Published private(set) var relitCachedUUIDs: Set<String> = []
    @Published private(set) var relitGatedUUIDs: Set<String> = []

    /// Per-recipe coverage over ~24 TIMELINE samples (split/QA panel
    /// badges): relit-<recipe> file-existence sampled every poll, so the
    /// ~5-minute timeline sweep shows n/24 climbing in place.
    /// (The 512 rung is retired — resolution-locked checkpoint renders
    /// dark mud; badge/coverage/pump all speak the 1024 tier now.)
    @Published private(set) var relitRecipeCoverage: [String: (hits: Int, samples: Int)] = [:]

    /// Per-person pipeline health (tier QA header): how far each stage
    /// actually got. This is the "did the batch tools do anything" answer
    /// at a glance — e.g. even 0 (never baked), frontal 53%.
    struct TierHealth: Equatable {
        var total = 0
        var fixed = 0
        var frontal = 0
        var even = 0
        var relit = 0
        var gateSkips = 0
    }
    @Published private(set) var tierHealth = TierHealth()

    /// One pass over rawFrames building the badge sets + coverage counts +
    /// tier health (~4 cheap file-stats per frame). Main thread —
    /// fileExists is µs-warm; keep it out of render paths, not off-main
    /// (published-state law).
    func refreshRelitBadges() {
        var cached: Set<String> = []
        var gated: Set<String> = []
        let gateOn = CropCache.strangenessGateOn
        let threshold = CropCache.strangenessThreshold
        var h = TierHealth()
        h.total = rawFrames.count
        h.gateSkips = CropCache.strangenessScores.values
            .filter { $0 > threshold }.count
        let fm = FileManager.default
        // Badge + relit-coverage scope = the TIMELINE (playlist): the
        // badges drive the timeline thumbs, and the auto-bake bakes the
        // timeline, so "relit n/m" reads as "what you'll see playing".
        let frames = playlist.isEmpty ? rawFrames : playlist
        // RECIPE CURRENCY, per file: files left over from an older recipe
        // are still served, but the pump must see them as not baked.
        let servedState = RelitBakeState.load(
            cache: cache.directory, target: CropCache.relitTarget, personPK: lastPersonPK)
        var ungatedTotal = 0
        var currentRelit = 0
        for f in frames {
            if fm.fileExists(atPath: cache.fixedURL(for: f).path) { h.fixed += 1 }
            if cache.hasEven(f) { h.even += 1 }
            if cache.hasFrontal(f) { h.frontal += 1 }
            let strange = gateOn &&
                (CropCache.strangenessScores[f.faceUUID]
                    .map { $0 > threshold } ?? false)
            if strange { gated.insert(f.faceUUID); continue }
            ungatedTotal += 1
            // Relit coverage NO LONGER stops at the frontal subset: the
            // ladder sources near-frontal frames from raw (2026-10-13), so
            // a relit file can exist (& serve) for any un-gated frame.
            var servedRelit = false
            if cache.hasRelit(f) {
                h.relit += 1
                servedRelit = true
                if servedState?.isCurrent(
                    cache.relitURL(for: f), recipe: Self.currentRelitRecipe) == true {
                    currentRelit += 1
                }
            }
            if servedRelit { cached.insert(f.faceUUID) }
        }
        relitGatedUUIDs = gated
        relitCachedUUIDs = cached
        // TOTAL = the ladder-eligible set = UNGATED frames (raw counts!
        // the smooth path's picks are near-frontal — the frontal tier
        // doesn't have them, so a frontal-derived total COLLAPSED to 0/0
        // and stage A could never fire on this player's timeline).
        let fullDone = relitOn && servedState != nil ? currentRelit : h.relit
        let changed = relitCoverage?.done != fullDone
            || relitCoverage?.total != ungatedTotal
        if changed { relitCoverage = (done: fullDone, total: ungatedTotal) }
        if h != tierHealth { tierHealth = h }
        // Per-recipe sampled coverage for the split-panel badges.
        // RECIPE CURRENCY here too: file existence alone would count stale
        // files 'done' forever and the pump would never re-sweep.
        var rc: [String: (hits: Int, samples: Int)] = [:]
        let step = max(1, frames.count / 24)
        let sampleCount = max(0, (frames.count + step - 1) / step)
        let idx = stride(from: 0, to: frames.count, by: step)
        for recipe in Lights.all {
            var hits = 0
            if let state = RelitBakeState.load(
                cache: cache.directory, target: recipe, personPK: lastPersonPK) {
                for i in idx where state.isCurrent(
                    cache.relitURL(for: frames[i], target: recipe),
                    recipe: Self.currentRelitRecipe) {
                    hits += 1
                }
            }
            rc[recipe] = (hits: hits, samples: sampleCount)
        }
        // compare hits AND samples (a 0/0 boot-time poll froze the map:
        // hits-only compare = 0==0 → the real 33-sample counts never landed)
        func recipeSig(_ m: [String: (hits: Int, samples: Int)]) -> String {
            m.map { "\($0.key)|\($0.value.hits)|\($0.value.samples)" }
                .sorted().joined(separator: ";")
        }
        if recipeSig(rc) != recipeSig(relitRecipeCoverage) {
            relitRecipeCoverage = rc
        }
    }

    /// Launches the relit tier bake for the CURRENT person from the app —
    /// no terminal. Detached via nohup so it survives app quit; progress
    /// arrives through the same bake-state file the capsule reads. Only
    /// one bake at a time (single MPS/GPU).
    @Published var relitBakeLaunching = false

    /// The recipe the tool bakes when launched flag-less (its defaults).
    /// MUST track tools/relight_tier.py's default recipe string — this is
    /// the coverage-currency key: a tier baked under an older recipe
    /// reads "0 baked" so the pump re-sweeps it (file EXISTENCE lied:
    /// stale-recipe files counted as done, the pump never re-swept, and
    /// the player showed pre-ladder/pre-spill relits forever,
    /// 2026-10-13: 'relit window looks like the original').
    static let currentRelitRecipe = "feather14-g1-s1-srcladder-blend3"

    /// Make a light for the whole timeline, from the light chooser. A run
    /// for only the photos on show gives way to it.
    func makeLight(_ light: String) {
        if relitBakeInFlight, relitBakeWantedOnly {
            lightToMake = light
            relitWanted.removeAll { $0.light != light }   // the rest can wait
            writeWanted(stay: false)
        } else {
            startRelitBake(target: light)
        }
    }

    /// The photos the light chooser is showing and the lights they are
    /// missing, most wanted first. The running bake makes them next; with
    /// none running, one starts for just these.
    func wantRelit(_ photos: [RelitBakeState.Wanted.Photo]) {
        guard relightInstalled, lastPersonPK != 0, lightToMake == nil else { return }
        if photos != relitWanted || !relitWantedWritten {
            relitWanted = photos
            writeWanted(stay: true)
        }
        // Each photo gets one start: a tool that fails isn't tried for ever.
        guard !relitBakeInFlight, !relitBakeLaunching,
              currentJob?.isActive != true,
              let first = photos.first(where: { !relitWantedStarted.contains($0) })
        else { return }
        relitWantedStarted.formUnion(photos)
        startRelitBake(target: first.light, wantedOnly: true)
    }

    /// The light chooser closed.
    func stopWantingRelit() {
        relitWanted = []
        relitWantedStarted = []
        relitWantedWritten = false
        try? FileManager.default.removeItem(at: RelitBakeState.Wanted.url(in: cache.directory))
    }

    /// A whole light can be made now: nothing else is, or only the photos
    /// on show.
    var canMakeLight: Bool {
        relightInstalled && lightToMake == nil && (relitBakeProgress == nil || relitBakeWantedOnly)
    }

    /// Whether photos asked for are being made, or about to be.
    var relitWantedUnderWay: Bool {
        relitBakeLaunching || relitBakeProgress?.pk == lastPersonPK
    }

    private func writeWanted(stay: Bool) {
        let wanted = RelitBakeState.Wanted(pk: lastPersonPK, photos: relitWanted, stay: stay)
        relitWantedWritten = (try? wanted.write(to: cache.directory)) != nil
    }

    private var relitWanted: [RelitBakeState.Wanted.Photo] = []
    private var relitWantedStarted: Set<RelitBakeState.Wanted.Photo> = []
    private var relitWantedWritten = false
    private var relitBakeWantedOnly = false
    private var relitBakeEnded = false
    private var lightToMake: String?

    func startRelitBake(target: String, wantedOnly: Bool = false) {
        SelectDebug.log("startRelitBake: target=\(target) progress=\(relitBakeProgress != nil) launching=\(relitBakeLaunching) pk=\(lastPersonPK)")
        guard !relitBakeLaunching, lastPersonPK != 0 else { return }
        guard !relitBakeInFlight else {
            status = "Already relighting; one kind of light at a time"
            return
        }
        // NOT relitTarget = target: recipes ACCUMULATE — baking a recipe
        // must not silently switch what the player serves (2026-10-13: the
        // golden bake click flipped the served recipe to a 175/1524 tier →
        // the player fell back to the chain for ~every frame → 'served' and
        // 'original' in split mode were identical and it read as relit
        // being broken). 'use recipe' in the menu is the ONLY switcher.
        relitBakeLaunching = true
        do {
            try launchRelitBake(lastPersonPK, target, wantedOnly)
            status = "Relighting (\(target)) is starting"
        } catch {
            status = "Relighting couldn't start: \(error.localizedDescription)"
            relitBakeLaunching = false
            return
        }
        // The tool takes its lock first thing, so by then
        // relitBakeInFlight has taken over from this flag.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.relitBakeLaunching = false
        }
    }

    /// The optional helpers. Without them the app shows photos as taken.
    lazy var relightInstalled = ToolPaths.canRelight
    lazy var straightenInstalled = ToolPaths.canStraighten

    /// Detached launch of tools/relight_tier.py. A property so tests can
    /// watch launches without starting a GPU bake.
    var launchRelitBake: (
        _ personPK: Int64, _ target: String, _ wantedOnly: Bool
    ) throws -> Void = { personPK, target, wantedOnly in
        guard ToolPaths.canRelight else {
            throw AssetLoadError.failed("relighting isn't installed; see the README")
        }
        let script = ToolPaths.script("relight_tier.py")
        let python = ToolPaths.relightPython
        let log = "/tmp/facelapse/relit-bake.log"
        let cmd = "mkdir -p /tmp/facelapse && nohup '\(python)' '\(script)' "
            + "--pk \(personPK) --target \(target)\(wantedOnly ? " --wanted" : "") >> '\(log)' 2>&1 &"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", cmd]
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["FACELAPSE_TOOLS": ToolPaths.root().path]) { _, new in new }
        try p.run()
    }

    struct RelitTableRow {
        let date: Double
        let uuid: String
        let has: [String: Bool]     // recipe → relit file exists
        let strangeness: Double?
        let gated: Bool
        let served: String
        let straightened: Bool      // frontal file exists
        let noRelitTier: String     // the tier the chain serves WITHOUT relit (QA pair's left side)
    }

    /// All baked-relit + chain info per frame for the materializing table.
    /// Rows = every cached frame (not just frontal): the relight ladder
    /// sources near-frontal frames straight from raw (2026-10-13), so
    /// relit coverage extends past the pose-eligible subset.
    func relitTableRows() -> [RelitTableRow] {
        let recipes = Lights.all
        var rows: [RelitTableRow] = []
        for f in rawFrames where cache.has(f) {
            var has: [String: Bool] = [:]
            for r in recipes {
                has[r] = FileManager.default.fileExists(
                    atPath: cache.relitURL(for: f, target: r).path)
            }
            let score = CropCache.strangenessScores[f.faceUUID]
            let gated = CropCache.strangenessGateOn
                && (score.map { $0 > CropCache.strangenessThreshold } ?? false)
            var served = CropCache.preferRawTier ? "raw" : "fixed"
            if CropCache.preferFrontalTier, !gated {
                if CropCache.preferRelitTier, cache.hasRelit(f) {
                    served = "relit-\(CropCache.relitTarget)"
                } else if CropCache.preferEvenTier, cache.hasEven(f) {
                    served = "even"
                } else if cache.hasFrontal(f) {
                    served = "frontal"
                }
            }
            rows.append(RelitTableRow(
                date: f.dateUNIX, uuid: f.faceUUID, has: has,
                strangeness: score, gated: gated, served: served,
                straightened: cache.hasFrontal(f),
                noRelitTier: noRelitTier(f)))
        }
        return rows
    }

    /// The version the QA pair's left thumb and the light chooser compare
    /// relighting against.
    private func noRelitTier(_ f: Frame) -> String {
        if CropCache.preferEvenTier, cache.hasEven(f) { return "even" }
        if cache.hasFrontal(f) { return "frontal" }
        return colorBalanceOn && cache.hasFixed(f) ? "fixed" : "raw"
    }

    // MARK: Choosing a light

    /// The light the player shows now; nil = no relighting. Relit photos only
    /// play while faces are straightened.
    var shownLight: String? { relitOn && poseNormalizeOn ? relitTarget : nil }

    /// The timeline's photos that can play relit, with the lights each one
    /// has been made in. Leftovers from an older recipe don't count: they
    /// would be judged for faults since fixed.
    func lightSamples() -> [LightSample] {
        let states = Dictionary(uniqueKeysWithValues: Lights.all.map {
            ($0, RelitBakeState.load(cache: cache.directory, target: $0, personPK: lastPersonPK))
        })
        return playlist.filter { !relitGatedUUIDs.contains($0.faceUUID) }.map { f in
            LightSample(
                uuid: f.faceUUID, date: f.dateUNIX, plain: noRelitTier(f),
                lights: Set(Lights.all.filter {
                    states[$0]??.isCurrent(
                        cache.relitURL(for: f, target: $0),
                        recipe: Self.currentRelitRecipe) == true
                }),
                unlit: Set(Lights.all.filter {
                    states[$0]??.recipe == Self.currentRelitRecipe
                        && states[$0]??.unlit?.contains(f.faceUUID) == true
                }))
        }
    }

    func useLight(_ light: String?) {
        guard let light else {
            relitOn = false
            return
        }
        poseNormalizeOn = true
        relitTarget = light
        relitOn = true
    }

    /// While a materialization run is active the player is pinned to the raw
    /// tier: mixing fixed/raw crops across a color pass = visible strobing.
    private var tierPinnedRaw = false
    private func applyTierPreference() {
        CropCache.preferRawTier = tierPinnedRaw ? true : !colorBalanceOn
        CropCache.preferEvenTier = evenOn
        CropCache.preferRelitTier = relitOn
        CropCache.relitTarget = relitTarget
        tierEpoch += 1
        // THE ACTUAL RELOAD: tierEpoch alone is read by nobody (the
        // 2026-10-11 'inert toggles' fix only bumped it; the renderer's
        // cached textures survived the flip until the next select/harvest —
        // paused/scrubbed frames showed the OLD tier pixels forever).
        rendererRefreshHook?()
        refreshRelitBadges()   // recipe switch changes which dots apply
        // 'use recipe' = a possibly-EMPTY rung for the new target
        // (2026-10-13: switching relit should KICK OFF a new preview bake).
        // The pump does exactly the sweep if the rung has a delta.
        pumpAutoChain()
    }
    /// How grading is baked on re-grade: flow (rolling anchors) vs global.
    var colorFlow = true
    var anchorEvery: Int = 25
    /// Tighter canonical framing (inter-eye 0.30 vs 0.24). RENDER-SIDE:
    /// flipping this invalidates every baked crop — purge + re-materialize
    /// to see it.
    @Published var tightZoom: Bool = false {
        didSet {
            guard tightZoom != oldValue else { return }
            FaceAligner.Canonical.interEye = tightZoom ? 0.30 : 0.24
        }
    }
    /// Faces the user unchecked — excluded from every playlist (persisted).
    @Published private(set) var excludedFaces: Set<String> = []
    /// True while a materialization run is active: player prefers raw tier.
    @Published private(set) var materializeActive = false
    private var db: PhotoLibraryDB?
    private var rawFrames: [Frame] = []
    /// Per-photo tilt, expression, light and sharpness, for the smooth path.
    /// Written on main (handed over from the job's background pass); read on
    /// main in buildPlaylist.
    private(set) var looks: [String: FaceLook] = [:]
    /// Per-frame eye stats (GazeAnalysis pupil geometry + eye aspect
    /// ratio) — catches at-camera faces whose EYES wander or are squinted.
    /// Computed on background queues (sidecar-memoized), merged on main;
    /// read on main in buildPlaylist.
    private var eyeStats: [String: GazeAnalysis.EyeStats] = [:]
    private var eyeStatsInFlight = false
    /// A bake sweep was held back while the eye pass ran.
    private var pumpAfterEyeStats = false
    /// Crops Vision found no usable eyes in. Not retried until a pose pass
    /// replaces the pixels (see the .harvest pulse).
    private var eyeStatsUnavailable: Set<String> = []
    private var lastPersonPK: Int64 = 0
    /// The selected Person object (batches need it to enqueue per-person jobs).
    private(set) var currentPerson: Person?
    /// The current person's materialize job (drives the Materializing table).
    @Published private(set) var currentJob: BatchJob?
    /// Why the current person's photos can't be loaded, if they can't.
    @Published private(set) var photosAccess = PhotosAccess.working
    /// Throttle for live playlist refreshes while materialization lands
    /// frames (curate+DP is a few ms; don't do it per completed frame).
    private var lastLivePlaylistRefresh: Double = 0
    private var recurateInFlight = false

    /// Every per-person batch (materialize + pose-normalize) lives here —
    /// independent of the workspace selection, so switching persons (or
    /// leaving to the picker) never cancels a running batch.
    let batches: BatchCenter

    init(cache: CropCache = CropCache()) {
        self.cache = cache
        self.batches = BatchCenter(cache: cache)
        batches.onJobPulse = { [weak self] job, event in
            self?.handleJobPulse(job, event)
        }
        batches.colorSettings = (colorFlow, anchorEvery, colorStrength)
    }

    var currentPersonPK: Int64 { lastPersonPK }

    func bootstrap() {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await PhotosAccess.askIfNeeded()
            do {
                let copied = try PhotoLibraryDB.prepareIndexCopy()
                let db = try PhotoLibraryDB(copyAt: copied)
                let people = try db.people()
                let rows: [PersonRow] = people.map { person in
                    let thumb = (try? db.keyFaceJPEG(for: person))
                        .flatMap { $0 }
                        .flatMap { NSImage(data: $0) }
                    return PersonRow(person: person, thumbnail: thumb)
                }
                await MainActor.run {
                    self.db = db
                    self.batches.attach(database: db)
                    self.people = rows
                    self.phase = .pickPerson
                    self.status = "\(rows.count) named people"
                }
            } catch {
                await MainActor.run {
                    self.status = error.localizedDescription
                    self.phase = .noAccess
                }
            }
        }
    }

    /// Select a person: open their workspace and (re)start their materialize
    /// batch via BatchCenter. The batch itself runs independent of the
    /// selection — switching persons (or going back to the picker) never
    /// cancels it. AppModel keeps mirroring the CURRENT person's state for
    /// the playlist machinery (curation, smooth path, player binding).
    func select(person: Person) {
        SelectDebug.log("select(person): \(person.fullName) pk=\(person.id) jobs=\(batches.jobs.count) phases=\(batches.jobs.map { "\($0.personPK):\($0.phase)" })")
        guard dbSnapshot() != nil else { return }
        phase = .personWorkspace
        lastPersonPK = person.id
        currentPerson = person
        lightToMake = nil
        loadExclusions(personPK: person.id)
        loadBirthdays(personPK: person.id)
        loadSettings(personPK: person.id)
        roomNotes = cache.roomNotes(personPK: person.id)
        rendererRefreshHook?()  // tier prefs/template may have changed
        selectedPersonLabel = person.fullName
        status = "Curating…"
        playlist = []
        currentFrameDate = ""

        // Rebind to this person's batch — created/queued/started below. A
        // terminal job is reset and re-enqueued (select == re-materialize;
        // the cache makes that a cheap resume), exactly the old flow.
        let job = batches.ensureMaterializeJob(person: person)
        currentJob = job
        rebindFromJob(job)
        syncTierPin()
        syncFrontalMirror()
        if job.phase == .waiting {
            status = "queued — \(batches.runningCount) running, \(max(0, batches.waitingCount - 1)) ahead of this one"
        }
        refreshPlaylistFromCache()
    }

    /// Starts over with the open person once their photos can be loaded.
    func retryPhotos() {
        guard let person = currentPerson, let job = currentJob, !job.isActive else { return }
        let assets = job.frames.map(\.assetUUID), check = batches.checkPhotos
        Task { [weak self] in
            await PhotosAccess.askIfNeeded()
            let access = await Task.detached { check(assets) }.value
            guard let self, self.currentPerson?.id == person.id else { return }
            job.photosAccess = access
            self.photosAccess = access
            if access == .working { self.select(person: person) }
        }
    }

    // MARK: - Current-person rebinding (job → playlist machinery)

    /// Copy the job's frame list/colors into the playlist inputs. The
    /// playlist ALWAYS reflects the current person — other people's jobs
    /// never touch it (pulses are filtered by personPK).
    private func rebindFromJob(_ job: BatchJob) {
        rawFrames = job.frames
        looks = job.looks
        if photosAccess != job.photosAccess { photosAccess = job.photosAccess }
    }

    /// Raw-tier pin while the current person's materialize batch is active
    /// (queued or running): mixing fixed/raw across a color pass = strobing.
    private func syncTierPin() {
        let active = currentJob?.isActive == true
        materializeActive = active
        tierPinnedRaw = active
        applyTierPreference()
    }

    /// Mirror the current person's frontalize job state into the UI-bound
    /// published fields.
    private func syncFrontalMirror() {
        guard let person = currentPerson else {
            frontalRunning = false
            frontalProgressText = ""
            return
        }
        let job = batches.job(for: person, kind: .frontalize)
        frontalRunning = job?.isActive == true
        frontalProgressText = job?.isActive == true ? (job?.progressText ?? "") : ""
    }

    /// BatchCenter event sink. Pulses from OTHER people's jobs are ignored —
    /// they must not touch this person's playlist or the global status line.
    fileprivate func handleJobPulse(_ job: BatchJob, _ event: BatchJob.Pulse) {
        guard phase == .personWorkspace, job.personPK == lastPersonPK else { return }
        switch event {
        case .rowsChanged:
            // Only this job knows the photos. The straightening pass pulses
            // too; copying its empty looks made the picker choose a different
            // timeline, which was then relit from scratch (2026-12-24).
            if job.kind == .materialize { rebindFromJob(job) }
            // Throttled live refresh while materialization lands frames
            // (curate+DP is a few ms; don't do it per completed frame).
            let now = Date().timeIntervalSince1970
            if now - lastLivePlaylistRefresh >= 1.5 {
                lastLivePlaylistRefresh = now
                refreshPlaylistFromCache()
                // A recipe restored at boot (or switched while the frame
                // set was still empty) pumped against 0/0 and did nothing —
                // now that real frames are bound (and every 1.5s while the
                // pass grows them), the rung sweep gets its real delta.
                pumpAutoChain()
            }
            if job.phase == .running { status = job.progressText }
        case .harvest:
            // Frontal crop landed: rebuild the playlist and evict the old
            // faceUUID-keyed texture so playback picks up the upgrade.
            eyeStatsUnavailable.removeAll()   // new pixels — worth a retry
            refreshPlaylistFromCache()
            rendererRefreshHook?()
        case .phaseChanged:
            mirrorJobPhase(job)
        }
    }

    /// Automatic tier catch-up (2026-10-12: "i want it all to update
    /// automatically"): when a materialize pass lands frames nobody has
    /// pose-normalized yet, run pose; when new frontal crops exist without
    /// relit coverage, run the (incremental, recipe-aware) relit bake.
    /// Strictly SERIAL on the GPU — pose is skipped while a relit bake is
    /// in flight, and the poll re-pumps when the bake finishes. Every
    /// stage is resumable, so re-pumping is always safe.
    ///
    /// Relit-loop guard: B&W-guarded and black-output frames NEVER get
    /// relit files, so `done < total` can hold forever — re-baking against
    /// an unchanged coverage signature would launch empty bakes in a loop.
    /// Only re-bake when coverage changed since the last bake started.
    /// Keyed per person AND recipe: two people's coverage often matches
    /// (0/33 and 0/33), and one must not block the other.
    private var relitBakeSigs: [String: (hits: Int, samples: Int)] = [:]
    private func bakeSigKey(_ recipe: String) -> String { "\(lastPersonPK)-\(recipe)" }
    /// Pose-retry guard (2026-10-12): re-renders of gated-out frames leave
    /// frontalEligible UNCHANGED (13 rejects retry → reject again) and each
    /// re-run appended a fresh job — the pill pile-up + a hot
    /// restart loop. Auto-pose only fires when the eligible set CHANGED
    /// (adoption shrinks it, growth grows it); retries stay manual (⌖).
    /// PER PERSON (2026-10-13: a shared count collided — two people's
    /// both read 17, blocking the second person forever).
    private var poseSigAtLastStart: [Int64: Int] = [:]

    func pumpAutoChain() {
        guard phase == .personWorkspace, lastPersonPK != 0, !rawFrames.isEmpty else {
            return   // boot/restore-time pumps run against empty state — skip silently
        }
        // The room uses the photos as taken.
        if room != nil { return }
        if frontalRunning {
            SelectDebug.log("pump: frontal running")
            return
        }
        if eyeStatsInFlight {
            // The picks are about to change; bakes cover only what's picked.
            SelectDebug.log("pump: eye stats running")
            pumpAfterEyeStats = true
            return
        }
        if relitBakeInFlight {
            SelectDebug.log("pump: bake in flight")
            return
        }
        if straightenInstalled, frontalEligible > 0,
           frontalEligible != poseSigAtLastStart[lastPersonPK, default: -1] {
            poseSigAtLastStart[lastPersonPK] = frontalEligible
            SelectDebug.log("pump: pose delta \(frontalEligible) — starting")
            startFrontalizeCurrent()
            return
        }
        if frontalEligible > 0 {
            SelectDebug.log("pump: pose stable at \(frontalEligible) — leaving retry to the ⌖ button")
        }
        if relitBakeLaunching || !relightInstalled {
            return
        }
        if currentJob?.isActive == true {
            // New photos and the colour pass still change the picks, and a
            // bake covers only the picks it started with: on 2026-12-24, 83
            // of 145 relit photos were no longer in the timeline. The job's
            // end pumps again.
            SelectDebug.log("pump: photos not ready, relight waits")
            return
        }
        refreshRelitBadges()   // the picks may be newer than the counts
        // Only the light in use, or the standard one, so there is something
        // to judge. The others are made on request: all four took hours, and
        // only shade looked good (2026-12-24). Timeline-scoped and
        // signature-guarded; the sampled coverage counts files from an older
        // recipe as missing.
        let light = relitOn ? relitTarget : Lights.standard
        guard let cov = relitRecipeCoverage[light],
              cov.samples > 0, cov.hits < cov.samples,
              !Self.sameSig(relitBakeSigs[bakeSigKey(light)], cov)
        else { return }
        relitBakeSigs[bakeSigKey(light)] = cov
        SelectDebug.log("pump: relit sweep \(light) \(cov.hits)/\(cov.samples) — starting")
        startRelitBake(target: light)
    }

    /// Signature compare (tuples aren't Equatable through Optional).
    private static func sameSig(
        _ a: (hits: Int, samples: Int)?, _ b: (hits: Int, samples: Int)
    ) -> Bool {
        a?.hits == b.hits && a?.samples == b.samples
    }

    private func mirrorJobPhase(_ job: BatchJob) {
        switch job.kind {
        case .materialize:
            syncTierPin()
            photosAccess = job.photosAccess
            switch job.phase {
            case .done:
                looks = job.looks
                refreshPlaylistFromCache()
                status = job.progressText
                pumpAutoChain()
            case .failed:
                status = job.progressText
                if room != nil { refreshPlaylistFromCache() }   // it waited for this job
                if job.emptyResult, job.photosAccess == .working {
                    // Old flow: unsourceable person returns to the picker.
                    phase = .pickPerson
                }
            case .cancelled:
                status = job.progressText
                refreshPlaylistFromCache()
            case .running, .waiting:
                if job.phase == .running { status = job.progressText }
            }
        case .frontalize:
            syncFrontalMirror()
            switch job.phase {
            case .done, .failed, .cancelled:
                refreshFrontalEligibility()
                status = job.progressText
                pumpAutoChain()   // new frontal crops -> incremental relit bake
            case .running, .waiting:
                break
            }
        }
    }

    /// Re-run the color pass over all cached crops with current settings
    /// (colorFlow toggle + strength). Cheap: no photo loads or Vision.
    func recolorNow() {
        guard recolorProgress == nil, !rawFrames.isEmpty else { return }
        recolorProgress = (0, rawFrames.count)
        recolorNote = ""
        let colorFlow = self.colorFlow
        let strength = self.colorStrength
        let anchorEvery = self.anchorEvery
        let pk = self.lastPersonPK
        let cache = self.cache
        let frames = rawFrames.filter { cache.has($0) }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let strongSelf = self else { return }
            var statsList: [ChannelStats?] = []
            for frame in frames {
                if let data = try? Data(contentsOf: cache.rawURL(for: frame)),
                   let s = ColorNormalizer.stats(forCropData: data) {
                    statsList.append(s)
                } else {
                    statsList.append(nil)
                }
            }
            var reference: ColorReference? = nil
            var targets: [ChannelStats?]? = nil
            if colorFlow {
                targets = ColorNormalizer.computeTargets(
                    stats: statsList, anchorEvery: anchorEvery)
            } else if let globalRef = ColorReference.compute(
                from: statsList.compactMap({ $0 })) {
                reference = globalRef
                try? ColorNormalizer.saveReference(
                    globalRef, to: cache.referenceURL(personPK: pk))
            }
            var done = 0
            let total = frames.count
            var failures = 0
            for (frameIndex, frame) in frames.enumerated() {
                defer {
                    done += 1
                    DispatchQueue.main.async {
                        self?.recolorProgress = (done, total)
                    }
                }
                guard let data = try? Data(contentsOf: cache.rawURL(for: frame)),
                      let image = strongSelf.CGImageSourceDecode(data: data) else { failures += 1; continue }
                guard let stats = ColorNormalizer.stats(forDecoded: image) else {
                    failures += 1; continue
                }
                var corrected: CGImage = image
                if strength > 0 {
                    if let target = targets?[frameIndex] {
                        corrected = (try? ColorNormalizer.apply(
                            to: image, target: target, strength: strength)) ?? image
                    } else if let reference {
                        corrected = (try? ColorNormalizer.apply(
                            to: image, cropStats: stats, reference: reference,
                            strength: strength)) ?? image
                    }
                }
                if let out = try? ImageOutput.jpegData(from: corrected) {
                    try? out.write(to: cache.fixedURL(for: frame), options: .atomic)
                } else { failures += 1 }
            }
            await MainActor.run { [weak self] in
                self?.recolorProgress = nil
                self?.recolorNote = failures == 0
                    ? "re-graded \(total) frames"
                    : "re-graded \(total - failures)/\(total) (\(failures) failed)"
            }
        }
    }

    private func CGImageSourceDecode(data: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return nil }
        return image
    }

    /// Re-curate the current person with the current filter settings.
    /// Main-thread only. User-driven → player restarts from the first frame.
    private func recurateMain() {
        guard phase == .personWorkspace, !rawFrames.isEmpty, !recurateInFlight else { return }
        recurateInFlight = true
        defer { recurateInFlight = false }
        requestPositionReset()
        let before = playlist.count
        let ready = buildPlaylist()
        playlist = ready
        persistPlaylist()
        playlistMeta.ready = ready.count
        currentFrameDate = ""
        // Make the cause→effect link visible even when only a few thumbs move.
        if ready.count != before {
            flashToast("timeline → \(ready.count) frames (was \(before))")
        }
    }

    private var toastTask: Task<Void, Never>?
    private func flashToast(_ text: String) {
        updateToast = text
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if !Task.isCancelled { self?.updateToast = nil }
        }
    }

    private func dbSnapshot() -> PhotoLibraryDB? { db }

    /// Test seam: open a person on a fixed frame list, with no library; `job`
    /// stands in for their photo preparation.
    func bindForTesting(personPK: Int64, frames: [Frame], job: BatchJob? = nil) {
        currentJob = job
        phase = .personWorkspace
        lastPersonPK = personPK
        rawFrames = frames
        looks = cache.looks(for: frames)
        playlist = []
    }

    /// Back to the picker. Jobs KEEP RUNNING — that's the point of the
    /// batches panel; their capsules/badges stay visible from the picker.
    func backToPicker() {
        roomWork?.stopped = true
        roomWork = nil
        playlist = []
        rawFrames = []
        looks = [:]
        currentJob = nil
        currentPerson = nil
        if tierPinnedRaw {
            tierPinnedRaw = false
            materializeActive = false
            applyTierPreference()
        }
        frontalRunning = false
        frontalProgressText = ""
        currentFrameDate = ""
        phase = .pickPerson
    }
}

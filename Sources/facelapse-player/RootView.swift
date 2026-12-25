import SwiftUI
import AppKit
import FacelapseCore
import ImageIO
import MetalKit

struct RootView: View {
    @StateObject private var model = AppModel()
    @State private var renderer: TimelapseRenderer?

    var body: some View {
        Group {
            switch model.phase {
            case .booting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text(model.status).font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task { model.bootstrap() }

            case .noAccess:
                NoAccessView(reason: model.status) { model.phase = .booting }

            case .pickPerson:
                ZStack(alignment: .bottom) {
                    if model.people.isEmpty {
                        VStack(spacing: 8) {
                            Text("No named people yet").font(.title2.weight(.semibold))
                            Text("In Photos, open People & Pets and give someone a name. Then reopen Facelapse.")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        PersonPicker(people: model.people, batches: model.batches) { person in
                            model.select(person: person)
                        }
                    }
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 10)
                }
                .onAppear {
                    // Leaving the workspace tears the renderer down cleanly.
                    renderer?.pause()
                    renderer = nil
                }

            case .personWorkspace:
                WorkspaceView(model: model, renderer: $renderer)
            }
        }
        .padding(12)
        .frame(minWidth: 720, minHeight: 540)
    }
}

/// The start screen when the Photos library can't be read.
struct NoAccessView: View {
    let reason: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            AccessMessage(
                title: "Facelapse can't read your Photos library",
                advice: """
                    It finds people through the index Photos keeps on this Mac, and macOS only \
                    lets apps with Full Disk Access read that. Turn on Facelapse there, then \
                    reopen the app. Your photos stay on this Mac, and Facelapse never changes \
                    your library.
                    """,
                button: "Open Full Disk Access…", settings: Self.settings, retry: retry)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static let settings = URL(string:
        "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
}

struct WorkspaceView: View {
    @ObservedObject var model: AppModel
    @Binding var renderer: TimelapseRenderer?
    @State var tab: Int = 0   // 0 = player, 1 = photos, 2 = batches
    @State private var everAutoSwitched = false

    @AppStorage("sidebar.visible") private var showSidebar = true
    /// TEMP SELECT-DEBUG: throttle for the renderer-gate probe. REMOVE once
    /// the stuck-playlist is root-caused.
    @State private var lastGateLog: Double = 0

    var body: some View {
        VStack(spacing: 10) {
            WorkspaceHeader(
                model: model, batches: model.batches, tab: $tab, showSidebar: $showSidebar)
            .onChange(of: model.materializedCount) { materialized in
                // Auto-switch to the player the first time a batch is playable.
                if materialized >= 12 && tab == 1 && !everAutoSwitched {
                    tab = 0
                    everAutoSwitched = true
                }
                createRendererIfReady()
            }
            // Playlist CONTENT changes (slider re-curation, exclusions, DP
            // re-picks) always reach the player — the old count-keyed rebind
            // missed every count-neutral change. User-driven changes reset
            // playback to the first frame; growth keeps position.
            .onChange(of: model.playlist) { pl in
                // A fresh renderer already bound this exact playlist inside
                // createRendererIfReady — skip the redundant re-set.
                if createRendererIfReady() { return }
                guard let renderer else { return }
                DispatchQueue.main.async { [weak model] in
                    guard let model else { return }
                    renderer.setPlaylist(
                        pl, preservePosition: !model.consumePositionReset())
                }
            }
            // Capsule click-through switches persons WITHOUT passing the
            // picker, so this view's identity (and @State) survives — reset
            // the auto-switch latch per person.
            .onChange(of: model.currentJob?.id) { _ in
                everAutoSwitched = false
            }

            if tab != 2, model.photosAccess != .working, model.materializedCount >= 2 {
                PhotosAccessBanner(access: model.photosAccess, retry: model.retryPhotos)
            }
            if tab != 2, model.photosAccess != .working, model.materializedCount < 2 {
                AccessMessage(
                    title: model.photosAccess.title, advice: model.photosAccess.advice,
                    button: "Open Photos access…", settings: PhotosAccess.settings,
                    retry: model.retryPhotos)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tab == 0 {
                if let renderer {
                    PlayerScreen(renderer: renderer, model: model, showSidebar: showSidebar)
                } else {
                    // TEMP SELECT-DEBUG: while stuck on the waiting screen,
                    // log the gate inputs (throttled ≥1s) — distinguishes
                    // "data never became ready" (counts zero) from "SwiftUI
                    // never re-evaluated with ready data". REMOVE once
                    // root-caused.
                    gateStuckProbe
                    VStack(spacing: 10) {
                        ProgressView("Preparing the first photos…")
                        Button("Show progress") { tab = 1 }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if tab == 2 {
                BatchesScreen(
                    batches: model.batches,
                    currentPersonPK: model.currentPersonPK,
                    relitProgress: model.relitBakeProgress,
                    relitPersonName: model.relitBakeProgress.flatMap { p in
                        model.people.first { $0.id == p.pk }?.person.displayName
                    },
                    onOpen: { job in
                        guard job.personPK != model.currentPersonPK else { return }
                        model.select(person: job.person)
                    })
            } else if let job = model.currentJob {
                PhotosScreen(model: model, job: job)
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("No photos for this person yet").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear {
            renderer?.pause()
            renderer = nil
        }
        // Back from System Settings, most likely.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.photosAccess != .working { model.retryPhotos() }
        }
        .task {
            // Relit-bake progress poll on the workspace container: runs on
            // every TAB and survives person switches (the previous home —
            // the boot screen's task — was cancelled the moment boot
            // completed, hiding the capsule everywhere). The person picker
            // has its own per-person batch capsules.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                model.refreshRelitBakeProgress()
                createRendererIfReady()   // for a room, nothing above may have changed
            }
        }
    }

    /// TEMP SELECT-DEBUG probe: throttled log of the renderer-gate inputs
    /// while the waiting screen is showing. Repeating lines with healthy
    /// counts ⇒ SwiftUI never re-evaluated with ready data; zero counts ⇒
    /// data/rebind bug. REMOVE once root-caused.
    private var gateStuckProbe: EmptyView {
        let now = Date().timeIntervalSince1970
        if now - lastGateLog >= 1.0 {
            lastGateLog = now
            SelectDebug.log("gate STUCK: materialized=\(model.materializedCount) playlist=\(model.playlist.count) tab=\(tab) jobPhase=\(model.currentJob.map { String(describing: $0.phase) } ?? "nil") raw=\(model.playlistMeta.raw)")
        }
        return EmptyView()
    }

    /// Create the renderer the moment healthy data exists. Called from BOTH
    /// change handlers (materializedCount + playlist) — creation must not
    /// depend on EITHER value changing: re-selecting a person whose batch is
    /// already running rebinds the frame list instantly, so the count moves
    /// N → N (no onChange) and the old single-hook version stranded the
    /// workspace on "waiting for the first frames…" forever even though
    /// the playlist was fully populated. select() always clears the
    /// playlist first, so the playlist hook always gets a [] → ready
    /// transition to act on. Idempotent via the renderer == nil guard.
    /// Returns true iff a renderer was created (caller then skips its own
    /// setPlaylist — the fresh renderer already bound the playlist).
    @discardableResult
    private func createRendererIfReady() -> Bool {
        guard renderer == nil,
              model.materializedCount >= 2,
              // A room may have nothing to show, ever: its setting is in there.
              !model.playlist.isEmpty || model.room != nil else { return false }
        SelectDebug.log("renderer CREATED (materialized=\(model.materializedCount) playlist=\(model.playlist.count))")
        let r = TimelapseRenderer()
        r.setPlaylist(model.playlist, preservePosition: false)
        r.onFrameDate = { date in
            Task { @MainActor in model.currentFrameDate = date }
        }
        r.onFrameUNIX = { unix in
            Task { @MainActor in model.currentFrameUNIX = unix }
        }
        model.rendererRefreshHook = { [weak r] in r?.reloadTextures() }
        r.overlayHook = { [weak model] pts in
            guard let model, model.showFeatureOverlay else { return }
            Task { @MainActor in model.overlayPoints = pts }
        }
        r.overlayTemplateProvider = { [weak model] in model?.overlayTemplatePoints }
        renderer = r
        return true
    }
}

/// Who is open, which view, and what the app is busy with. Background work
/// gets ONE line here instead of pill pile-ups (2026-10-12); the full
/// list lives in the Batches tab.
struct WorkspaceHeader: View {
    @ObservedObject var model: AppModel
    @ObservedObject var batches: BatchCenter
    @Binding var tab: Int
    @Binding var showSidebar: Bool

    /// Running and queued jobs for any person, plus the relight run.
    private var activeCount: Int {
        batches.activeJobs.count + (model.relitBakeProgress != nil ? 1 : 0)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                model.backToPicker()
            } label: {
                Label("People", systemImage: "chevron.left")
            }
            Text(model.selectedPersonLabel)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            Picker("View", selection: $tab) {
                Text("Player").tag(0)
                Text("Photos").tag(1)
                Text(activeCount == 0 ? "Batches" : "Batches (\(activeCount))").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            if tab != 2 {
                Button {
                    tab = 2
                } label: {
                    activity
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(model.status)\nClick for everything running in the background.")
            }
            if tab == 0 {
                Button {
                    showSidebar.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help(showSidebar ? "Hide the settings" : "Show the settings")
                .accessibilityLabel(showSidebar ? "Hide settings" : "Show settings")
            }
        }
    }

    /// The open person's running job; else the relight run; else the last message.
    @ViewBuilder private var activity: some View {
        let mine = batches.activeJobs.filter { $0.personPK == model.currentPersonPK }
        if let job = mine.first(where: { $0.phase == .running }) ?? mine.first {
            JobHeadline(job: job)
        } else if let room = model.room, !model.roomStuck, model.playlist.count < model.roomPicks.count {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("\(room.title): \(model.playlist.count.formatted()) of \(model.roomPicks.count.formatted())")
            }
        } else if let bake = model.relitBakeProgress {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Relighting \(model.relitBakeOwnerPrefix)\(bake.target): \(bake.done.formatted()) of \(bake.total.formatted())")
            }
        } else {
            Text(model.status)
        }
    }
}

/// Watches its job directly, so the count moves on every tab.
private struct JobHeadline: View {
    @ObservedObject var job: BatchJob

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("\(job.kind.activity): \(job.stageText)")
        }
    }
}

struct PersonPicker: View {
    let people: [PersonRow]
    @ObservedObject var batches: BatchCenter
    let onPick: (Person) -> Void

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                ForEach(people) { row in
                    let personJobs = batches.jobs.filter { $0.personPK == row.person.id }
                    Button(action: { onPick(row.person) }) {
                        VStack(spacing: 6) {
                            if let thumb = row.thumbnail {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 110, height: 110)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.gray.opacity(0.15))
                                    .frame(width: 110, height: 110)
                                    .overlay(Text("👤").font(.largeTitle))
                            }
                            Text(row.person.displayName)
                                .font(.footnote)
                                .lineLimit(1)
                            Text("\(row.person.faceCount) faces")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .topTrailing) {
                        // Running/queued badge: a batch is active for this
                        // person (visible from the picker — jobs survive
                        // person switches).
                        if !personJobs.filter(\.isActive).isEmpty {
                            HStack(spacing: 3) {
                                ForEach(personJobs.filter(\.isActive)) { job in
                                    Text(job.kind.symbol)
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(job.phase == .running ? Color.accentColor : Color.secondary)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(.ultraThinMaterial))
                            .overlay(Capsule().stroke(Color.accentColor.opacity(0.6), lineWidth: 1))
                            .padding(4)
                            .help("Batch running — switching to this person won't interrupt it")
                        }
                    }
                }
            }
            .padding(4)
        }
    }
}

struct PlayerScreen: View {
    let renderer: TimelapseRenderer
    @ObservedObject var model: AppModel
    var showSidebar = true

    @State var playing = true
    @State var scrub: Double = 0
    @State var scrubbing = false
    @State var selectedStripFace: String?
    @State private var spaceMonitor: Any?
    @State private var showCompare = false
    @State private var compareFrame: Frame?
    /// In-player side-by-side tier judging: "original" (no-relit chain =
    /// the even pin falls to frontal/fixed/raw) + every BAKED relit recipe,
    /// each following the main clock. Built once per enable.
    @State private var compareSplit = false
    @State private var splitStreams: [SplitStream] = []

    struct SplitStream {
        let label: String
        let renderer: TimelapseRenderer
        let hits: Int              /// sampled frames the pin covers
        let sampled: Int           /// sample size (24-ish) — hits<sampled = the pin falls back sometimes
    }

    /// "relit window" → "window" (the panel badge's coverage key).
    private func recipeOf(_ label: String) -> String? {
        label.hasPrefix("relit ") ? String(label.dropFirst(6)) : nil
    }
    private func reloadSplit() {
        for s in splitStreams { s.renderer.reloadTextures() }
    }
    /// Build the split panels: probe ~24 playlist samples; "original" pin
    /// = even → frontal/fixed/raw chain fallbacks; ALL FOUR relit recipes
    /// get a panel (2026-10-13: previews for all relights) — an
    /// unbaked recipe honestly serves the chain in its panel with its
    /// 0/n caption until it is asked for.
    private func buildSplitStreams() {
        guard compareSplit, splitStreams.isEmpty, !renderer.playlist.isEmpty else { return }
        let cache = CropCache()
        let playlist = renderer.playlist
        let step = max(1, playlist.count / 24)
        let samples = stride(from: 0, to: playlist.count, by: step).map { playlist[$0] }

        let recipes = Lights.all

        func make(_ tier: String) -> TimelapseRenderer {
            let r = TimelapseRenderer()
            r.setPlaylist(playlist, preservePosition: false)
            r.streamTier = tier
            r.contentFPS = renderer.contentFPS
            r.fadeFrames = renderer.fadeFrames
            r.cameraDrift = renderer.cameraDrift
            r.scrub(to: renderer.position)
            r.positionFollower = renderer
            return r
        }
        // panel 1 = THE PHOTO (raw pin): the true source pixels as the
        // reference — the 'even' pin resolved to frontal/fixed renders
        // (washed neural pixels) and read nothing like the photo
        // (2026-10-13).
        var streams: [SplitStream] = [
            SplitStream(label: "photo (raw)", renderer: make("raw"),
                        hits: samples.count, sampled: samples.count)
        ]
        for r in recipes {
            let hits = samples.filter {
                FileManager.default.fileExists(atPath: cache.relitURL(
                    for: $0, target: r).path)
            }.count
            streams.append(SplitStream(
                label: "relit \(r)", renderer: make("relit-\(r)"),
                hits: hits, sampled: samples.count))
        }
        splitStreams = streams
    }
    /// The playlist frame now on screen (drives the filmstrip's now-playing
    /// border + jump target). Dates are unique after burst dedupe.
    private var currentStripFaceUUID: String? {
        guard let unix = model.currentFrameUNIX else { return nil }
        return renderer.playlist.first { $0.dateUNIX == unix }?.faceUUID
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 10) {
                stage
                transport
                strip
            }
            if showSidebar {
                PlayerSidebar(
                    renderer: renderer, model: model, comparing: $compareSplit,
                    onComparePhoto: {
                        if let frame = renderer.currentDominantFrame {
                            compareFrame = frame
                            showCompare = true
                        }
                    })
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .facelapsePlaying)) { note in
            if let value = note.object as? Bool { self.playing = value }
        }
        .sheet(isPresented: $showCompare) {
            CompareSheet(model: model, frame: compareFrame, mainRenderer: renderer)
        }
        .onAppear {
            renderer.adopt(model.pacing)
            renderer.cameraDrift = model.cameraDrift
            installSpaceMonitor()
        }
        .onChange(of: model.pacing) { renderer.adopt($0) }
        .onChange(of: model.cameraDrift) { renderer.cameraDrift = $0 }
        // Which version of each photo to show has changed.
        .onChange(of: model.tierEpoch) { _ in renderer.reloadTextures() }
        // Split panels follow bakes: when a rung lands files the panels'
        // cached textures are stale (pre-relit fallback loads) — reload.
        .onChange(of: compareSplit) { on in
            if on { buildSplitStreams() } else { splitStreams = [] }
        }
        .onChange(of: model.relitCoverage?.done) { _ in reloadSplit() }
        .onChange(of: model.room) { if $0 != nil { compareSplit = false } }
        .onDisappear {
            if let m = spaceMonitor { NSEvent.removeMonitor(m); spaceMonitor = nil }
        }
        .task {
            renderer.setPlaying(true)
            self.playing = true
            var pollTick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if !scrubbing { scrub = renderer.position }
                pollTick += 1
            }
        }
    }
}

// MARK: - Video, transport, filmstrip

extension PlayerScreen {
    /// The video, as large as the window allows. Dark whatever the system
    /// theme, so the labels over it stay readable.
    var stage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.09))
            if compareSplit, !splitStreams.isEmpty {
                comparison.padding(10)
            } else {
                video
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if let room = model.room, model.playlist.count < 2 {
                Text(PlayerText.preparing(room, model: model))
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Over the last photo shown, which stays put.
                    .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .overlay(alignment: .top) {
            if let toast = model.updateToast {
                Text(toast)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(10)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.updateToast)
        .environment(\.colorScheme, .dark)
    }

    private var video: some View {
        PlayerMTKView(renderer: renderer)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                // Diagnostic: dots ON the features = the morph's geometry is
                // right; dots OFF = stale or wrong sidecar.
                if model.showFeatureOverlay {
                    Canvas { ctx, size in
                        let r: CGFloat = 1.6
                        // Yellow = canonical template geometry (baked
                        // pixels); green = per-frame measured geometry.
                        let dot = model.canonicalView
                            ? Color.yellow.opacity(0.6)
                            : Color.green.opacity(0.55)
                        for p in model.overlayPoints {
                            let rect = CGRect(
                                x: CGFloat(p.x) * size.width - r,
                                y: CGFloat(p.y) * size.height - r,
                                width: r * 2, height: r * 2)
                            ctx.fill(Path(ellipseIn: rect), with: .color(dot))
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if model.showLabels, !model.currentFrameDate.isEmpty {
                    Text(dateAndAge)
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(12)
                }
            }
    }

    private var dateAndAge: String {
        guard let birth = model.birthday?.timeIntervalSince1970,
              let unix = model.currentFrameUNIX,
              let age = PersonAge.label(birthday: birth, date: unix)
        else { return model.currentFrameDate }
        return "\(model.currentFrameDate) · Age \(age)"
    }

    /// Side-by-side judging IN the player (2026-10-12): what plays now,
    /// the untouched photo, and every kind of relighting, on one clock.
    private var comparison: some View {
        let panels = [(label: "Playing now", recipe: String?.none, renderer: renderer)]
            + splitStreams.map {
                (label: recipeOf($0.label)?.capitalized ?? "Original",
                 recipe: recipeOf($0.label), renderer: $0.renderer)
            }
        return VStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: panels.count, by: 3)), id: \.self) { start in
                HStack(spacing: 8) {
                    ForEach(panels[start..<min(start + 3, panels.count)], id: \.label) { panel in
                        VStack(spacing: 3) {
                            PlayerMTKView(renderer: panel.renderer)
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            HStack(spacing: 5) {
                                Text(panel.label)
                                if let recipe = panel.recipe { coverage(of: recipe) }
                            }
                            .font(.caption)
                        }
                    }
                }
            }
        }
    }

    /// How much of the timeline has this lighting; the rest of the panel
    /// shows the photo without it.
    @ViewBuilder private func coverage(of recipe: String) -> some View {
        if let c = model.relitRecipeCoverage[recipe], c.samples > 0 {
            let baking = model.relitBakeProgress?.target == recipe
                && model.relitBakeProgress?.pk == model.currentPersonPK
            let share = Int((Double(c.hits) / Double(c.samples) * 100).rounded())
            Text(baking ? "\(share)%, working" : c.hits == 0 ? "not made yet" : "\(share)%")
                .foregroundStyle(.secondary)
                .help("How much of this timeline has been relit this way. The other photos show without it.")
        }
    }

    var transport: some View {
        VStack(spacing: 6) {
            Slider(
                value: $scrub,
                in: 0...max(1, Double(renderer.playlistCount - 1)),
                onEditingChanged: { editing in self.scrubbing = editing }) {
                    Text("Position")
                }
                .labelsHidden()
                .onChange(of: scrub) { value in
                    if scrubbing { renderer.scrub(to: value) }
                }
            HStack(spacing: 12) {
                Button {
                    self.playing = renderer.togglePlaying()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderedProminent)
                .help("\(playing ? "Pause" : "Play") (space)")
                .accessibilityLabel(playing ? "Pause" : "Play")
                Text("\(PlayerText.clock(scrub / model.pacing.photosPerSecond)) / \(PlayerText.clock(model.pacing.duration(count: model.playlist.count)))")
                    .monospacedDigit()
                if !model.showLabels {
                    Text(model.currentFrameDate).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                TimelineCount(count: model.playlist.count, era: model.playlistMeta.era)
                ExportButton(renderer: renderer, model: model)
            }
            .lineLimit(1)
        }
    }

    /// The timeline's photos: click to seek, select + delete key (or ✕) to
    /// leave one out, same as in the Photos tab.
    var strip: some View {
        TimelineStrip(
            frames: model.playlist,
            selection: $selectedStripFace,
            currentFaceUUID: currentStripFaceUUID,
            model: model,
            relitCached: model.room == nil ? model.relitCachedUUIDs : [],
            relitGated: model.relitGatedUUIDs,
            onPick: { i in
                scrubbing = true
                renderer.scrub(to: Double(i))
                scrub = Double(i)
                scrubbing = false
            },
            onDelete: { face in
                model.setExcluded(face, excluded: true)
            })
    }
}

/// Spacebar toggles play/pause (local key monitor, consumed only when the
/// player screen is visible — other views and controls are unaffected).
extension PlayerScreen {
    func installSpaceMonitor() {
        guard spaceMonitor == nil else { return }
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 49 else { return event }   // spacebar
            DispatchQueue.main.async {
                self.playing = renderer.togglePlaying()
            }
            return nil   // consumed
        }
    }
}

extension Notification.Name {
    static let facelapsePlaying = Notification.Name("facelapse.player.playing")
}

/// How many photos play, and the years they span. Flashes when that changes.
struct TimelineCount: View {
    let count: Int
    let era: String
    @State private var flash = false

    var body: some View {
        Text("\(count.formatted()) photos\(era.isEmpty ? "" : " · \(era)")")
            .monospacedDigit()
            .contentTransition(.numericText())
            .foregroundStyle(flash ? Color.accentColor : Color.secondary)
            .animation(.easeInOut(duration: 0.25), value: count)
            .onChange(of: count) { _ in
                withAnimation(.easeOut(duration: 0.15)) { flash = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    withAnimation(.easeOut(duration: 0.5)) { flash = false }
                }
            }
    }
}

/// Left/right tier pair for one frame, large (2026-10-11: judge the
/// batch stages per image right where they land — 40px table thumbs aren't
/// enough). Decodes both at 320px on demand. Used for relight pairs
/// (frontal vs relit-<target>) and pose pairs (raw vs frontal).
struct RelitPairSheet: View {
    let uuid: String
    let dateLabel: String
    let leftLabel: String
    let leftTier: String
    let rightLabel: String
    let rightTier: String
    let strangeness: Double?
    @Environment(\.dismiss) private var dismiss
    @State private var orig: NSImage?
    @State private var relit: NSImage?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(dateLabel).font(.headline)
                    if let strangeness {
                        Text("Differs from this person's usual face by \(String(format: "%.0f", strangeness)) px")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            HStack(spacing: 16) {
                tile(orig, leftLabel)
                tile(relit, rightLabel)
            }
            Spacer()
        }
        .padding(16)
        .frame(width: 720, height: 480)
        .task {
            let cache = CropCache()
            async let a = Self.decode(cache.cropURL(faceUUID: uuid, tier: leftTier))
            async let b = Self.decode(cache.cropURL(faceUUID: uuid, tier: rightTier))
            orig = await a
            relit = await b
        }
    }

    @ViewBuilder
    private func tile(_ image: NSImage?, _ label: String) -> some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black)
                    .frame(width: 320, height: 320)
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: 320, height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("Not made yet")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(label).font(.caption.weight(.medium))
        }
    }

    private static func decode(_ url: URL) async -> NSImage? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 640,
                ] as [CFString: Any] as CFDictionary
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options)
                else { cont.resume(returning: nil); return }
                cont.resume(returning: NSImage(
                    cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            }
        }
    }
}

/// FCPX/iMovie-style filmstrip of the CURRENT playlist. Click = seek + select.
/// Selected: delete key (or the ✕ badge) drops the frame from the timeline by
/// toggling its exclusion — same source of truth as the materialize checkbox.
/// The now-playing thumb gets an orange border; "⌖ now" scrolls it into view.
struct TimelineStrip: View {
    let frames: [Frame]
    @Binding var selection: String?
    var currentFaceUUID: String?
    let model: AppModel
    /// Relit cache badges (AppModel.relitCachedUUIDs / relitGatedUUIDs):
    /// green dot = relit-<current recipe> file cached and served; yellow =
    /// cached but the strangeness gate demotes the frame to fixed/raw.
    /// Empty sets (default) = no dots — keeps the strip usable without a
    /// model at preview/simple call sites.
    var relitCached: Set<String> = []
    var relitGated: Set<String> = []
    var onPick: (Int) -> Void
    var onDelete: (String) -> Void
    @State private var keyMonitor: Any?
    /// Month whose stack picker is open (yyyy-MM), nil = closed.
    @State private var openMonth: String?

    var body: some View {
        let keys = frames.map { AppModel.monthKey($0.dateUNIX) }
        ScrollViewReader { proxy in
            HStack(spacing: 6) {
                if let currentFaceUUID {
                    Button {
                        proxy.scrollTo(currentFaceUUID, anchor: .center)
                    } label: {
                        Image(systemName: "scope")
                            .frame(width: 22, height: 22)
                            .help("Scroll to the photo that is playing")
                    }
                    .buttonStyle(.plain)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 4) {
                        ForEach(Array(frames.enumerated()), id: \.element.faceUUID) { i, frame in
                            if i == 0 || keys[i - 1] != keys[i] {
                                monthDivider(keys[i])
                            }
                            stripThumb(frame, index: i)
                                .id(frame.faceUUID)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .onChange(of: currentFaceUUID) { uuid in
                        // Keep the now-playing thumb in view while playing.
                        if let uuid { proxy.scrollTo(uuid, anchor: .center) }
                    }
                }
            }
        }
        .frame(height: 84)
        .popover(isPresented: Binding(
            get: { openMonth != nil },
            set: { if !$0 { openMonth = nil } })) {
            if let key = openMonth {
                monthStackPicker(key)
            }
        }
        .onAppear { installKeyMonitor() }
        .onDisappear {
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        }
    }

    @ViewBuilder
    private func stripThumb(_ frame: Frame, index: Int) -> some View {
        let selected = selection == frame.faceUUID
        let nowPlaying = currentFaceUUID == frame.faceUUID
        let pinned = model.isPinned(frame.faceUUID)
        Button {
            // Second tap on the selected thumb deselects it.
            selection = (selection == frame.faceUUID) ? nil : frame.faceUUID
            onPick(index)
        } label: {
            VStack(spacing: 2) {
                FaceThumbView(
                    faceUUID: frame.faceUUID,
                    loadKey: "\(frame.faceUUID)-strip",
                    side: 56)
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .stroke(
                            selected ? Color.accentColor
                                : nowPlaying ? Color.orange
                                : Color.clear,
                            lineWidth: selected ? 2.5 : 2))
                    .overlay(alignment: .bottomLeading) {
                        if relitCached.contains(frame.faceUUID) {
                            Circle()
                                .fill(relitGated.contains(frame.faceUUID)
                                      ? Color.yellow : Color.green)
                                .frame(width: 7, height: 7)
                                .overlay(Circle()
                                    .strokeBorder(.white.opacity(0.8), lineWidth: 0.5))
                                .padding(3)
                                .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if pinned {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.yellow, .black.opacity(0.55))
                                .padding(3)
                                .help("Pinned — wins this month's slot (click the month label to change)")
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Button {
                                onDelete(frame.faceUUID)
                                selection = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white, .red)
                                    .shadow(radius: 2)
                            }
                            .buttonStyle(.plain)
                            .offset(x: 5, y: -5)
                        }
                    }
                Text(isoDayLabel(frame.dateUNIX))
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help(thumbHelp(frame))
    }

    private func thumbHelp(_ frame: Frame) -> String {
        var tips = ["Click: seek here. Selected: delete key removes it from the timeline."]
        if relitCached.contains(frame.faceUUID) {
            tips.append(relitGated.contains(frame.faceUUID)
                ? "Yellow dot: relit cached but strangeness-gated — serves fixed/raw."
                : "Green dot: relit-\(CropCache.relitTarget) cached and served.")
        }
        return tips.joined(separator: " ")
    }

    /// Month boundary in the strip: label + candidate count. Click opens
    /// the stack picker (all materialized candidates for that month).
    private func monthDivider(_ key: String) -> some View {
        let count = model.candidates(inMonth: key).count
        return VStack(spacing: 2) {
            Button {
                openMonth = key
            } label: {
                VStack(spacing: 0) {
                    Text(Self.monthLabel(key))
                        .font(.system(size: 10, weight: .semibold))
                    Text("\(count)")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .help("\(Self.monthLabel(key)): \(count) available. Click to pick which image represents this month.")
            Rectangle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 1, height: 52)
        }
        .padding(.horizontal, 2)
    }

    /// All materialized candidates for one month; click = pin/unpin (star
    /// = wins the month's slot). Excluded frames dim + stay excluded.
    private func monthStackPicker(_ key: String) -> some View {
        let candidates = model.candidates(inMonth: key)
        return VStack(spacing: 8) {
            HStack {
                Text("\(Self.monthLabel(key)) — \(candidates.count) available")
                    .font(.headline)
                Spacer()
                Text("click = pin ★ (wins the month)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(60), spacing: 6), count: 8),
                          spacing: 6) {
                    ForEach(candidates, id: \.faceUUID) { f in
                        let excluded = model.isExcluded(f.faceUUID)
                        Button {
                            model.togglePin(f.faceUUID)
                        } label: {
                            FaceThumbView(
                                faceUUID: f.faceUUID,
                                loadKey: "\(f.faceUUID)-pin",
                                tier: "raw", side: 56)
                                .overlay(RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(
                                        model.isPinned(f.faceUUID) ? Color.yellow : Color.clear,
                                        lineWidth: 2.5))
                                .overlay(alignment: .topTrailing) {
                                    if model.isPinned(f.faceUUID) {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.yellow, .black.opacity(0.55))
                                            .offset(x: 3, y: -3)
                                    }
                                }
                                .opacity(excluded ? 0.35 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(excluded)
                        .help(excluded
                              ? "excluded — un-exclude it in the materialize table first"
                              : isoDayLabel(f.dateUNIX))
                    }
                }
            }
            .frame(maxHeight: 240)
        }
        .padding(12)
        .frame(width: 560)
    }

    private static let monthLabelFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM yyyy"
        return f
    }()

    private static func monthLabel(_ key: String) -> String {
        let parts = key.split(separator: "-")
        guard parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]) else { return key }
        var comps = DateComponents(); comps.year = y; comps.month = m
        guard let d = Calendar.current.date(from: comps) else { return key }
        return monthLabelFormatter.string(from: d)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let sel = selection else { return event }
            switch event.keyCode {
            case 51, 117:            // delete / forward-delete
                onDelete(sel)
                selection = nil
                return nil           // consumed
            case 53:                 // esc clears selection
                selection = nil
                return nil
            default:
                return event
            }
        }
    }
}

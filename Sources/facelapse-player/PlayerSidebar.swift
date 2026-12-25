import FacelapseCore
import SwiftUI

/// The player's settings, grouped by what they change. Only controls live
/// here: anything that must keep working while the sidebar is hidden (texture
/// reloads, pacing) is wired up in PlayerScreen.
struct PlayerSidebar: View {
    let renderer: TimelapseRenderer
    @ObservedObject var model: AppModel
    @Binding var comparing: Bool
    let onComparePhoto: () -> Void

    @AppStorage("sidebar.advanced") private var showAdvanced = false
    @State private var confirmClearStraightened = false
    @State private var choosingLight = false

    static let width: CGFloat = 264
    private static let recipes = Lights.all

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pace
                photos
                look
                onTheVideo
                advanced
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .controlSize(.small)
        .toggleStyle(.checkbox)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(width: Self.width)
    }

    // MARK: - Pace

    private var pace: some View {
        let length = model.pacing.duration(count: model.playlist.count)
        return section("Pace") {
            LabeledSlider(
                "Length", value: PlayerText.length(length),
                position: Binding(
                    get: { length },
                    set: { model.pacing.setDuration($0.rounded(), count: model.playlist.count) }),
                in: 1...max(180, length))
                .help("Total length. Sets the speed to fit, and keeps this length when photos come or go.")
            LabeledSlider(
                "Speed",
                value: String(format: "%.1f photos/s", model.pacing.photosPerSecond),
                position: Binding(
                    get: { model.pacing.photosPerSecond },
                    set: { model.pacing.setSpeed(($0 * 2).rounded() / 2) }),
                in: 1...12)
                .help("Stays put when photos come or go; the length changes instead. Around 3 to 5 leaves time to see each face change.")
            LabeledSlider(
                "Morph",
                value: "\(Int((model.pacing.fade * 100).rounded()))% · \(String(format: "%.2f s", model.pacing.fadeSeconds))",
                position: Binding(
                    get: { model.pacing.fade },
                    set: { model.pacing.setFade(($0 * 10).rounded() / 10) }),
                in: Pacing.fadeRange)
                .help("How much of each photo's time goes to morphing into the next. 100% is always moving; above that, three photos overlap. Slowing down makes the morphs longer too.")
        }
    }

    // MARK: - Photos

    private var photos: some View {
        section("Photos") {
            LabeledSlider(
                "Per month",
                value: model.filters.perMonthKeep == 0 ? "all" : "\(model.filters.perMonthKeep)",
                position: Binding(
                    get: { Double(model.filters.perMonthKeep) },
                    set: {
                        let keep = Int($0.rounded())
                        if keep != model.filters.perMonthKeep { model.filters.perMonthKeep = keep }
                    }),
                in: 0...6)
                .help("How many photos the timeline holds, as photos per month (far left = all). Every photo within the limits below can be picked; the ones that best match their neighbours are. Needs even spacing: with it off, there is one photo per month.")
            LabeledSlider(
                "Head turn", value: "up to \(Int(model.filters.maxYawDegrees))°",
                position: Binding(
                    get: { model.filters.maxYawDegrees },
                    set: {
                        let yaw = $0.rounded()
                        if yaw != model.filters.maxYawDegrees { model.filters.maxYawDegrees = yaw }
                    }),
                in: 1...35)
                .help("Leaves out photos where the head is turned further than this. Low values leave few photos to choose from.")
            LabeledSlider(
                "Quality", value: String(format: "at least %.2f", model.filters.minQuality),
                position: $model.filters.minQuality, in: 0.35...0.8)
                .help("Leaves out photos that Apple Photos scored below this for face quality.")
            LabeledSlider(
                "Avoid cut-off faces",
                value: model.filters.oobWeight < 0.005
                    ? "off" : String(format: "%.2f", model.filters.oobWeight),
                position: $model.filters.oobWeight, in: 0...1.5)
                .help("Steers away from photos where the face sits so close to the edge that the crop runs past it.")

            Toggle("Even spacing", isOn: $model.filters.evenPacing)
                .help("Gives every stretch of time the same share of the video, so months with lots of photos don't take over. Off = one photo per month that has any.")
            Toggle("Prefer eyes on camera", isOn: $model.filters.preferEyeContact)
                .help("Avoids photos where the eyes look away or are squinting. Worked out in the background, so picks can shift for a while.")
            Toggle("No sunglasses", isOn: $model.filters.excludeSunglasses)
                .help("Leaves out every photo with sunglasses, even if that empties a month.")

            VStack(alignment: .leading, spacing: 6) {
                dateRow("From", selection: Binding(
                    get: { model.filters.startDate ?? firstPhotoDate },
                    set: { model.filters.startDate = $0 }))
                dateRow("To", selection: Binding(
                    get: { model.filters.endDate ?? Date() },
                    set: { model.filters.endDate = $0 }))
                if model.filters.startDate != nil || model.filters.endDate != nil {
                    Button("Use all dates") {
                        var all = model.filters
                        all.startDate = nil
                        all.endDate = nil
                        model.filters = all
                    }
                    .buttonStyle(.link)
                }
            }
            .help("Limits the timeline to these dates. Photos outside them are still prepared in the background.")
        }
    }

    /// Where the "From" date starts out while no limit is set.
    private var firstPhotoDate: Date {
        (model.currentJob?.frames.first ?? model.playlist.first)
            .map { Date(timeIntervalSince1970: $0.dateUNIX) } ?? Date()
    }

    private func dateRow(_ title: String, selection: Binding<Date>) -> some View {
        HStack {
            Text(title)
            Spacer()
            DatePicker(title, selection: selection, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
        }
    }

    // MARK: - Look

    private var look: some View {
        section("Look") {
            HStack {
                Text("Same room")
                Spacer()
                Picker("Room", selection: $model.room) {
                    Text("Off").tag(Room?.none)
                    Divider()
                    ForEach(Room.allCases, id: \.self) { Text($0.title).tag(Room?.some($0)) }
                }
                .labelsHidden()
                .fixedSize()
            }
            .help("Shows the person in one place for the whole video: same background, same light. Uses only photos where they can be cut out cleanly.")
            if let room = model.room {
                Text(PlayerText.preparing(room, model: model))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                photoLooks
            }
        }
    }

    /// What can be done to photos in their own surroundings.
    private var photoLooks: some View {
        Group {
            if model.materializeActive {
                Text("Showing originals until the photos are ready.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            covered(Toggle("Straighten faces", isOn: $model.poseNormalizeOn), model.tierHealth.frontal)
                .help("Pose-normalize: shows turned faces re-rendered facing the camera, where that has been done. Off shows the photo as taken; nothing is deleted.")
            covered(Toggle("Even out light and colour", isOn: $model.evenOn), model.tierHealth.even)
                .help("Even pass: keeps brightness and colour steady across the timeline. Applies to straightened photos that have been through tools/even_pass.py.")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle("Relight", isOn: $model.relitOn)
                    Spacer()
                    Picker("Lighting", selection: $model.relitTarget) {
                        ForEach(Self.recipes, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.relitOn)
                }
                if model.relitOn, let note = relightNote {
                    Text(note)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Choose a light…") { choosingLight = true }
                    .disabled(model.playlist.isEmpty || !model.relightInstalled)
                    .help("Flips the same photos between every light, to pick one by eye.")
                    .sheet(isPresented: $choosingLight) { LightChooser(model: model) }
            }
            .help("Shows faces re-rendered under one kind of light, where that has been done. Photos without it are shown normally. Switching light is instant.")
            HStack {
                Toggle("Compare", isOn: $comparing)
                    .toggleStyle(.button)
                    .help("Plays the original next to every kind of relighting, in step.")
                Button("This photo…", action: onComparePhoto)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .help("Shows the current photo at every stage, side by side (⇧⌘C).")
            }
        }
    }

    private var relightNote: String? {
        if !model.relightInstalled { return "Relighting is an optional extra; the README says how to add it." }
        if !model.poseNormalizeOn { return "Only shows with Straighten faces on." }
        if let bake = model.relitBakeProgress {
            return "Relighting \(model.relitBakeOwnerPrefix)\(bake.target): \(bake.done) of \(bake.total)"
        }
        guard let coverage = model.relitCoverage else { return nil }
        return coverage.done == 0
            ? "No photo in this timeline is relit yet."
            : "\(coverage.done) of \(coverage.total) photos in this timeline"
    }

    /// A toggle with how many of the timeline's photos it can change.
    private func covered(_ toggle: some View, _ count: Int) -> some View {
        HStack {
            toggle
            Spacer()
            Text("\(count) of \(model.playlist.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - On the video

    private var onTheVideo: some View {
        section("On the video") {
            Toggle("Date and age", isOn: $model.showLabels)
                .help("Shows the month and age on the video, here and in exports.")
            if let birthday = model.birthday {
                dateRow("Birthday", selection: Binding(
                    get: { birthday },
                    set: { model.birthday = $0; model.saveBirthday() }))
                    .help("Used for the age. Remembered for each person.")
            } else {
                Button("Set birthday…") {
                    model.birthday = firstPhotoDate
                    model.saveBirthday()
                }
                .help("Adds the age to the date. Starts at the first photo's date; change it from there.")
            }
            Toggle("Camera drift", isOn: $model.cameraDrift)
                .help("A slow zoom and pan. Shown in the player only: exports leave it out.")
        }
    }

    // MARK: - Advanced

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                Button(model.frontalRunning
                    ? "Straightening… \(model.frontalProgressText)"
                    : "Straighten \(model.frontalEligible) turned faces") {
                    model.startFrontalizeCurrent()
                }
                .lineLimit(1)
                .disabled(model.frontalRunning || model.frontalEligible == 0 || !model.straightenInstalled)
                .help(model.straightenInstalled
                    ? "Runs by itself after new photos are prepared; use this to retry. About 1.4 s per photo, in the background."
                    : "Straightening is an optional extra; the README says how to add it.")

                Menu("Relight photos") {
                    ForEach(Self.recipes, id: \.self) { recipe in
                        Button(recipe.capitalized) { model.startRelitBake(target: recipe) }
                    }
                }
                .fixedSize()
                .disabled(model.relitBakeProgress != nil || model.relitBakeLaunching || !model.relightInstalled)
                .help("Makes the relit photos for this person, about 4.5 s each, in the background. One kind of light at a time.")

                Button(model.recolorProgress.map { "Re-grading \($0.done) of \($0.total)" }
                    ?? "Redo colour balance") {
                    model.recolorNow()
                }
                .disabled(model.recolorProgress != nil)
                .help("Rebuilds the colour-balanced photos from the originals.")

                Divider()

                Toggle("Colour balance", isOn: $model.colorBalanceOn)
                    .help("Only visible with Straighten faces off; straightened photos use Even out light and colour instead.")
                Toggle("Tight zoom", isOn: $model.tightZoom)
                    .help("Frames the face closer. Only affects photos prepared after you turn it on.")
                Toggle("Canonical view", isOn: $model.canonicalView)
                    .help("Experimental: every face warped to one shape, so expressions flatten. Needs 'facelapse canonical NAME' first.")
                Toggle("Feature dots", isOn: Binding(
                    get: { model.showFeatureOverlay },
                    set: {
                        model.showFeatureOverlay = $0
                        // Dots are sent when the photo changes; ask again for
                        // the one already on screen.
                        renderer.requestOverlayPush()
                    }))
                    .help("Diagnostic: draws the points the morph uses. Dots off the features mean the morph is working from wrong positions.")

                Divider()

                Button("Delete straightened photos…", role: .destructive) {
                    confirmClearStraightened = true
                }
                .disabled(model.frontalRunning)
                .confirmationDialog(
                    "Delete every straightened photo of \(model.selectedPersonLabel)?",
                    isPresented: $confirmClearStraightened) {
                        Button("Delete", role: .destructive) { model.clearFrontalTier() }
                    } message: {
                        Text("Your photo library isn't touched. Making them again takes about 1.4 seconds per photo.")
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        } label: {
            Text("Advanced").font(.headline)
        }
    }

    private func section<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }
}

/// Name on the left, current value on the right, slider underneath. No
/// `step`: macOS draws a tick per step, which turns long ranges into a smear.
/// Callers round in the binding instead.
struct LabeledSlider: View {
    let title: String
    let value: String
    @Binding var position: Double
    let range: ClosedRange<Double>

    init(_ title: String, value: String, position: Binding<Double>, in range: ClosedRange<Double>) {
        self.title = title
        self.value = value
        self._position = position
        self.range = range
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $position, in: range) { Text(title) }
                .labelsHidden()
        }
    }
}

/// Wording shared by the player's views.
enum PlayerText {
    static func length(_ seconds: Double) -> String {
        seconds >= 60 ? clock(seconds) : String(format: "%.1f s", seconds)
    }

    static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// How far the photos for a room are.
    static func preparing(_ room: Room, model: AppModel) -> String {
        let ready = model.playlist.count, all = model.roomPicks.count
        if model.roomStuck {
            return "The original photos can't be loaded. Check your connection, then choose the room again."
        }
        if all < 2 {
            return model.materializeActive ? "Waiting for the photos to be ready."
                : "Not enough photos show \(model.selectedPersonLabel) clearly, with their shoulders in the picture. Try allowing more photos."
        }
        if ready < all {
            return model.materializeActive && !model.cache.hasRoomLight(personPK: model.currentPersonPK)
                ? "Starts when all the photos are ready."
                : "Preparing: \(ready) of \(all) photos."
        }
        return "\(all) photos. Straightening and relighting are off in a room."
    }

    /// What a version of a photo is called on screen, from its cache folder.
    static func version(_ tier: String) -> String {
        switch tier {
        case "raw": return "Original"
        case "fixed": return "Colour balanced"
        case "frontal": return "Straightened"
        case "even": return "Evened out"
        case _ where tier.hasPrefix("room-"):
            return Room(rawValue: String(tier.dropFirst(5)))?.title ?? tier
        default: return tier.hasPrefix("relit-") ? "Relit, \(tier.dropFirst(6))" : tier
        }
    }
}

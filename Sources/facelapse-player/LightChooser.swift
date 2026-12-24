import FacelapseCore
import ImageIO
import SwiftUI

/// The kinds of light a photo can be re-rendered under.
enum Lights {
    static let all = ["window", "shade", "golden", "softbox"]
    /// The one made without asking.
    static let standard = "shade"

    /// nil = no relighting.
    static func name(_ light: String?) -> String { light?.capitalized ?? "None" }
}

/// One photo to judge the lights by.
struct LightSample: Identifiable, Equatable {
    let uuid: String
    let date: Double
    /// Cache folder of the version the player shows without relighting.
    let plain: String
    /// Lights this photo has been made in.
    let lights: Set<String>
    /// Lights it can't be made in: black and white, or no readable face.
    var unlit: Set<String> = []
    var id: String { uuid }

    /// Neither made in this light nor ruled out for it.
    func awaits(_ light: String) -> Bool { !lights.contains(light) && !unlit.contains(light) }

    /// What to relight for the photos on show: the light being looked at,
    /// then the rest, so flipping to them finds them made.
    static func wanted(_ shown: [LightSample], light: String?) -> [RelitBakeState.Wanted.Photo] {
        let lights = (light.map { [$0] } ?? []) + Lights.all.filter { $0 != light }
        return lights.flatMap { light in
            shown.filter { $0.awaits(light) }.map { .init(uuid: $0.uuid, light: light) }
        }
    }

    /// Photos spread over the whole timeline, one from each stretch of it,
    /// preferring those made in the most lights: a photo missing from some
    /// says nothing about them. `round` moves on to other photos.
    static func pick(from photos: [LightSample], count: Int, round: Int) -> [LightSample] {
        guard !photos.isEmpty, count > 0 else { return [] }
        let stretches = min(count, photos.count)
        return (0..<stretches).map { i in
            let stretch = photos[(i * photos.count / stretches)..<((i + 1) * photos.count / stretches)]
            let most = stretch.map(\.lights.count).max() ?? 0
            let best = stretch.filter { $0.lights.count == most }
            // Start mid-stretch, so the first set isn't all stretch starts.
            return best[(best.count / 2 + round) % best.count]
        }
    }
}

/// Pick the light by eye: the same photos in place, flipping between lights.
/// Flipping shows differences that side by side hides; the other page has one
/// photo in every light for a direct comparison.
struct LightChooser: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Page: String, CaseIterable {
        case flip = "Several photos", together = "One photo, every light"
    }

    @State private var page: Page
    @State private var light: String?
    @State private var photos: [LightSample] = []
    @State private var samples: [LightSample] = []
    @State private var round = 0
    @State private var photo = 0
    @State private var peeking = false
    @StateObject private var pictures = LightPictures()

    static let size = CGSize(width: 880, height: 700)
    private static let options: [String?] = [nil] + Lights.all

    init(model: AppModel, page: Page = .flip) {
        self.model = model
        _page = State(initialValue: page)
        _light = State(initialValue: model.shownLight)
    }

    var body: some View {
        VStack(spacing: 14) {
            header
            Group {
                if samples.isEmpty {
                    Text("There are no photos in the timeline yet.")
                        .foregroundStyle(.secondary)
                } else if page == .flip {
                    severalPhotos
                } else {
                    onePhoto
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            lightButtons
            footer
        }
        .padding(18)
        .frame(width: Self.size.width, height: Self.size.height)
        .onAppear { refresh() }
        // Photos arrive while a light is being made.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if photos.contains(where: { photo in Lights.all.contains(where: photo.awaits) }) {
                    refresh()
                }
            }
        }
        .onChange(of: light) { _ in ask() }
        .onChange(of: photo) { _ in ask() }
        .onChange(of: page) { _ in ask() }
        .onDisappear { model.stopWantingRelit() }
    }

    // MARK: - Photos

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Choose a light").font(.title2.weight(.semibold))
                Text(page == .flip
                    ? "Flip between the lights below, or press 1 to 5. Hold the mouse on the photos to see them without relighting."
                    : "Click the version you like best.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Show", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }

    private var severalPhotos: some View {
        let shown = peeking ? nil : light
        return rows(samples.map { sample in
            AnyView(tile(sample, shown, caption: monthLabel(sample.date)))
        })
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !peeking { peeking = true } }
            .onEnded { _ in peeking = false })
    }

    @ViewBuilder private var onePhoto: some View {
        let sample = samples[min(photo, samples.count - 1)]
        VStack(spacing: 8) {
            rows(Self.options.map { option in
                AnyView(Button { light = option } label: {
                    tile(sample, option, caption: Lights.name(option), chosen: option == light)
                }
                .buttonStyle(.plain))
            })
            HStack(spacing: 12) {
                Button { photo -= 1 } label: { Image(systemName: "chevron.left") }
                    .disabled(photo == 0)
                    .help("Earlier photo")
                Text(monthLabel(sample.date)).monospacedDigit().frame(width: 130)
                Button { photo += 1 } label: { Image(systemName: "chevron.right") }
                    .disabled(photo >= samples.count - 1)
                    .help("Later photo")
            }
        }
    }

    private func rows(_ tiles: [AnyView]) -> some View {
        VStack(spacing: 10) {
            ForEach(Array(stride(from: 0, to: tiles.count, by: 3)), id: \.self) { start in
                HStack(spacing: 10) {
                    ForEach(start..<min(start + 3, tiles.count), id: \.self) { tiles[$0] }
                }
            }
        }
    }

    private func tile(
        _ sample: LightSample, _ light: String?, caption: String, chosen: Bool = false
    ) -> some View {
        let made = light.map(sample.lights.contains) ?? true
        return VStack(spacing: 3) {
            Color.black
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let picture = pictures.picture(sample, made ? light : nil) {
                        Image(nsImage: picture).resizable().scaledToFill()
                            .opacity(made ? 1 : 0.35)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !made {
                        HStack(spacing: 6) {
                            if let light, sample.awaits(light), model.relitWantedUnderWay {
                                ProgressView().controlSize(.small)
                                Text("Relighting…")
                            } else {
                                Text(light.map(sample.unlit.contains) == true
                                    ? "Can't be relit" : "Not relit")
                            }
                        }
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(10)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if chosen {
                        RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3)
                    }
                }
            Text(caption)
                .font(.caption.weight(chosen ? .semibold : .regular))
                .foregroundStyle(chosen ? .primary : .secondary)
        }
    }

    // MARK: - Lights

    private var lightButtons: some View {
        HStack(spacing: 8) {
            ForEach(Array(Self.options.enumerated()), id: \.offset) { i, option in
                let chosen = option == light
                Button { light = option } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 5) {
                            Text("\(i + 1)").foregroundStyle(.secondary)
                            Text(Lights.name(option)).fontWeight(.semibold)
                        }
                        Text(status(option)).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        chosen ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(chosen ? Color.accentColor : .clear, lineWidth: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [])
            }
        }
    }

    /// How far each light has got in this timeline.
    private func status(_ option: String?) -> String {
        let use = option == model.shownLight ? "In use" : nil
        guard let option else { return use ?? "Without relighting" }
        let made = photos.filter { $0.lights.contains(option) }.count
        let working = model.relitBakeProgress?.target == option
            && model.relitBakeProgress?.pk == model.currentPersonPK
        let waiting = photos.contains { $0.awaits(option) }
        let progress = made == 0 ? (working ? "Starting" : "Not made yet")
            : !waiting ? (use == nil ? "All photos" : nil)
            : "\(made) of \(photos.count)\(working ? ", working" : "")"
        return [use, progress].compactMap { $0 }.joined(separator: " · ")
    }

    private func canMake(_ light: String) -> Bool {
        photos.contains { $0.awaits(light) } && model.canMakeLight
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Other photos") { round += 1; photo = 0; choosePhotos() }
                .disabled(photos.count <= samples.count)
                .help("Shows different photos from the same timeline.")
            if let light, canMake(light) {
                Button("Make \(Lights.name(light))") { model.makeLight(light) }
                    .disabled(model.relitBakeLaunching)
                    .help("Relights this timeline's photos this way, in the background. Black and white photos are skipped.")
            }
            if light != nil, !model.poseNormalizeOn {
                Text("Also turns on Straighten faces, which relighting needs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(light.map { "Use \(Lights.name($0))" } ?? "Use no relighting") {
                model.useLight(light)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(photos.isEmpty)
        }
    }

    // MARK: - Loading

    private func refresh() {
        photos = model.lightSamples()
        if samples.isEmpty {
            choosePhotos()
        } else {
            // Same photos, newly made lights.
            let now = Dictionary(photos.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
            samples = samples.map { now[$0.uuid] ?? $0 }
        }
        pictures.load(samples, from: model.cache)
        ask()
    }

    private func choosePhotos() {
        samples = LightSample.pick(from: photos, count: 6, round: round)
        pictures.load(samples, from: model.cache)
        ask()
    }

    /// Have the photos on show relit first.
    private func ask() {
        guard !samples.isEmpty else { return }
        let shown = page == .flip ? samples : [samples[min(photo, samples.count - 1)]]
        model.wantRelit(LightSample.wanted(shown, light: light))
    }

    private func monthLabel(_ unix: Double) -> String {
        Date(timeIntervalSince1970: unix).formatted(.dateTime.month(.wide).year())
    }
}

/// Every sample in every light, decoded up front so flipping is instant.
final class LightPictures: ObservableObject {
    @Published private var pictures: [String: NSImage] = [:]
    private var wanted: Set<String> = []

    private static func key(_ sample: LightSample, _ light: String?) -> String {
        "\(light.map { "relit-\($0)" } ?? sample.plain)/\(sample.uuid)"
    }

    func picture(_ sample: LightSample, _ light: String?) -> NSImage? {
        pictures[Self.key(sample, light)]
    }

    func load(_ samples: [LightSample], from cache: CropCache) {
        var urls: [String: URL] = [:]
        for sample in samples {
            urls[Self.key(sample, nil)] = cache.cropURL(faceUUID: sample.uuid, tier: sample.plain)
            for light in sample.lights {
                urls[Self.key(sample, light)] = cache.cropURL(
                    faceUUID: sample.uuid, tier: "relit-\(light)")
            }
        }
        let missing = urls.filter { !wanted.contains($0.key) }
        wanted = Set(urls.keys)
        pictures = pictures.filter { wanted.contains($0.key) }
        for (key, url) in missing {
            DispatchQueue.global(qos: .userInitiated).async {
                let picture = Self.decode(url)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.wanted.contains(key) else { return }
                    if let picture { self.pictures[key] = picture }
                    else { self.wanted.remove(key) }   // try again next time
                }
            }
        }
    }

    private static func decode(_ url: URL) -> NSImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 560,   // the largest tile at 2×
        ] as [CFString: Any] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

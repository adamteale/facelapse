import SwiftUI
import MetalKit
import FacelapseCore

/// Play the tiers side by side (2026-10-12: "could the player preview
/// all the different options at once in parallel players? It would make it
/// easier to see which works better — normal, pose-normalise and the
/// different relight options").
///
/// NOT resource-heavy: every tier is a pre-baked crop read off disk — no
/// per-frame generation. Each stream is a lightweight TimelapseRenderer
/// instance with its own small texture LRU (~MBs) and one MTKView. One
/// master clock: the first stream plays; every other stream copies the
/// master's position each draw, so the streams stay frame-locked while
/// each still renders its FULL chain (tri-blend, dominant-pair mesh morph,
/// camera drift — copied from the tuned main renderer).
struct TierPlaySheet: View {
    @ObservedObject var model: AppModel
    let mainRenderer: TimelapseRenderer
    @Environment(\.dismiss) private var dismiss

    struct Stream {
        let label: String
        let note: String
        let renderer: TimelapseRenderer
    }

    @State private var streams: [Stream] = []
    @State private var playing = true
    @State private var scrub: Double = 0

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("playing the tiers — one clock, \(streams.count) streams")
                    .font(.headline)
                Spacer()
                Button(playing ? "⏸ pause" : "▶ play") {
                    playing.toggle()
                    streams.first?.renderer.isPlaying = playing
                }
                .buttonStyle(.borderedProminent)
                Button("done") { dismiss() }
            }
            if streams.isEmpty {
                ProgressView("preparing streams…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 2) {
                    Slider(value: $scrub, in: 0...Double(max(0, mainRenderer.playlistCount - 1)))
                        .onChange(of: scrub) { mainRenderer.scrub(to: $0) }
                    HStack {
                        Text(model.currentFrameDate).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("fade \(Int((model.pacing.fade * 100).rounded()))% · \(String(format: "%.1f", model.pacing.photosPerSecond)) photos/s")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(360), spacing: 12), count: 2),
                              spacing: 12) {
                        ForEach(streams, id: \.label) { s in
                            VStack(spacing: 4) {
                                HStack {
                                    Text(s.label).font(.caption.weight(.semibold))
                                    Spacer()
                                    Text(s.note).font(.caption2).foregroundStyle(.tertiary)
                                }
                                PlayerMTKView(renderer: s.renderer)
                                    .frame(width: 340, height: 340)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 780, height: 780)
        .onAppear(perform: buildStreams)
        .onDisappear { streams.removeAll() }
        // Bakes land files under these streams — a stale LRU would keep
        // showing pre-relit fallback pixels ('relit looks like original',
        // 2026-10-13). Reload on any coverage change (~2s poll).
        .onChange(of: model.relitCoverage?.done) { _ in reloadAll() }
        .onChange(of: model.relitCoverage?.done) { _ in reloadAll() }
    }

    private func reloadAll() {
        for s in streams { s.renderer.reloadTextures() }
    }

    /// One stream per comparable tier: the graded baseline, the pose tier,
    /// and every baked relit recipe. Each gets the tuned temporal settings
    /// (fade + fps + drift) so comparison is like-for-like with the player.
    private func buildStreams() {
        guard streams.isEmpty, !mainRenderer.playlist.isEmpty else { return }
        let cache = CropCache()
        let playlist = mainRenderer.playlist
        let probe = playlist[playlist.count / 2]

        var specs: [(label: String, note: String, tier: String)] = [
            ("normal (graded)", "fixed tier — the baseline view", "fixed"),
            ("pose-normalized", "S3 render (gated frames serve graded)", "frontal"),
        ]
        for recipe in Lights.all {
            // include only recipes with anything baked for this person
            if playlist.contains(where: { cache.relitURL(for: $0, target: recipe).exists })
                || cache.relitURL(for: probe, target: recipe).exists {
                specs.append(("relit \(recipe)", "LBM recipe over the frontal tier",
                              "relit-\(recipe)"))
            }
        }

        var built: [Stream] = []
        for spec in specs {
            let r = TimelapseRenderer()
            r.setPlaylist(playlist, preservePosition: false)
            r.streamTier = spec.tier
            r.contentFPS = mainRenderer.contentFPS
            r.fadeFrames = mainRenderer.fadeFrames
            r.cameraDrift = mainRenderer.cameraDrift
            r.scrub(to: mainRenderer.position)
            built.append(Stream(
                label: spec.label, note: spec.note, renderer: r))
        }
        // master = first stream; everyone else follows its clock
        for i in 1..<built.count { built[i].renderer.positionFollower = built[0].renderer }
        built[0].renderer.isPlaying = playing
        streams = built
        scrub = mainRenderer.position
    }
}

extension URL {
    fileprivate var exists: Bool { FileManager.default.fileExists(atPath: path) }
}
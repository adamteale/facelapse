import SwiftUI
import AppKit
import FacelapseCore

/// Parallel tier comparison for the CURRENT frame (2026-10-11):
/// the same face rendered from every available source — raw, graded,
/// frontal, even, and each baked relit recipe — side by side. Judging
/// tiers by toggling swaps the *source chain* (gated frames fall back to
/// raw, even-vs-frontal tone differs), which makes serial A/B unfair; the
/// grid shows everything at once. Missing tiers gray out with why.
struct CompareSheet: View {
    let model: AppModel
    let frame: Frame?
    @Environment(\.dismiss) private var dismiss
    @State private var showPlaying = false
    private let mainRenderer: TimelapseRenderer?

    init(model: AppModel, frame: Frame?, mainRenderer: TimelapseRenderer? = nil) {
        self.model = model
        self.frame = frame
        self.mainRenderer = mainRenderer
    }

    private struct Tile {
        let label: String
        let note: String
        let image: NSImage?
    }

    private func tile(_ label: String, _ note: String, _ url: URL?) -> Tile {
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            return Tile(label: label, note: "not baked", image: nil)
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
        ] as [CFString: Any] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options)
        else {
            return Tile(label: label, note: "unreadable", image: nil)
        }
        return Tile(label: label, note: note, image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
    }

    private static func dayLabel(_ unix: Double) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM"
        return fmt.string(from: Date(timeIntervalSince1970: unix))
    }

    private var tiles: [Tile] {
        guard let frame else { return [] }
        let target = CropCache.relitTarget
        return [
            tile("raw", "source crop", model.cache.rawURL(for: frame)),
            tile("graded", "fixed tier", model.cache.fixedURL(for: frame)),
            tile("frontal", "pose-normalized (S3)", model.cache.frontalURL(for: frame)),
            tile("even", "tone-matched", model.cache.evenURL(for: frame)),
            tile("relit window", "lighting recipe", model.cache.relitURL(for: frame, target: "window")),
            tile("relit shade", "lighting recipe", model.cache.relitURL(for: frame, target: "shade")),
            tile("relit golden", "lighting recipe", model.cache.relitURL(for: frame, target: "golden")),
            tile("relit softbox", "lighting recipe", model.cache.relitURL(for: frame, target: "softbox")),
        ]
    }

    var body: some View {
        if showPlaying, let mainRenderer {
            TierPlaySheet(model: model, mainRenderer: mainRenderer)
        } else {
        VStack(spacing: 12) {
            HStack {
                Text("compare — current frame across tiers").font(.headline)
                Spacer()
                if let frame {
                    Text("\(model.selectedPersonLabel) · \(Self.dayLabel(frame.dateUNIX)) · \(frame.faceUUID.prefix(8))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("▶ play tiers") { showPlaying = true }
                    .help("Play all tiers side by side, frame-locked to one clock — judge tri-blend, morphs and seams live, not frozen.")
                Button("done") { dismiss() }
            }
            if frame == nil {
                Text("no current frame").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(300), spacing: 12), count: 3),
                              spacing: 12) {
                        ForEach(Array(tiles.enumerated()), id: \.offset) { _, t in
                            VStack(spacing: 4) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.black)
                                        .frame(width: 280, height: 280)
                                    if let img = t.image {
                                        Image(nsImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 280, height: 280)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    } else {
                                        Text(t.note)
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Text(t.label).font(.caption.weight(.medium))
                                Text(t.note).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 980, height: 720)
        }
    }
}

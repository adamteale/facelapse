import SwiftUI
import AppKit
import FacelapseCore

final class ExportState: ObservableObject {
    @Published var progress: (done: Int, total: Int)?
    @Published var step = ExportState.exporting
    static let exporting = "Exporting", preparing = "Loading full-size photos"
    @Published var doneLabel: String?
}

struct ExportButton: View {
    let renderer: TimelapseRenderer
    @ObservedObject var model: AppModel
    @StateObject private var state = ExportState()
    struct Format {
        let label: String
        let shape: ExportShape
        let width: Int
    }
    /// 1080 wide is what phones and Instagram show.
    static let formats = [
        Format(label: "Square, 1080 × 1080", shape: .square, width: 1080),
        Format(label: "Instagram portrait, 1080 × 1350", shape: .portrait, width: 1080),
        Format(label: "Story or reel, 1080 × 1920", shape: .story, width: 1080),
    ]
    /// Photos carry detail up to 1440, so 4K is enlarged, not sharper; from
    /// 1440 up the file is HEVC for quality per bit.
    static let otherSquares = [
        Format(label: "Small, 512 × 512", shape: .square, width: 512),
        Format(label: "Medium, 720 × 720", shape: .square, width: 720),
        Format(label: "2K, 1440 × 1440", shape: .square, width: 1440),
        Format(label: "4K, 2160 × 2160", shape: .square, width: 2160),
    ]

    /// Each shape has its own file, so a story doesn't replace the square one.
    static func fileName(person: String, shape: ExportShape) -> String {
        "facelapse-\(person)\(shape == .square ? "" : "-\(shape.rawValue)").mov"
    }

    /// Says so when some photos couldn't be made any sharper.
    static func savedLabel(sharp: Int, of total: Int) -> String {
        sharp == total ? "Saved to Movies"
            : "Saved to Movies, \(sharp) of \(total) photos in full detail"
    }

    var body: some View {
        HStack(spacing: 8) {
            if let progress = state.progress {
                ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                    .frame(width: 80)
                Text("\(state.step) \(Int(Double(progress.done) / Double(max(1, progress.total)) * 100))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Menu("Export") {
                    buttons(Self.formats)
                    Divider()
                    Menu("Other square sizes") { buttons(Self.otherSquares) }
                }
                .fixedSize()
                .disabled(model.playlist.count < 2)
                .help("Saves a video to your Movies folder. Tall shapes trim the sides of the photo; stories also extend it above and below. The first export of a timeline loads its full-size photos, which takes longer.")
            }
            if let label = state.doneLabel, !label.isEmpty {
                Text(label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(label)
            }
        }
    }

    private func buttons(_ formats: [Format]) -> some View {
        ForEach(formats, id: \.label) { format in
            Button(format.label) { exportNow(format) }
        }
    }

    private func exportNow(_ format: Format) {
        let frames = model.playlist
        let displayName = model.selectedPersonLabel
        let options = TimelapseExporter.Options(
            contentFPS: renderer.contentFPS,
            fadeFrames: renderer.fadeFrames,
            outputSize: format.width,
            shape: format.shape,
            codec: format.width >= 1440 ? .hevc : .h264,
            showDateLabel: model.showLabels,
            birthUNIX: model.birthday?.timeIntervalSince1970)
        state.progress = (0, 1)
        state.step = ExportState.preparing
        state.doneLabel = nil
        let stateRef = state
        Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let name = Self.fileName(person: displayName, shape: format.shape)
            let url = home.appendingPathComponent("Movies/\(name)")
            let cache = CropCache()
            var sharp = frames.count
            if format.width > 512 {
                sharp = cache.prepareSharp(frames: frames, allowNetwork: true) { done, total in
                    DispatchQueue.main.async { stateRef.progress = (done, total) }
                }
            }
            DispatchQueue.main.async {
                stateRef.progress = (0, 1)
                stateRef.step = ExportState.exporting
            }
            let saved = Self.savedLabel(sharp: sharp, of: frames.count)
            do {
                try TimelapseExporter.export(
                    frames: frames,
                    cache: cache,
                    options: options,
                    to: url) { done, total in
                        DispatchQueue.main.async {
                            stateRef.progress = (done, total)
                        }
                    }
                DispatchQueue.main.async {
                    stateRef.progress = nil
                    stateRef.doneLabel = saved
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                DispatchQueue.main.async {
                    stateRef.progress = nil
                    stateRef.doneLabel = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

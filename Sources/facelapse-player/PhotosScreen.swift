import AppKit
import SwiftUI

/// Every photo of the open person: which ones play, which are left out,
/// which couldn't be used. The quality check of the generated versions is a
/// second page, so each gets the whole window.
struct PhotosScreen: View {
    @ObservedObject var model: AppModel
    @ObservedObject var job: BatchJob

    enum Page: String, CaseIterable {
        case browse = "All photos", check = "Quality check"
    }
    @State var page = Page.browse

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch page {
            case .browse: PhotoGrid(model: model, job: job, page: $page)
            case .check: QualityCheck(model: model, page: $page)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Sits at the start of each page's own row of controls.
struct PhotosPagePicker: View {
    @Binding var page: PhotosScreen.Page

    var body: some View {
        Picker("Page", selection: $page) {
            ForEach(PhotosScreen.Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

/// Which photos the grid shows.
enum PhotoFilter: String, CaseIterable {
    case all = "All", timeline = "In the timeline", leftOut = "Left out", problems = "Problems"

    func includes(_ row: MaterializeRow, timeline: Set<String>, leftOut: Set<String>) -> Bool {
        switch self {
        case .all: return true
        case .timeline: return timeline.contains(row.faceUUID)
        case .leftOut: return leftOut.contains(row.faceUUID)
        case .problems: return row.status == "failed" || row.status == "inCloud"
        }
    }
}

struct PhotoGrid: View {
    @ObservedObject var model: AppModel
    @ObservedObject var job: BatchJob
    @Binding var page: PhotosScreen.Page
    @State private var filter = PhotoFilter.all
    @State private var opened: String?

    var body: some View {
        let timeline = Set(model.playlist.map(\.faceUUID))
        let shown = PhotoFilter.allCases.map { f in
            (filter: f, rows: job.rows.filter {
                f.includes($0, timeline: timeline, leftOut: model.excludedFaces)
            })
        }
        let rows = shown.first { $0.filter == filter }?.rows ?? []
        HStack(spacing: 12) {
            PhotosPagePicker(page: $page)
            Picker("Show", selection: $filter) {
                ForEach(shown, id: \.filter) { item in
                    Text("\(item.filter.rawValue) (\(item.rows.count.formatted()))").tag(item.filter)
                }
            }
            .fixedSize()
            Spacer()
            Text("Click a photo for its options.")
                .foregroundStyle(.secondary)
        }
        if rows.isEmpty {
            Text(job.rows.isEmpty ? "Reading your library…" : "No photos here.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)],
                          alignment: .leading, spacing: 10, pinnedViews: .sectionHeaders) {
                    ForEach(Self.byYear(rows), id: \.year) { group in
                        Section {
                            ForEach(group.rows) { row in
                                tile(row, playing: timeline.contains(row.faceUUID))
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(group.year).font(.headline)
                                Text(group.rows.count.formatted()).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                            .background(Color(nsColor: .windowBackgroundColor))
                        }
                    }
                }
            }
        }
    }

    /// Rows come oldest first and "yyyy-MM-dd", so years are runs.
    static func byYear(_ rows: [MaterializeRow]) -> [(year: String, rows: [MaterializeRow])] {
        var groups: [(year: String, rows: [MaterializeRow])] = []
        for row in rows {
            let year = String(row.dateLabel.prefix(4))
            if groups.last?.year == year {
                groups[groups.count - 1].rows.append(row)
            } else {
                groups.append((year, [row]))
            }
        }
        return groups
    }

    private func tile(_ row: MaterializeRow, playing: Bool) -> some View {
        let leftOut = model.isExcluded(row.faceUUID)
        return Button {
            opened = row.faceUUID
        } label: {
            VStack(spacing: 3) {
                FaceThumbView(
                    faceUUID: row.faceUUID,
                    loadKey: "\(row.faceUUID)-\(row.status)", side: 80)
                    .opacity(leftOut ? 0.3 : 1)
                    .overlay { state(of: row, leftOut: leftOut) }
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(playing ? Color.accentColor : .clear, lineWidth: 2.5))
                    .overlay(alignment: .topTrailing) {
                        if model.isPinned(row.faceUUID) {
                            Image(systemName: "star.fill")
                                .font(.caption)
                                .foregroundStyle(.yellow)
                                .shadow(radius: 1)
                                .padding(5)
                        }
                    }
                Text(row.dateLabel.dropFirst(5))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .help(Self.note(for: row, playing: playing, leftOut: leftOut))
        .accessibilityLabel("\(row.dateLabel), \(Self.note(for: row, playing: playing, leftOut: leftOut))")
        .popover(isPresented: Binding(
            get: { opened == row.faceUUID },
            set: { if !$0 { opened = nil } })) {
                PhotoDetails(model: model, row: row, playing: playing)
            }
    }

    @ViewBuilder private func state(of row: MaterializeRow, leftOut: Bool) -> some View {
        switch row.status {
        case "failed": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case "inCloud": Image(systemName: "icloud").foregroundStyle(.secondary)
        case "working": ProgressView().controlSize(.small)
        case "waiting": Image(systemName: "clock").foregroundStyle(.tertiary)
        default:
            if leftOut { Image(systemName: "eye.slash") }
        }
    }

    static func note(for row: MaterializeRow, playing: Bool, leftOut: Bool) -> String {
        switch row.status {
        case "failed": return "Couldn't be used: \(row.error ?? "unknown reason")"
        case "inCloud": return "The original is only in iCloud"
        case "working", "waiting": return "Being prepared"
        default:
            if leftOut { return "Left out by you" }
            return playing ? "In the timeline" : "Available, not picked for the timeline"
        }
    }
}

/// One photo, larger, with everything that can be done to it.
private struct PhotoDetails: View {
    @ObservedObject var model: AppModel
    let row: MaterializeRow
    let playing: Bool
    @State private var image: NSImage?

    var body: some View {
        let leftOut = model.isExcluded(row.faceUUID)
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1))
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                }
            }
            .frame(width: 260, height: 260)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(row.dateLabel).font(.headline)
            Text(PhotoGrid.note(for: row, playing: playing, leftOut: leftOut))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Leave out of the timeline", isOn: Binding(
                get: { model.isExcluded(row.faceUUID) },
                set: { model.setExcluded(row.faceUUID, excluded: $0) }))
            Toggle("Always use for its month", isOn: Binding(
                get: { model.isPinned(row.faceUUID) },
                set: { _ in model.togglePin(row.faceUUID) }))
                .disabled(leftOut || row.status != "ok")
            Button("Open in Photos") { openInPhotos() }
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .frame(width: 288)
        .task {
            let url = model.cache.cropURL(faceUUID: row.faceUUID, tier: "raw")
            image = await Task.detached { NSImage(contentsOf: url) }.value
        }
    }

    /// Opens this exact photo: the "?photo=" query takes the library's ZUUID
    /// and lands on the single-photo view.
    private func openInPhotos() {
        guard let url = URL(string: "photos://?photo=\(row.assetUUID)") else { return }
        NSWorkspace.shared.open(url)
    }
}

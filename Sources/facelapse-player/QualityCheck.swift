import FacelapseCore
import SwiftUI

/// Each photo next to the versions generated from it, to judge whether
/// relighting and straightening did it any good ("can't tell if they
/// work well"). Click a version to enlarge it beside the original.
struct QualityCheck: View {
    @ObservedObject var model: AppModel
    @Binding var page: PhotosScreen.Page

    enum Subject: String, CaseIterable {
        case relight = "Relighting", straighten = "Straightening"
    }
    private static let recipes = Lights.all

    private struct Pair: Identifiable {
        let row: AppModel.RelitTableRow
        let left: String
        let right: String
        var id: String { "\(row.uuid)-\(right)" }
    }

    @State private var subject = Subject.relight
    @State private var onlyFinished = true
    @State private var enlarged: Pair?
    /// Rebuilt on demand, not per render: a few thousand file checks.
    @State private var rows: [AppModel.RelitTableRow] = []

    private var versions: [String] {
        subject == .relight ? Self.recipes.map { "relit-\($0)" } : ["frontal"]
    }

    private func has(_ row: AppModel.RelitTableRow, _ version: String) -> Bool {
        version == "frontal" ? row.straightened : row.has[String(version.dropFirst(6))] == true
    }

    private func original(_ row: AppModel.RelitTableRow) -> String {
        subject == .relight ? row.noRelitTier : "raw"
    }

    var body: some View {
        let versions = self.versions
        let shown = onlyFinished
            ? rows.filter { row in versions.contains { has(row, $0) } } : rows
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                PhotosPagePicker(page: $page)
                Picker("Check", selection: $subject) {
                    ForEach(Subject.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Toggle("Only finished ones", isOn: $onlyFinished)
                    .toggleStyle(.checkbox)
                Spacer()
                Text("\(shown.count.formatted()) of \(rows.count.formatted()) photos")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if shown.isEmpty {
                Text(subject == .relight ? "Nothing has been relit yet." : "Nothing has been straightened yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6, pinnedViews: .sectionHeaders) {
                        Section {
                            ForEach(shown.reversed(), id: \.uuid) { line($0) }
                        } header: {
                            columnTitles
                        }
                    }
                }
            }
        }
        .sheet(item: $enlarged) { pair in
            RelitPairSheet(
                uuid: pair.row.uuid, dateLabel: isoDayLabel(pair.row.date),
                leftLabel: PlayerText.version(pair.left), leftTier: pair.left,
                rightLabel: PlayerText.version(pair.right), rightTier: pair.right,
                strangeness: pair.row.strangeness)
        }
        .onChange(of: model.relitBakeProgress?.done ?? -1) { _ in rebuild() }
        .onChange(of: model.tierEpoch) { _ in rebuild() }
        .onAppear { rebuild() }
    }

    private func rebuild() {
        guard model.currentPersonPK != 0 else { return }
        rows = model.relitTableRows()
    }

    private static let dateWidth: CGFloat = 84
    private static let thumb: CGFloat = 72

    private var columnTitles: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Text("Date").frame(width: Self.dateWidth, alignment: .leading)
            Text("Without").frame(width: Self.thumb)
            ForEach(versions, id: \.self) { version in
                VStack(spacing: 0) {
                    Text(subject == .relight
                        ? version.dropFirst(6).capitalized : PlayerText.version(version))
                        .fixedSize()
                    Text(rows.lazy.filter { has($0, version) }.count.formatted())
                        .fontWeight(.regular)
                        .foregroundStyle(.secondary)
                }
                .frame(width: Self.thumb)
            }
            Text("The player shows")
            Spacer(minLength: 0)
        }
        .font(.callout.weight(.semibold).monospacedDigit())
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func line(_ row: AppModel.RelitTableRow) -> some View {
        HStack(spacing: 10) {
            Text(isoDayLabel(row.date))
                .monospacedDigit()
                .frame(width: Self.dateWidth, alignment: .leading)
            FaceThumbView(
                faceUUID: row.uuid, loadKey: "\(row.uuid)-\(original(row))",
                tier: original(row), side: Self.thumb)
            ForEach(versions, id: \.self) { version in
                let ready = has(row, version)
                Button {
                    enlarged = Pair(row: row, left: original(row), right: version)
                } label: {
                    FaceThumbView(
                        faceUUID: row.uuid, loadKey: "\(row.uuid)-\(version)-\(ready)",
                        tier: version, side: Self.thumb)
                }
                .buttonStyle(.plain)
                .disabled(!ready)
                .help(ready ? "Click to enlarge" : "Not made for this photo")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(PlayerText.version(row.served))
                if row.gated, let off = row.strangeness {
                    Label("Too different", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("The face is \(String(format: "%.0f", off)) px from this person's usual shape; the limit is \(String(format: "%.0f", CropCache.strangenessThreshold)). Generated versions are skipped for it.")
                }
            }
            Spacer(minLength: 0)
        }
    }
}

import AppKit
import Photos
import SwiftUI

/// Whether the photos themselves can be loaded. They come through PhotoKit,
/// which macOS guards apart from the library's files, so people can show up
/// while none of their photos do.
enum PhotosAccess: Equatable {
    case working
    case refused
    /// Allowed, yet none of the photos exist as far as Photos will say. Seen
    /// when the app was replaced while open (2026-12-24); it's also what
    /// happens when another library is the system one.
    case nothingFound

    /// `assets` are photos of one person. A few of them can be missing for
    /// other reasons, so only finding none at all counts.
    static func check(_ assets: [String]) -> PhotosAccess {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return .refused }
        let step = max(1, assets.count / 100)
        let some = stride(from: 0, to: assets.count, by: step).map { assets[$0] }
        guard !some.isEmpty,
              PHAsset.fetchAssets(withLocalIdentifiers: some, options: nil).firstObject == nil
        else { return .working }
        return status == .limited ? .refused : .nothingFound
    }

    /// Only the packaged app may ask: a bare executable has no explanation to
    /// show, and macOS would end it.
    static func askIfNeeded() async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryUsageDescription") != nil,
              PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined
        else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    static let settings = URL(string:
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!

    var title: String {
        self == .nothingFound
            ? "Photos isn't showing Facelapse any photos"
            : "Facelapse isn't allowed to see your photos"
    }

    var advice: String {
        self == .nothingFound
            ? """
                In System Settings, under Photos, turn Facelapse off and on again. Then quit \
                Facelapse and reopen it. If you have more than one Photos library, the one in \
                your Pictures folder must be the System Photo Library: open it in Photos and \
                look in Settings, under General.
                """
            : """
                In System Settings, under Photos, give Facelapse full access. If this message \
                is still here when you come back, quit Facelapse and reopen it. Your photos \
                stay on this Mac, and Facelapse never changes your library.
                """
    }
}

/// Fills the window when something has to be allowed before anything can be shown.
struct AccessMessage: View {
    let title: String
    let advice: String
    let button: String
    let settings: URL
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.rectangle.on.rectangle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title2.weight(.semibold))
            Text(advice)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460)
            HStack {
                Button(button) { NSWorkspace.shared.open(settings) }
                    .keyboardShortcut(.defaultAction)
                Button("Try again", action: retry)
            }
        }
    }
}

/// One line above a timeline that still plays from photos prepared earlier.
struct PhotosAccessBanner: View {
    let access: PhotosAccess
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("\(access.title), so the rest can't be added.")
            Spacer()
            Button("Open Photos access…") { NSWorkspace.shared.open(PhotosAccess.settings) }
            Button("Try again", action: retry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .help(access.advice)
    }
}

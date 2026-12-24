import AppKit
import FacelapseCore
import ImageIO
import SwiftUI

/// Thread-safe thumbnail store for materialize-table previews. Decodes the
/// materialized crop at thumbnail size (never the full 512² into memory)
/// and caches by faceUUID. NSCache evicts under pressure; misses re-decode.
final class ThumbCache {
    static let shared = ThumbCache()
    private let cache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var inflight = Set<String>()

    private init() {
        cache.countLimit = 2000
    }

    /// Returns the cached thumb if present; otherwise decodes off-main and
    /// calls `deliver` on the main queue (nil if the crop isn't rendered yet).
    /// Cache key includes the tier — the relit table loads raw/frontal AND
    /// relit-<target> for the SAME uuid side by side.
    func thumb(for faceUUID: String, tier: String = "raw",
               deliver: @escaping (NSImage?) -> Void) {
        let key = "\(tier)/\(faceUUID)" as NSString
        if let hit = cache.object(forKey: key) {
            deliver(hit)
            return
        }
        lock.lock()
        guard !inflight.contains(key as String) else {
            lock.unlock()
            return
        }
        inflight.insert(key as String)
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                lock.lock()
                inflight.remove(key as String)
                lock.unlock()
            }
            let url = CropCache().cropURL(faceUUID: faceUUID, tier: tier)
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160, // covers 80pt grid thumbs @2x
            ] as [CFString: Any] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
            else {
                DispatchQueue.main.async { deliver(nil) }
                return
            }
            let image = NSImage(cgImage: cg, size: NSSize(width: 56, height: 56))
            self.cache.setObject(image, forKey: key)
            DispatchQueue.main.async { deliver(image) }
        }
    }

    func invalidateAll() {
        cache.removeAllObjects()
    }
}

/// One materialize-table row preview: the materialized crop (or placeholder
/// until it renders). Re-attempts when `loadKey` changes (e.g. waiting → ok).
struct FaceThumbView: View {
    let faceUUID: String
    let loadKey: String
    var tier: String = "raw"
    var side: CGFloat = 40
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.10))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: loadKey) {
            ThumbCache.shared.thumb(for: faceUUID, tier: tier) { img in
                self.image = img
            }
        }
    }
}

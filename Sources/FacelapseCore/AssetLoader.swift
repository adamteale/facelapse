import Foundation
import FacelapseObjC
import Photos
import ImageIO

public enum AssetLoadError: Error, LocalizedError {
    case notFound(String)
    case failed(String)
    case unauthorized
    case inCloud(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let uuid): return "PHAsset not found: \(uuid)"
        case .failed(let why): return "Asset load failed: \(why)"
        case .unauthorized: return "Photos access not authorized"
        case .inCloud(let uuid): return "\(uuid): original stored in iCloud (local-only mode)"
        }
    }
}

/// Synchronous asset loading via PHImageManager. Handles iCloud on-demand
/// downloads (`isNetworkAccessAllowed`) with visible request time; the
/// materializer in M5 will layer progress/resume on top of this primitive.
public enum AssetLoader {
    /// Request Photos authorization synchronously (CLI use). The response is
    /// delivered on the main queue, which for a CLI has no runloop — pump it
    /// while a background thread performs the request.
    @discardableResult
    public static func requestLibraryAuthorization(timeout: TimeInterval = 60) -> Bool {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            DispatchQueue.global(qos: .userInitiated).async {
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
            }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline && status == .notDetermined {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.25))
                usleep(100_000)
                status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            }
        }
        return status == .authorized || status == .limited
    }

    /// Load a decoded, upright-oriented CGImage for an asset, scaled so its
    /// largest dimension is at most `maxSize`.
    public static func loadImage(
        assetUUID: String,
        maxSize: Int = 1200,
        allowNetwork: Bool = true
    ) throws -> CGImage {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
                || PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
        else { throw AssetLoadError.unauthorized }

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetUUID], options: nil)
        guard let asset = fetch.firstObject else {
            throw AssetLoadError.notFound(assetUUID)
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isSynchronous = true
        options.isNetworkAccessAllowed = allowNetwork
        options.version = .current

        var result: CGImage?
        var failure: Error?
        let group = DispatchGroup()
        group.enter()
        PHImageManager.default().requestImageDataAndOrientation(
            for: asset, options: options) { data, _, _, info in
            defer { group.leave() }
            if let error = info?[PHImageErrorKey] as? Error {
                failure = error
                return
            }
            if data == nil, (info?[PHImageResultIsInCloudKey] as? Bool) == true {
                failure = AssetLoadError.inCloud(assetUUID)
                return
            }
            guard let data else {
                failure = AssetLoadError.failed("\(assetUUID): no image data returned")
                return
            }
            result = Self.decode(data, maxSize: maxSize)
            if result == nil {
                failure = AssetLoadError.failed("\(assetUUID): ImageIO decode failed")
            }
        }
        group.wait()

        if let failure { throw failure }
        guard let image = result else {
            throw AssetLoadError.failed("\(assetUUID): no image")
        }
        return image
    }

    /// Decode image data to a capped, upright CGImage.
    /// `ThumbnailWithTransform` applies EXIF orientation, so the returned
    /// image is always upright — the coordinate space all aligner math uses.
    static func decode(_ data: Data, maxSize: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions)
        else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceShouldCacheImmediately: true,
        ] as [CFString: Any] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }
}

/// JPEG encode helper shared by the aligner and debug tooling.
public enum ImageOutput {
    public static func jpegData(from image: CGImage, quality: Double = 0.85) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, "public.jpeg" as CFString, 1, nil)
        else { throw AssetLoadError.failed("CGImageDestination creation failed") }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw AssetLoadError.failed("JPEG finalize failed")
        }
        return output as Data
    }
}

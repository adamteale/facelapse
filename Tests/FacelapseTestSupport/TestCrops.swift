import CoreGraphics
import FacelapseCore
import Foundation

/// A sandbox CropCache and synthetic crops to fill it with.
public final class SandboxCache {
    public let root: URL
    public let cache: CropCache

    public init(_ name: String) {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-\(name)-\(UUID().uuidString)")
        cache = CropCache(directory: root.appendingPathComponent("cache"))
    }

    public func remove() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    public func write(_ data: Data, faceUUID: String, tier: String) throws -> URL {
        let url = cache.cropURL(faceUUID: faceUUID, tier: tier)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    /// Saved points surrounding `centerX` for the crop at `crop`: it has no
    /// face to find any in. In 512-pixel space, whatever size the crop is.
    public func writeFacePoints(of crop: URL, centerX: Double) throws {
        let points = (0..<FacePoints.count).map { i -> CGPoint in
            let column = Double(i % 11), row = Double(i / 11)
            return CGPoint(x: centerX - 150 + column * 30 + Double(i * 37 % 7) / 2,
                           y: 106 + row * 43 + Double(i * 53 % 7) / 2)
        }
        let url = cache.pointsURL(of: crop)!
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(points).write(to: url)
    }
}

public enum TestCrops {
    public static let size = 512

    /// `background` with an optional square, centred vertically. Positions
    /// are in 512-pixel space; `pixels` is the size the crop is stored at
    /// (relit crops are 1024).
    public static func jpeg(
        _ background: (r: Double, g: Double, b: Double),
        square: (r: Double, g: Double, b: Double)? = nil,
        squareX: Double = 256, squareHalf: Double = 20, pixels: Int = size
    ) throws -> Data {
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
            bytesPerRow: pixels * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: Double(pixels) / Double(size), y: Double(pixels) / Double(size))
        func fill(_ c: (r: Double, g: Double, b: Double), _ rect: CGRect) {
            context.setFillColor(CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1))
            context.fill(rect)
        }
        fill(background, CGRect(x: 0, y: 0, width: size, height: size))
        if let square {
            fill(square, CGRect(
                x: squareX - squareHalf, y: Double(size) / 2 - squareHalf,
                width: squareHalf * 2, height: squareHalf * 2))
        }
        return try ImageOutput.jpegData(from: context.makeImage()!, quality: 0.95)
    }
}

/// CropCache's serving switches are process-wide: put them in a known state
/// for a test, and back afterwards.
public struct ServingSwitches {
    private let saved = (
        raw: CropCache.preferRawTier, even: CropCache.preferEvenTier,
        relit: CropCache.preferRelitTier, frontal: CropCache.preferFrontalTier,
        canonical: CropCache.preferCanonicalTier, target: CropCache.relitTarget,
        gate: CropCache.strangenessGateOn, scores: CropCache.strangenessScores,
        threshold: CropCache.strangenessThreshold, room: CropCache.room)

    public init() {
        CropCache.preferRawTier = true
        CropCache.preferEvenTier = true
        CropCache.preferRelitTier = true
        CropCache.preferFrontalTier = true
        CropCache.preferCanonicalTier = false
        CropCache.relitTarget = "window"
        CropCache.strangenessGateOn = true
        CropCache.strangenessScores = [:]
        CropCache.strangenessThreshold = .infinity
        CropCache.room = nil
    }

    public func restore() {
        CropCache.preferRawTier = saved.raw
        CropCache.preferEvenTier = saved.even
        CropCache.preferRelitTier = saved.relit
        CropCache.preferFrontalTier = saved.frontal
        CropCache.preferCanonicalTier = saved.canonical
        CropCache.relitTarget = saved.target
        CropCache.strangenessGateOn = saved.gate
        CropCache.strangenessScores = saved.scores
        CropCache.strangenessThreshold = saved.threshold
        CropCache.room = saved.room
    }
}

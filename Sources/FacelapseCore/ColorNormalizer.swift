import Foundation
import CoreGraphics
import CoreImage
import ImageIO

/// Per-channel (CIE Lab, D65) mean/std statistics of a crop.
/// Order: L (0–100), a, b (~−128…127). Lab shifts remove color casts
/// without the hue distortion that independent RGB-channel matching caused.
public struct ChannelStats: Codable, Equatable {
    public let mean: [Double]
    public let std: [Double]
}

/// Library-wide color reference: median per-channel stats across a playlist,
/// so a single odd crop can't drag everyone. Cached per playlist.
public struct ColorReference: Codable, Equatable {
    public let mean: [Double]
    public let std: [Double]

    public init(mean: [Double], std: [Double]) {
        self.mean = mean
        self.std = std
    }

    public static func compute(from stats: [ChannelStats]) -> ColorReference? {
        guard stats.count >= 3 else { return nil }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count % 2 == 1
                ? sorted[mid]
                : (sorted[mid - 1] + sorted[mid]) / 2
        }
        let means = (0..<3).map { ch in median(stats.map { $0.mean[ch] }) }
        let stds = (0..<3).map { ch in median(stats.map { $0.std[ch] }) }
        return ColorReference(mean: means, std: stds)
    }
}

/// Reinhard-style color transfer: match each crop's per-channel distribution
/// toward the playlist reference at a given strength, keeping photo
/// character while taming casts (flash, sunset, sepia scans, party lights).
public enum ColorNormalizer {
    /// Cheap statistics from a 128px-ish decode of the crop JPEG.
    public static func stats(forCropData data: Data) -> ChannelStats? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as [CFString: Any] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { return nil }
        return stats(forDecoded: image)
    }

    public static func stats(forDecoded image: CGImage) -> ChannelStats? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(
            data: &pixels,
            width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var sum = [Double](repeating: 0, count: 3)
        var sumSq = [Double](repeating: 0, count: 3)
        var count = 0.0
        for i in stride(from: 0, to: pixels.count, by: 16) {  // sample ~1/4 pixels
            let lab = Lab.pixelLab(r: pixels[i], g: pixels[i+1], b: pixels[i+2])
            for c in 0..<3 {
                sum[c] += lab[c]
                sumSq[c] += lab[c] * lab[c]
            }
            count += 1
        }
        var mean = [Double](repeating: 0, count: 3)
        var std = [Double](repeating: 0, count: 3)
        for c in 0..<3 {
            mean[c] = sum[c] / count
            std[c] = max(0, sumSq[c] / count - mean[c] * mean[c]).squareRoot()
        }
        return ChannelStats(mean: mean, std: std)
    }

    /// Encode the reference to/from disk (per playlist).
    public static func saveReference(_ ref: ColorReference, to url: URL) throws {
        try JSONEncoder().encode(ref).write(to: url, options: .atomic)
    }

    public static func loadReference(from url: URL) throws -> ColorReference? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return try JSONDecoder().decode(ColorReference.self, from: data)
    }

    /// Apply the correction to a decoded crop: perceptual Lab mean-shift
    /// toward the reference, scaled by strength and capped per axis so one
    /// outlier anchor can't repaint a frame. Mean-only by design — contrast
    /// matching flattened colors (removed 2026-10-08).
    public static func apply(
        to image: CGImage,
        cropStats: ChannelStats,
        reference: ColorReference,
        strength: Double
    ) throws -> CGImage {
        guard strength > 0, strength <= 1 else { return image }
        let caps = [14.0, 10.0, 10.0]  // max ΔL, Δa, Δb
        var shift = [Double](repeating: 0, count: 3)
        for c in 0..<3 {
            let d = (reference.mean[c] - cropStats.mean[c]) * strength
            shift[c] = max(-caps[c], min(caps[c], d))
        }
        if shift.allSatisfy({ abs($0) < 0.01 }) { return image }
        return Lab.remapped(image) { lab in
            [lab[0] + shift[0], lab[1] + shift[1], lab[2] + shift[2]]
        }
    }

    private static var _context: CIContext?
    private static var sharedContext: CIContext {
        if let c = _context { return c }
        let c = CIContext(options: [.cacheIntermediates: false])
        _context = c
        return c
    }
}
extension ColorNormalizer {
    /// Rolling-reference color plan: every `anchorEvery`-th frame is an
    /// anchor (own stats); between anchors, targets interpolate linearly;
    /// then the whole target sequence is smoothed (3-tap, 2 passes) so the
    /// timeline's grading flows gradually instead of stepping.
    /// Returns one target per frame index (nil where no stats exist).
    public static func computeTargets(
        stats: [ChannelStats?],
        anchorEvery: Int = 25,
        smoothingPasses: Int = 2
    ) -> [ChannelStats?] {
        let n = stats.count
        guard n > 0 else { return [] }
        var targets = [ChannelStats?](repeating: nil, count: n)

        // Anchors: frames that have stats, spaced ~anchorEvery apart.
        var anchorIndices: [Int] = []
        var lastAnchor = -anchorEvery
        for i in 0..<n where stats[i] != nil {
            if i - lastAnchor >= anchorEvery {
                anchorIndices.append(i)
                lastAnchor = i
            }
        }
        // Trailing frames beyond the last anchor still need a reference.
        if let last = anchorIndices.last, last != n - 1 { anchorIndices.append(n - 1) }
        guard !anchorIndices.isEmpty else { return targets }

        for i in 0..<n {
            // nearest anchors around i
            guard let prev = anchorIndices.last(where: { $0 <= i }),
                  let next = anchorIndices.first(where: { $0 >= i })
            else { continue }
            if prev == next {
                targets[i] = stats[prev]
                continue
            }
            let t = Double(i - prev) / Double(next - prev)
            guard let a = stats[prev], let b = stats[next] else { continue }
            var mean = [Double](repeating: 0, count: 3)
            var std = [Double](repeating: 0, count: 3)
            for c in 0..<3 {
                mean[c] = a.mean[c] * (1 - t) + b.mean[c] * t
                std[c] = a.std[c] * (1 - t) + b.std[c] * t
            }
            targets[i] = ChannelStats(mean: mean, std: std)
        }

        guard n > 2 else { return targets }   // nothing between two ends
        // Smooth the target sequence (mean/std together), keeping anchors'
        // neighborhoods flowing — 3-tap kernel, `smoothingPasses` rounds.
        var smoothed = targets
        for _ in 0..<smoothingPasses {
            for i in 1..<(n - 1) {
                guard let a = smoothed[i - 1], let b = smoothed[i],
                      let c = smoothed[i + 1] else { continue }
                var mean = [Double](repeating: 0, count: 3)
                var std = [Double](repeating: 0, count: 3)
                for ch in 0..<3 {
                    mean[ch] = a.mean[ch] * 0.25 + b.mean[ch] * 0.5 + c.mean[ch] * 0.25
                    std[ch] = a.std[ch] * 0.25 + b.std[ch] * 0.5 + c.std[ch] * 0.25
                }
                smoothed[i] = ChannelStats(mean: mean, std: std)
            }
        }
        return smoothed
    }

    /// Apply a per-frame target (Lab mean shift toward the anchor).
    public static func apply(
        to image: CGImage,
        target: ChannelStats,
        strength: Double
    ) throws -> CGImage {
        guard let cropStats = statsFor(image: image) else {
            throw AssetLoadError.failed("could not decode image for color stats")
        }
        return try apply(to: image, cropStats: cropStats,
                     reference: ColorReference(mean: target.mean, std: target.std),
                     strength: strength)
    }

    static func statsFor(image: CGImage) -> ChannelStats? {
        stats(forDecoded: image)
    }
}

/// sRGB (8-bit) ⇄ CIE Lab (D65) conversion with LUT-accelerated gamma, plus
/// a per-pixel Lab remap used by the color grading.
enum Lab {
    /// 8-bit sRGB → linear-light, 256-entry LUT.
    static let srgbToLinear: [Double] = (0...255).map { v in
        let c = Double(v) / 255.0
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// sRGB pixel triple → Lab triple.
    static func pixelLab(r: UInt8, g: UInt8, b: UInt8) -> [Double] {
        let R = srgbToLinear[Int(r)], G = srgbToLinear[Int(g)], B = srgbToLinear[Int(b)]
        let x = 0.4124564 * R + 0.3575761 * G + 0.1804375 * B
        let y = 0.2126729 * R + 0.7151522 * G + 0.0721750 * B
        let z = 0.0193339 * R + 0.1191920 * G + 0.9503041 * B
        let fx = pivot(x / 0.95047), fy = pivot(y), fz = pivot(z / 1.08883)
        return [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
    }

    /// Lab triple → sRGB 8-bit triple (clamped to gamut).
    static func pixelRGB(l: Double, a: Double, b: Double) -> (UInt8, UInt8, UInt8) {
        let fy = (l + 16.0) / 116.0
        let fx = fy + a / 500.0
        let fz = fy - b / 200.0
        let xr = invPivot(fx) * 0.95047
        let yr = invPivot(fy)
        let zr = invPivot(fz) * 1.08883
        // XYZ → linear sRGB
        var rl =  3.2404542 * xr - 1.5371385 * yr - 0.4985314 * zr
        var gl = -0.9692660 * xr + 1.8760108 * yr + 0.0415560 * zr
        var bl =  0.0556434 * xr - 0.2040259 * yr + 1.0572252 * zr
        func gamma(_ c: Double) -> UInt8 {
            let s = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(max(0, c), 1 / 2.4) - 0.055
            return UInt8(max(0, min(255, (s * 255.0).rounded())))
        }
        let _ = { rl = max(0, min(1, rl)); gl = max(0, min(1, gl)); bl = max(0, min(1, bl)) }()
        return (gamma(rl), gamma(gl), gamma(bl))
    }

    private static func pivot(_ t: Double) -> Double {
        t > 0.008856 ? pow(t, 1.0 / 3.0) : 7.787 * t + 16.0 / 116.0
    }
    private static func invPivot(_ t: Double) -> Double {
        let t3 = t * t * t
        return t3 > 0.008856 ? t3 : (t - 16.0 / 116.0) / 7.787
    }

    /// Decode an sRGB CGImage, remap every pixel through `f` (Lab → Lab),
    /// encode back. Alpha preserved as opaque premultiplied RGBA8.
    static func remapped(_ image: CGImage, _ f: ([Double]) -> [Double]) -> CGImage {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let lab = pixelLab(r: pixels[i], g: pixels[i+1], b: pixels[i+2])
            let out = f(lab)
            let (r, g, b) = pixelRGB(l: out[0], a: out[1], b: out[2])
            pixels[i] = r; pixels[i+1] = g; pixels[i+2] = b
        }
        let out = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return out.makeImage()!
    }
}

import XCTest
import CoreGraphics
@testable import FacelapseCore

final class ColorNormalizerTests: XCTestCase {
    private func solidImage(_ r: UInt8, _ g: UInt8, _ b: UInt8, size: Int = 32) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r; pixels[i+1] = g; pixels[i+2] = b; pixels[i+3] = 255
        }
        let ctx = CGContext(data: &pixels, width: size, height: size,
                            bitsPerComponent: 8, bytesPerRow: size * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    private func meanRGB(_ image: CGImage) -> (Double, Double, Double) {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h,
                            bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var r = 0.0, g = 0.0, b = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            r += Double(px[i]); g += Double(px[i+1]); b += Double(px[i+2])
        }
        let n = Double(w * h)
        return (r / n, g / n, b / n)
    }

    func testLabRoundTripOnPrimaries() {
        // Known sRGB colors must survive Lab→sRGB within ±1 8-bit step.
        for (r, g, b) in [(UInt8(255), UInt8(255), UInt8(255)),
                          (UInt8(0), UInt8(0), UInt8(0)),
                          (UInt8(255), UInt8(0), UInt8(0)),
                          (UInt8(0), UInt8(255), UInt8(0)),
                          (UInt8(0), UInt8(0), UInt8(255)),
                          (UInt8(128), UInt8(64), UInt8(200))] {
            let lab = Lab.pixelLab(r: r, g: g, b: b)
            let back = Lab.pixelRGB(l: lab[0], a: lab[1], b: lab[2])
            XCTAssertLessThanOrEqual(abs(Int(back.0) - Int(r)), 1, "R roundtrip \(r)")
            XCTAssertLessThanOrEqual(abs(Int(back.1) - Int(g)), 1, "G roundtrip \(g)")
            XCTAssertLessThanOrEqual(abs(Int(back.2) - Int(b)), 1, "B roundtrip \(b)")
        }
    }

    func testWhiteStatsAreLabNeutral() {
        let stats = ColorNormalizer.stats(forDecoded: solidImage(255, 255, 255))!
        XCTAssertEqual(stats.mean[0], 100.0, accuracy: 0.5, "L of white")
        XCTAssertEqual(stats.mean[1], 0.0, accuracy: 0.5, "a of white")
        XCTAssertEqual(stats.mean[2], 0.0, accuracy: 0.5, "b of white")
    }

    func testApplyNoOpWhenStatsMatch() {
        let image = solidImage(180, 140, 90)
        let stats = ColorNormalizer.stats(forDecoded: image)!
        let reference = ColorReference(mean: stats.mean, std: stats.std)
        let out = try! ColorNormalizer.apply(
            to: image, cropStats: stats, reference: reference, strength: 0.6)
        let (r, g, b) = meanRGB(out)
        let (r0, g0, b0) = meanRGB(image)
        XCTAssertLessThan(abs(r - r0), 2)
        XCTAssertLessThan(abs(g - g0), 2)
        XCTAssertLessThan(abs(b - b0), 2)
    }

    func testApplyNeutralizesWarmCast() {
        // Strongly warm crop (orange); neutral-gray reference.
        let warm = solidImage(220, 160, 80)
        let warmStats = ColorNormalizer.stats(forDecoded: warm)!
        // Reference: same L, but chroma-neutral a/b.
        let reference = ColorReference(
            mean: [warmStats.mean[0], 0.0, 0.0], std: warmStats.std)
        let out = try! ColorNormalizer.apply(
            to: warm, cropStats: warmStats, reference: reference, strength: 1.0)
        let outStats = ColorNormalizer.stats(forDecoded: out)!
        // Chroma must shrink toward neutral (per-axis cap limits one-pass
        // correction to ±10, so direction is the assertion, not full cancel).
        XCTAssertLessThan(outStats.mean[1], warmStats.mean[1],
                          "a-channel cast should shrink")
        XCTAssertLessThan(outStats.mean[2], warmStats.mean[2],
                          "b-channel cast should shrink")
        XCTAssertGreaterThanOrEqual(warmStats.mean[0] - outStats.mean[0], -2,
                                    "L must not blow up upward")
    }

    func testLabShiftRespectsCaps() {
        // Reference far out of reach: the shift must clamp, not saturate.
        let gray = solidImage(128, 128, 128)
        let stats = ColorNormalizer.stats(forDecoded: gray)!
        let reference = ColorReference(mean: [stats.mean[0], 60.0, 60.0], std: stats.std)
        let out = try! ColorNormalizer.apply(
            to: gray, cropStats: stats, reference: reference, strength: 1.0)
        let outStats = ColorNormalizer.stats(forDecoded: out)!
        XCTAssertEqual(outStats.mean[1], 10.0, accuracy: 2.5, "a capped at +10")
        XCTAssertEqual(outStats.mean[2], 10.0, accuracy: 2.5, "b capped at +10")
    }

    /// One photo used to crash the smoothing, and with it the app.
    func testShortTimelinesKeepTheirOwnColors() {
        let photo = ChannelStats(mean: [50, 1, 2], std: [10, 3, 4])
        for count in 0...2 {
            let targets = ColorNormalizer.computeTargets(
                stats: Array(repeating: photo, count: count))
            XCTAssertEqual(targets.map { $0?.mean }, Array(repeating: photo.mean, count: count))
        }
    }
}

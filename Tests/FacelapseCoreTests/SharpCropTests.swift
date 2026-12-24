import CoreGraphics
import FacelapseTestSupport
import ImageIO
import XCTest
@testable import FacelapseCore

/// Exports take their detail from the original photo.
final class SharpCropTests: XCTestCase {
    /// Blotches of colour plus fine stripes that only survive above 512, drawn
    /// in crop space (0–1) and seen through `shift`.
    private func scene(
        _ size: Int, shift: SharpCrop.Grey.Shift = .init(), stripes: Bool = true, gain: Double = 1
    ) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: size * size * 4)
        for j in 0..<size {
            for i in 0..<size {
                let p = shift.apply(x: (Double(i) + 0.5) / Double(size), y: (Double(j) + 0.5) / Double(size))
                let blotch = sin(p.x * 17 + 1) * cos(p.y * 13) + sin((p.x + p.y) * 29) * 0.5
                let fine = stripes ? sin(p.x * 2 * .pi * 330) * 0.25 : 0
                for c in 0..<3 {
                    let v = 0.35 + 0.12 * blotch + 0.1 * fine + 0.05 * Double(c)
                    bytes[(j * size + i) * 4 + c] = UInt8(min(max(pow(pow(v, 2.2) * gain, 1 / 2.2), 0), 1) * 255)
                }
            }
        }
        return bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: size, height: size, bitsPerComponent: 8,
                      bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        }
    }

    /// Strength of the fine stripes, and the mean level, along the middle rows.
    private func stripes(_ image: CGImage) throws -> (strength: Double, mean: Double) {
        let n = image.width
        let bytes = try XCTUnwrap(SharpCrop.pixels(image, size: n))
        var re = 0.0, im = 0.0, sum = 0.0
        for j in (n / 2 - 20)..<(n / 2 + 20) {
            for i in 0..<n {
                let v = Double(bytes[(j * n + i) * 4]), a = (Double(i) + 0.5) / Double(n) * 2 * .pi * 330
                re += v * sin(a); im += v * cos(a); sum += v
            }
        }
        let count = Double(40 * n)
        return (2 * (re * re + im * im).squareRoot() / count, sum / count)
    }

    func testFindsTheShiftBetweenTwoCrops() throws {
        let moved = SharpCrop.Grey.Shift(scale: 1.03, turn: 0.02, x: 0.015, y: -0.012)
        let plain = try XCTUnwrap(SharpCrop.Grey(scene(512)))
        let target = try XCTUnwrap(SharpCrop.Grey(scene(512, shift: moved, gain: 0.7)))
        let found = plain.offset(to: target)
        XCTAssertEqual(found.scale, moved.scale, accuracy: 0.001)
        XCTAssertEqual(found.turn, moved.turn, accuracy: 0.001)
        // A tenth of a percent of the crop: half a pixel at 512.
        XCTAssertEqual(found.x, moved.x, accuracy: 0.001)
        XCTAssertEqual(found.y, moved.y, accuracy: 0.001)
        XCTAssertLessThan(plain.likeness(to: target), 0.97, "unshifted, they don't match")
    }

    func testKeepsTheDetailInTheShownLight() throws {
        let raw = scene(512, stripes: false)
        let darker = scene(512, stripes: false, gain: 0.5)
        let sharp = scene(1440)
        let out = try XCTUnwrap(SharpCrop.dressed(sharp, as: darker, over: raw, size: 1080))
        XCTAssertEqual(out.width, 1080)
        let want = try stripes(scene(1080, gain: 0.5)), got = try stripes(out)
        XCTAssertEqual(got.mean, want.mean, accuracy: 2)
        XCTAssertGreaterThan(got.strength, want.strength * 0.7)
        XCTAssertLessThan(try stripes(SharpCrop.resized(darker, to: 1080)!).strength, 0.3)
    }

    func testExportsUseItOnlyWhenItLinesUp() throws {
        let switches = ServingSwitches()
        let sandbox = SandboxCache("sharp")
        defer { switches.restore(); sandbox.remove() }
        CropCache.relitTarget = "shade"
        let frame = Frame.stub(faceUUID: "A1")
        func write(_ image: CGImage, _ tier: String) throws {
            try sandbox.write(ImageOutput.jpegData(from: image, quality: 0.95), faceUUID: "A1", tier: tier)
        }
        try write(scene(512, stripes: false), "raw")
        func detail() throws -> Double {
            try stripes(XCTUnwrap(sandbox.cache.exportImage(for: frame, width: 1080))).strength
        }
        XCTAssertLessThan(try detail(), 0.5)
        try write(scene(1440), "sharp")
        XCTAssertGreaterThan(try detail(), 1.5)
        try write(scene(1024, stripes: false, gain: 0.5), "relit-shade")
        XCTAssertGreaterThan(try detail(), 1, "relit photos too")
        try write(scene(512, stripes: false), "frontal")
        XCTAssertLessThan(try detail(), 0.5, "a straightened face is another picture")
    }

    func testAnOriginalThatCannotBeLoadedIsNotAnError() {
        let sandbox = SandboxCache("sharp")
        defer { sandbox.remove() }
        sandbox.cache.imageLoader = { asset, _, _ in throw AssetLoadError.inCloud(asset) }
        let frames = (0..<3).map { Frame.stub(faceUUID: "A\($0)") }
        var last = 0
        let lock = NSLock()
        XCTAssertEqual(sandbox.cache.prepareSharp(frames: frames, allowNetwork: false) { done, _ in
            lock.withLock { last = max(last, done) }
        }, 0)
        XCTAssertEqual(last, 3)
        XCTAssertEqual(sandbox.cache.prepareSharp(frames: [], allowNetwork: false), 0)
    }
}

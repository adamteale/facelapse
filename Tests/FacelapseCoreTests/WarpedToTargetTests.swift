import XCTest
import CoreGraphics
@testable import FacelapseCore

/// warpedToTarget must ACTUALLY move pixels: a synthetic image with a dark
/// dot on a grid landmark, re-warped onto a shifted landmark set, must move
/// the dot by the shift. Guards the canonical bake against silent no-ops
/// (the render(t:) blend-coupling bug shipped one).
final class WarpedToTargetTests: XCTestCase {
    /// 5×5 jittered landmark grid + a dark dot at grid point (1,2).
    private func gridAndDotImage(size: Int = 100)
        -> (pts: [CGPoint], mesh: CanonicalFaceMesh, dotIndex: Int, img: CGImage)
    {
        var pts: [CGPoint] = []
        var seed = 7
        func jitter() -> CGFloat {
            seed = (seed * 1103515245 + 12345) % 2147483648
            return CGFloat(seed % 7) - 3.0
        }
        for gy in 0..<5 {
            for gx in 0..<5 {
                pts.append(CGPoint(x: CGFloat(10 + gx * 20) + jitter(),
                                   y: CGFloat(10 + gy * 20) + jitter()))
            }
        }
        let mesh = CanonicalFaceMesh.build(reference: pts)
        let dotIndex = 11
        let dotPos = pts[dotIndex]
        var pixels = [UInt8](repeating: 255, count: size * size * 4)
        for dy in -4...4 {
            for dx in -4...4 {
                let o = ((Int(dotPos.y) + dy) * size + (Int(dotPos.x) + dx)) * 4
                guard o + 3 < pixels.count else { continue }
                pixels[o] = 0; pixels[o + 1] = 0; pixels[o + 2] = 0; pixels[o + 3] = 255
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8,
            bytesPerRow: size * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return (pts, mesh, dotIndex, ctx.makeImage()!)
    }

    /// Dark-pixel centroid of an image (top-left pixel space, y-down).
    private func darkCentroid(_ img: CGImage) -> CGPoint? {
        let rep = NSBitmapImageRep(cgImage: img)
        var sx: Double = 0, sy: Double = 0, n: Double = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5,
                   c.brightnessComponent < 0.35 {
                    sx += Double(x); sy += Double(y); n += 1
                }
            }
        }
        guard n > 0 else { return nil }
        return CGPoint(x: sx / n, y: sy / n)
    }

    /// X-SHIFT +30: the dot must land +30 in x. (Conjugation-safe under the
    /// old bug — this direction passed even when y was mirrored.)
    func testDotMovesByXShift() throws {
        let (pts, mesh, dotIndex, img) = gridAndDotImage()
        let target = pts.map { CGPoint(x: $0.x + 30, y: $0.y) }
        let warped = try XCTUnwrap(FaceMorphRender.warpedToTarget(
            before: img, beforePoints: pts, targetPoints: target, mesh: mesh))
        let c = try XCTUnwrap(darkCentroid(warped))
        XCTAssertEqual(c.x - pts[dotIndex].x, 30, accuracy: 3,
                       "x-shift must survive the warp")
        XCTAssertEqual(c.y - pts[dotIndex].y, 0, accuracy: 3,
                       "x-shift must not move y")
    }

    /// Y-SHIFT +25: pins the previously-UNVERIFIED direction. Pre-conjugation
    /// this came out as −25 (mirrored about the horizontal).
    func testDotMovesByYShift() throws {
        let (pts, mesh, dotIndex, img) = gridAndDotImage()
        let target = pts.map { CGPoint(x: $0.x, y: $0.y + 25) }
        let warped = try XCTUnwrap(FaceMorphRender.warpedToTarget(
            before: img, beforePoints: pts, targetPoints: target, mesh: mesh))
        let c = try XCTUnwrap(darkCentroid(warped))
        XCTAssertEqual(c.x - pts[dotIndex].x, 0, accuracy: 3,
                       "y-shift must not move x")
        XCTAssertEqual(c.y - pts[dotIndex].y, 25, accuracy: 3,
                       "y-shift must be POSITIVE-down in image space, not mirrored")
    }

    /// ROTATION 20° about the image center: the whole grid rotates rigidly,
    /// so the dot must land exactly on its rotated position. Pre-conjugation
    /// the rotation acted mirrored (brow displaced like chin and vice versa)
    /// — the 2026-10-10 canonical-bake residual mechanism.
    func testDotLandsOnRigidRotation() throws {
        let (pts, mesh, dotIndex, img) = gridAndDotImage()
        let center = CGPoint(x: 50, y: 50)
        let theta = Double(20) * .pi / 180
        let cosT = CGFloat(cos(theta)), sinT = CGFloat(sin(theta))
        let target = pts.map { p in
            let dx = p.x - center.x, dy = p.y - center.y
            return CGPoint(x: center.x + dx * cosT - dy * sinT,
                           y: center.y + dx * sinT + dy * cosT)
        }
        let warped = try XCTUnwrap(FaceMorphRender.warpedToTarget(
            before: img, beforePoints: pts, targetPoints: target, mesh: mesh))
        let c = try XCTUnwrap(darkCentroid(warped))
        let expected = target[dotIndex]
        let dist = hypot(c.x - expected.x, c.y - expected.y)
        XCTAssertLessThan(dist, 3.0,
                          "rigid rotation must land the dot on its rotated position (got \(dist)px off)")
    }

    /// Identity-target control: warping onto its own landmarks must be
    /// lossless (81 dark pixels, same spot). If this smears, warp() is
    /// broken regardless of the template.
    func testIdentityWarpIsLossless() throws {
        let (pts, mesh, _, img) = gridAndDotImage()
        let idw = try XCTUnwrap(FaceMorphRender.warpedToTarget(
            before: img, beforePoints: pts, targetPoints: pts, mesh: mesh))
        let c = try XCTUnwrap(darkCentroid(idw))
        XCTAssertEqual(c.x, pts[11].x, accuracy: 1.5)
        XCTAssertEqual(c.y, pts[11].y, accuracy: 1.5)
    }

    private func darkCentroidOfRep(_ rep: NSBitmapImageRep) -> CGPoint {
        var sx: Double = 0, sy: Double = 0, n: Double = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let v = rep.colorAt(x: x, y: y)?.brightnessComponent, v < 0.35 {
                    sx += Double(x); sy += Double(y); n += 1
                }
            }
        }
        return CGPoint(x: sx / max(1, n), y: sy / max(1, n))
    }
}

extension WarpedToTargetTests {
    func testBuildPreservesReferenceOrderAndTriangles() {
        var pts: [CGPoint] = []
        var seed = 7
        func jitter() -> CGFloat {
            seed = (seed * 1103515245 + 12345) % 2147483648
            return CGFloat(seed % 7) - 3.0
        }
        for gy in 0..<5 {
            for gx in 0..<5 {
                pts.append(CGPoint(x: CGFloat(10 + gx * 20) + jitter(),
                                   y: CGFloat(10 + gy * 20) + jitter()))
            }
        }
        let mesh = CanonicalFaceMesh.build(reference: pts)
        XCTAssertEqual(mesh.points.count, pts.count)
        XCTAssertEqual(mesh.points, pts, "build must preserve the reference point order")
        XCTAssertFalse(mesh.triangles.isEmpty)
        print("PROBE triangles: \(mesh.triangles.count) for \(pts.count) pts")
    }

    func testRenderHalfBlendMovesDotToMidpoint() throws {
        let size = 100
        var pts: [CGPoint] = []
        var seed = 7
        func jitter() -> CGFloat {
            seed = (seed * 1103515245 + 12345) % 2147483648
            return CGFloat(seed % 7) - 3.0
        }
        for gy in 0..<5 {
            for gx in 0..<5 {
                pts.append(CGPoint(x: CGFloat(10 + gx * 20) + jitter(),
                                   y: CGFloat(10 + gy * 20) + jitter()))
            }
        }
        let mesh = CanonicalFaceMesh.build(reference: pts)
        let dotIndex = 11
        let dotPos = pts[dotIndex]
        let target = pts.map { CGPoint(x: $0.x + 30, y: $0.y) }

        // before: dot at its own landmark; after: dot at the TARGET
        // landmark (required — pass B assumes the after image's features
        // sit at afterPoints; a mismatched after tears the blend).
        func imageWithDot(at p: CGPoint) -> CGImage {
            var pixels = [UInt8](repeating: 255, count: size * size * 4)
            for dy in -4...4 {
                for dx in -4...4 {
                    let o = ((Int(p.y) + dy) * size + (Int(p.x) + dx)) * 4
                    pixels[o] = 0; pixels[o+1] = 0; pixels[o+2] = 0; pixels[o+3] = 255
                }
            }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let c = CGContext(data: &pixels, width: size, height: size,
                              bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return c.makeImage()!
        }
        let before = imageWithDot(at: dotPos)
        let after = imageWithDot(at: target[dotIndex])

        // t=0.5: dest = midpoint (+15). Both passes legitimately place the
        // dot at +15 — the blend must too.
        let half = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: target,
            mesh: mesh, t: 0.5))
        let rep = NSBitmapImageRep(cgImage: half)
        var sx: Double = 0, n: Double = 0
        for y in 0..<size { for x in 0..<size {
            if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5,
               c.brightnessComponent < 0.35 {
                sx += Double(x); n += 1
            }
        } }
        let cx = sx / max(1, n)
        XCTAssertEqual(cx - Double(dotPos.x), 15, accuracy: 4,
                       "t=0.5 both passes warp to the midpoint — dot must land at +15")
    }
}

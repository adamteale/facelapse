import XCTest
import CoreGraphics
@testable import FacelapseCore

final class FaceMorphRenderTests: XCTestCase {
    private let size = 512

    // MARK: - Synthetic inputs

    /// Deterministic 7×11 grid (first 76 points), slightly jittered so no
    /// four points are cocircular and every Delaunay triangle is healthy.
    private func gridPoints() -> [CGPoint] {
        var pts: [CGPoint] = []
        pts.reserveCapacity(76)
        outer: for r in 0..<7 {
            for c in 0..<11 {
                if pts.count == 76 { break outer }
                let i = pts.count
                let jx = CGFloat((i * 37) % 7) - 3
                let jy = CGFloat((i * 53) % 7) - 3
                pts.append(CGPoint(
                    x: (CGFloat(c) + 0.5) * CGFloat(size) / 11 + jx,
                    y: (CGFloat(r) + 0.5) * CGFloat(size) / 7 + jy))
            }
        }
        return pts
    }

    private var mesh: CanonicalFaceMesh { CanonicalFaceMesh.build(reference: gridPoints()) }

    // MARK: - Image helpers (pure CGContext, no Vision)

    private func makeCtx() throws -> CGContext {
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil, width: size, height: size,
                bitsPerComponent: 8, bytesPerRow: size * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .medium
        return ctx
    }

    private func solidImage(_ color: CGColor) throws -> CGImage {
        let ctx = try makeCtx()
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// Left half `left`, right half `right`.
    private func halvesImage(left: CGColor, right: CGColor) throws -> CGImage {
        let ctx = try makeCtx()
        ctx.setFillColor(left)
        ctx.fill(CGRect(x: 0, y: 0, width: size / 2, height: size))
        ctx.setFillColor(right)
        ctx.fill(CGRect(x: CGFloat(size) / 2, y: 0, width: CGFloat(size) / 2, height: CGFloat(size)))
        return try XCTUnwrap(ctx.makeImage())
    }

    /// `background` with an axis-aligned square of `squareColor` centered on
    /// `center` (half-extent `half`).
    private func squareImage(background: CGColor, square: CGColor, center: CGPoint, half: CGFloat) throws -> CGImage {
        let ctx = try makeCtx()
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.setFillColor(square)
        ctx.fill(CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2))
        return try XCTUnwrap(ctx.makeImage())
    }

    // MARK: - Pixel analysis helpers

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let ctx = try makeCtx()
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let data = try XCTUnwrap(ctx.data)
        let buf = data.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: buf, count: size * size * 4))
    }

    /// Mean RGB over pixels selected by the mask (mask alpha > 127); with no
    /// mask, over pixels with alpha > 127 of the image itself (the warp only
    /// covers the mesh's convex hull, not the whole canvas).
    private func meanRGB(_ px: [UInt8], mask: [UInt8]? = nil) -> (r: Double, g: Double, b: Double, n: Int) {
        var sr = 0.0, sg = 0.0, sb = 0.0, n = 0
        for i in 0..<(size * size) {
            let selector = mask ?? px
            if selector[i * 4 + 3] <= 127 { continue }
            sr += Double(px[i * 4]); sg += Double(px[i * 4 + 1]); sb += Double(px[i * 4 + 2])
            n += 1
        }
        guard n > 0 else { return (0, 0, 0, 0) }
        return (sr / Double(n), sg / Double(n), sb / Double(n), n)
    }

    /// Centroid of near-black fully-opaque pixels.
    private func darkCentroid(_ px: [UInt8]) -> (x: Double, y: Double, n: Int) {
        var sx = 0.0, sy = 0.0, n = 0
        for i in 0..<(size * size) {
            let o = i * 4
            guard px[o + 3] > 200, px[o] < 64, px[o + 1] < 64, px[o + 2] < 64 else { continue }
            sx += Double(i % size); sy += Double(i / size); n += 1
        }
        guard n > 0 else { return (0, 0, 0) }
        return (sx / Double(n), sy / Double(n), n)
    }

    // Colors must be tagged sRGB explicitly: CGColor(red:green:blue:) uses
    // generic RGB, which CoreGraphics color-matches into the sRGB render
    // context (generic blue picks up a large green component in sRGB).
    private func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, 1])!
    }
    private var red: CGColor { rgb(1, 0, 0) }
    private var blue: CGColor { rgb(0, 0, 1) }
    private var green: CGColor { rgb(0, 1, 0) }
    private var white: CGColor { rgb(1, 1, 1) }
    private var black: CGColor { rgb(0, 0, 0) }

    // MARK: - Tests

    func testT0ReturnsBefore() throws {
        let pts = gridPoints()
        let before = try halvesImage(left: red, right: blue)
        let after = try solidImage(green)  // deliberately different
        let out = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: pts,
            mesh: mesh, t: 0))

        let outPx = try pixels(out)
        let m = meanRGB(outPx)
        XCTAssertGreaterThan(m.n, size * size / 2, "mesh should cover most of the canvas")
        let ref = meanRGB(try pixels(before), mask: outPx)
        XCTAssertLessThan(abs(m.r - ref.r), 2)
        XCTAssertLessThan(abs(m.g - ref.g), 2)
        XCTAssertLessThan(abs(m.b - ref.b), 2)
    }

    func testT1ReturnsAfter() throws {
        let pts = gridPoints()
        let before = try solidImage(green)  // deliberately different
        let after = try halvesImage(left: red, right: blue)
        let out = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: pts,
            mesh: mesh, t: 1))

        let outPx = try pixels(out)
        let m = meanRGB(outPx)
        XCTAssertGreaterThan(m.n, size * size / 2)
        let ref = meanRGB(try pixels(after), mask: outPx)
        XCTAssertLessThan(abs(m.r - ref.r), 2)
        XCTAssertLessThan(abs(m.g - ref.g), 2)
        XCTAssertLessThan(abs(m.b - ref.b), 2)
    }

    func testMidpointBlend() throws {
        let pts = gridPoints()
        let before = try solidImage(red)
        let after = try solidImage(blue)
        let out = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: pts,
            mesh: mesh, t: 0.5))

        let m = meanRGB(try pixels(out))
        XCTAssertGreaterThan(m.n, size * size / 2)
        // (1-t)·red + t·blue → R≈B≈127.5, G≈0.
        XCTAssertEqual(m.r, 127.5, accuracy: 2)
        XCTAssertEqual(m.g, 0, accuracy: 2)
        XCTAssertEqual(m.b, 127.5, accuracy: 2)
    }

    func testGeometryWarpMovesFeatures() throws {
        let pts = gridPoints()
        let k = 3 * 11 + 5  // interior grid point, row 3 col 5
        let center = pts[k]
        let shift = CGFloat(40)

        // BEFORE: white with a small black square centered on mesh point k.
        let before = try squareImage(background: white, square: black, center: center, half: 12)
        // AFTER: the feature physically moved with the landmarks — square now
        // centered on the shifted point k + 40px (warp pass B maps it back to
        // the halfway geometry D, matching pass A).
        let after = try squareImage(
            background: white, square: black,
            center: CGPoint(x: center.x + shift, y: center.y), half: 12)

        // AFTER geometry: shift the landmark neighborhood around k by +40px.
        var afterPts = pts
        for i in 0..<afterPts.count {
            let dx = afterPts[i].x - center.x, dy = afterPts[i].y - center.y
            if dx * dx + dy * dy < 100 * 100 { afterPts[i].x += shift }
        }

        let out = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: afterPts,
            mesh: mesh, t: 0.5))

        let beforeCentroid = darkCentroid(try pixels(before))
        let outCentroid = darkCentroid(try pixels(out))
        XCTAssertGreaterThan(beforeCentroid.n, 100, "square must be present in source")
        XCTAssertGreaterThan(outCentroid.n, 100, "square must survive the warp")
        // At t=0.5 the square should sit ≈ +20px in x vs the before centroid.
        let moved = outCentroid.x - beforeCentroid.x
        XCTAssertTrue(
            moved > 15 && moved < 25,
            "expected centroid move of 15–25px, got \(moved) " +
            "(before \(beforeCentroid), out \(outCentroid))")
        XCTAssertEqual(outCentroid.y - beforeCentroid.y, 0, accuracy: 5)
    }

    /// Neighbouring triangles used to leave see-through hairlines along every
    /// shared edge, which showed up in exports as a faint mesh on the face.
    func testMeshHasNoSeeThroughSeams() throws {
        let pts = gridPoints()
        let moved = pts.map { CGPoint(x: $0.x + 6, y: $0.y + 3) }
        let out = try XCTUnwrap(FaceMorphRender.render(
            before: solidImage(red), after: solidImage(red),
            beforePoints: pts, afterPoints: moved, mesh: mesh, t: 0.5))
        let px = try pixels(out)
        // Well inside the hull of the first six full rows of the grid.
        for y in 60..<400 {
            for x in 60..<450 where px[(y * size + x) * 4 + 3] < 255 {
                return XCTFail("see-through at (\(x), \(y)): \(px[(y * size + x) * 4 + 3])")
            }
        }
    }

    func testMismatchedPointsReturnsNil() throws {
        let pts = gridPoints()
        let before = try solidImage(red)
        let after = try solidImage(blue)
        XCTAssertNil(FaceMorphRender.render(
            before: before, after: after,
            beforePoints: Array(pts.dropLast()),  // 75
            afterPoints: pts, mesh: mesh, t: 0.5))
        XCTAssertNil(FaceMorphRender.render(
            before: before, after: after,
            beforePoints: pts,
            afterPoints: pts + [CGPoint(x: 1, y: 1)],  // 77
            mesh: mesh, t: 0.5))
    }

    func testRenderPerformance() throws {
        let pts = gridPoints()
        let before = try halvesImage(left: red, right: blue)
        let after = try solidImage(blue)
        var shifted = pts
        for i in 0..<shifted.count { shifted[i].x += 3 }

        // Warm up once (context/symbol caching), then measure 3 renders.
        _ = FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: shifted,
            mesh: mesh, t: 0.5)
        var samples: [Double] = []
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = FaceMorphRender.render(
                before: before, after: after, beforePoints: pts, afterPoints: shifted,
                mesh: mesh, t: 0.5)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            samples.append(ms)
        }
        let best = samples.min() ?? .infinity
        print("FaceMorphRender.render 512² samples(ms): \(samples.map { String(format: "%.1f", $0) }) — best \(String(format: "%.1f", best))ms")
        #if DEBUG
        // -Onone unoptimized blend loop dominates; only sanity-check in Debug.
        XCTAssertLessThan(best, 1_000, "render regressed catastrophically")
        #else
        // Ship target: <100ms per 512² render on Apple Silicon.
        XCTAssertLessThan(best, 100, "performance target: <100ms per 512² render")
        #endif
    }

    // MARK: - Canonical lock (CPU exporter path)

    /// Canonical mode at t = 0/1 sits each pass at its OWN pose — the same
    /// geometry the linear morph uses at its endpoints — so the canonical
    /// endpoint output must be byte-identical to the linear endpoint output
    /// (the other pass has weight 0 there), and matches the source content
    /// (loose threshold: per-triangle clip anti-aliasing darkens edge-seam
    /// pixels by ~1–3/255 on average, independent of canonical mode).
    func testCanonicalEndpointsMatchSources() throws {
        let pts = gridPoints()
        var shifted = pts
        for i in 0..<shifted.count { shifted[i].x += 20 }   // stays in-crop
        let before = try halvesImage(left: red, right: blue)
        let after = try solidImage(green)

        for t in [0.0, 1.0] {
            let canonicalOut = try XCTUnwrap(FaceMorphRender.render(
                before: before, after: after, beforePoints: pts, afterPoints: shifted,
                mesh: mesh, t: t, canonical: true))
            let linearOut = try XCTUnwrap(FaceMorphRender.render(
                before: before, after: after, beforePoints: pts, afterPoints: shifted,
                mesh: mesh, t: t))
            // Canonical endpoints == linear endpoints, byte for byte.
            XCTAssertEqual(try pixels(canonicalOut), try pixels(linearOut))

            // And they carry the endpoint's own source content.
            let source = t == 0 ? before : after
            let m = meanRGB(try pixels(canonicalOut))
            XCTAssertGreaterThan(m.n, size * size / 2)
            let ref = meanRGB(try pixels(source), mask: try pixels(canonicalOut))
            XCTAssertLessThan(abs(m.r - ref.r), 5)
            XCTAssertLessThan(abs(m.g - ref.g), 5)
            XCTAssertLessThan(abs(m.b - ref.b), 5)
        }
    }

    /// Pose normalization: with the AFTER face shifted +40px, canonical mode
    /// at t = 0.5 warps BOTH passes onto the canonical layout, so the
    /// feature re-registers at its canonical position (centroid move ≈ 0)
    /// instead of the linear morph's +20px halfway shear.
    func testCanonicalMidpointReRegistersShiftedFace() throws {
        let pts = gridPoints()
        let k = 3 * 11 + 5                                  // interior grid point
        let center = pts[k]
        let shift = CGFloat(40)

        let before = try squareImage(background: white, square: black, center: center, half: 12)
        let after = try squareImage(
            background: white, square: black,
            center: CGPoint(x: center.x + shift, y: center.y), half: 12)
        var afterPts = pts
        for i in 0..<afterPts.count { afterPts[i].x += shift }

        let out = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: afterPts,
            mesh: mesh, t: 0.5, canonical: true))
        let beforeCentroid = darkCentroid(try pixels(before))
        let outCentroid = darkCentroid(try pixels(out))
        XCTAssertGreaterThan(beforeCentroid.n, 100, "square must be present in source")
        XCTAssertGreaterThan(outCentroid.n, 100, "square must survive the warp")
        // Both passes render at the canonical pose → feature back at center.
        XCTAssertEqual(outCentroid.x - beforeCentroid.x, 0, accuracy: 8)
        XCTAssertEqual(outCentroid.y - beforeCentroid.y, 0, accuracy: 5)
    }

    /// Canonical renders are deterministic (pure function of inputs).
    func testCanonicalRenderIsDeterministic() throws {
        let pts = gridPoints()
        var shifted = pts
        for i in 0..<shifted.count { shifted[i].x += 18 }
        let before = try halvesImage(left: red, right: blue)
        let after = try solidImage(blue)
        let first = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: shifted,
            mesh: mesh, t: 0.5, canonical: true))
        let second = try XCTUnwrap(FaceMorphRender.render(
            before: before, after: after, beforePoints: pts, afterPoints: shifted,
            mesh: mesh, t: 0.5, canonical: true))
        XCTAssertEqual(try pixels(first), try pixels(second))
    }
}


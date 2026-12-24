import CoreGraphics
import Foundation

/// Classic per-triangle affine morph between two aligned face crops.
///
/// Both images must be same-size aligned crops (512×512 canonical face crops)
/// and both point arrays index the SAME fixed mesh topology (i.e. they are
/// parallel to `mesh.points`), so triangle `i` covers the same facial feature
/// in every frame.
///
/// Algorithm (two-pass warp + blend, all CPU/CGContext, fully deterministic —
/// no Date, no randomness):
///  1. Destination geometry at parameter `t`:
///     * Linear mode (default): each mesh vertex is linearly interpolated
///       `D_i = lerp(beforePoints_i, afterPoints_i, t)`; one shared `D`.
///     * Canonical mode (`canonical: true`): per-pass asymmetric targets —
///       each pass lerps from its OWN landmarks toward the mesh's reference
///       layout (`mesh.points`) on the triangle ramp `k(t) = min(2t, 2(1-t))`
///       (see `MorphMeshData.canonicalRamp`): pass A warps toward
///       `lerp(beforePoints, canonical, k)`, pass B toward
///       `lerp(afterPoints, canonical, k)`. Both faces render at their own
///       pose at t = 0/1 and meet exactly at the canonical pose at t = 0.5
///       (pose-normalized crossfade).
///  2. Pass A warps `before` into its destination (per-triangle affine from
///     the beforePoints triangle to the destination triangle, clip, draw);
///     pass B warps `after` the same way.
///  3. The two RGBA8 sRGB bitmaps are blended per channel:
///     `result = (1 - t) · warpedA + t · warpedB` (premultiplied space, so the
///     byte blend is exact for opaque warped pixels).
///
/// Performance: ~76 clipped triangle draws per pass at 512² — well under
/// 100 ms per render on Apple Silicon in Release (measured in
/// `FaceMorphRenderTests`).
public enum FaceMorphRender {
    /// Warp `before` from its own landmarks onto `targetPoints` at FULL
    /// weight — a single pass, no blend. This is the primitive the canonical
    /// tier bake needs: render(before:after:t:) couples its geometry ramp to
    /// the A/B blend, so "warp to the target at t = 1" returns the un-warped
    /// `after` image (the canonical-bake no-op of 2026-10-10).
    public static func warpedToTarget(
        before: CGImage,
        beforePoints: [CGPoint],
        targetPoints: [CGPoint],
        mesh: CanonicalFaceMesh
    ) -> CGImage? {
        let n = mesh.points.count
        guard beforePoints.count == n, targetPoints.count == n,
              before.width > 0, before.height > 0,
              let ctx = makeContext(w: before.width, h: before.height)
        else { return nil }
        ctx.interpolationQuality = .high
        for tri in mesh.triangles {
            guard tri.count == 3 else { continue }
            let (i0, i1, i2) = (tri[0], tri[1], tri[2])
            guard i0 < n, i1 < n, i2 < n else { continue }
            warp(
                ctx, source: before,
                src: [beforePoints[i0], beforePoints[i1], beforePoints[i2]],
                dst: [targetPoints[i0], targetPoints[i1], targetPoints[i2]])
        }
        return ctx.makeImage()
 }

    /// Render the morph between `before` and `after` at parameter `t`.
    ///
    /// - Parameters:
    ///   - before/after: aligned same-size face crops (canvas size is taken
    ///     from `before`).
    ///   - beforePoints/afterPoints: landmark points parallel to
    ///     `mesh.points` (count must match exactly).
    ///   - mesh: canonical triangulation shared by both point sets. Its
    ///     `points` double as the canonical reference layout in canonical
    ///     mode.
    ///   - t: morph parameter; 0 returns exactly `before`, 1 exactly `after`.
    ///     Values outside 0…1 are clamped.
    ///   - pointSpace: the pixel space the landmarks were measured in, when
    ///     that isn't the images' own size (relit crops are 1024 px, their
    ///     landmarks 512). The images may then differ in size too: the
    ///     canvas takes the larger one. nil = points are in image pixels.
    ///   - feathered: fade the result out towards the mesh hull, exactly like
    ///     the player's overlay, so it can be drawn over a crossfade without
    ///     a visible edge.
    ///   - canonical: canonical-lock pose normalization (default false =
    ///     the original linear morph). Matches the player's `canonicalLock`
    ///     and `MorphMeshData`'s `canonical` targets.
    /// - Returns: the blended 512-class RGBA8 sRGB crop, or nil on any
    ///   failure: point-count mismatch, image size mismatch, empty canvas, or
    ///   context/image creation failure. Individually degenerate (collinear)
    ///   triangles are skipped rather than failing the whole render.
    public static func render(
        before: CGImage, after: CGImage,
        beforePoints: [CGPoint], afterPoints: [CGPoint],
        mesh: CanonicalFaceMesh,
        t: Double,
        pointSpace: CGSize? = nil,
        feathered: Bool = false,
        canonical: Bool = false,
        canonicalPoints: [CGPoint]? = nil,
        canonicalAPoints: [CGPoint]? = nil,
        canonicalBPoints: [CGPoint]? = nil
    ) -> CGImage? {
        let n = mesh.points.count
        if let cp = canonicalPoints, cp.count != n { return nil }
        if let cp = canonicalAPoints, cp.count != n { return nil }
        if let cp = canonicalBPoints, cp.count != n { return nil }
        guard beforePoints.count == n, afterPoints.count == n else { return nil }
        guard pointSpace != nil
                || (before.width == after.width && before.height == after.height),
              before.width > 0, before.height > 0,
              after.width > 0, after.height > 0
        else { return nil }

        let t = min(max(t, 0), 1)
        let w = max(before.width, after.width)
        let h = max(before.height, after.height)
        let canvas = CGSize(width: w, height: h)
        // Everything below works in canvas pixels.
        let sx = pointSpace.map { canvas.width / $0.width } ?? 1
        let sy = pointSpace.map { canvas.height / $0.height } ?? 1
        func scaled(_ points: [CGPoint]) -> [CGPoint] {
            pointSpace == nil ? points : points.map { CGPoint(x: $0.x * sx, y: $0.y * sy) }
        }
        let beforePoints = scaled(beforePoints), afterPoints = scaled(afterPoints)
        let meshPoints = scaled(mesh.points)
        let canonicalPoints = canonicalPoints.map(scaled)
        let canonicalAPoints = canonicalAPoints.map(scaled)
        let canonicalBPoints = canonicalBPoints.map(scaled)

        guard let ctxA = makeContext(w: w, h: h),
              let ctxB = makeContext(w: w, h: h),
              let ctxOut = makeContext(w: w, h: h)
        else { return nil }
        // Plain bilinear, like the GPU. Anything higher resamples the whole
        // image region for every triangle: 3× the time, no visible gain.
        ctxA.interpolationQuality = .low
        ctxB.interpolationQuality = .low

        // 1. Morphed destination geometry per pass (shared in linear mode).
        //    Canonical mode lerps each pass toward mesh.points on k(t).
        let canonicalMode = canonical || canonicalAPoints != nil || canonicalBPoints != nil
        let ramp = canonicalMode ? MorphMeshData.canonicalRamp(t: t) : t
        var destA = [CGPoint](repeating: .zero, count: n)
        var destB = [CGPoint](repeating: .zero, count: n)
        for i in 0..<n {
            let b = beforePoints[i], a = afterPoints[i]
            if canonicalMode {
                // Per-pass target: explicit canonicalA/B points when given
                // (pose frontalization), else the mesh reference layout.
                let ca = canonicalAPoints?[i] ?? canonicalPoints?[i] ?? meshPoints[i]
                let cb = canonicalBPoints?[i] ?? canonicalPoints?[i] ?? meshPoints[i]
                destA[i] = CGPoint(
                    x: b.x + (ca.x - b.x) * ramp,
                    y: b.y + (ca.y - b.y) * ramp)
                destB[i] = CGPoint(
                    x: a.x + (cb.x - a.x) * ramp,
                    y: a.y + (cb.y - a.y) * ramp)
            } else {
                let d = CGPoint(
                    x: b.x + (a.x - b.x) * t,
                    y: b.y + (a.y - b.y) * t)
                destA[i] = d
                destB[i] = d
            }
        }

        // 2. Warp passes: A warps `before` into destA, B warps `after` into
        //    destB (identical in linear mode, canonical-targeted otherwise).
        //    Side by side: each pass owns its context.
        let passes = [(ctxA, before, beforePoints, destA), (ctxB, after, afterPoints, destB)]
        DispatchQueue.concurrentPerform(iterations: passes.count) { pass in
            let (ctx, source, src, dst) = passes[pass]
            for tri in mesh.triangles {
                guard tri.count == 3 else { continue }
                let (i0, i1, i2) = (tri[0], tri[1], tri[2])
                guard i0 < n, i1 < n, i2 < n else { continue }
                warp(ctx, source: source,
                     src: [src[i0], src[i1], src[i2]], dst: [dst[i0], dst[i1], dst[i2]])
            }
        }

        // 3. Per-channel blend in premultiplied sRGB space:
        //    out = (1 - t)·A + t·B via 8.8 fixed-point weights (wA + wB = 256,
        //    so t = 0 and t = 1 reproduce the source bytes exactly).
        guard let a = ctxA.data?.assumingMemoryBound(to: UInt8.self),
              let b = ctxB.data?.assumingMemoryBound(to: UInt8.self),
              let o = ctxOut.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        let wB = Int((t * 256.0).rounded())
        let wA = 256 - wB
        let count = w * h * 4
        for i in 0..<count {
            o[i] = UInt8(clamping: (Int(a[i]) * wA + Int(b[i]) * wB + 128) >> 8)
        }
        if feathered {
            // Same vertices and alphas as the player's overlay.
            guard let overlay = MorphMeshData(
                pointsA: destA, pointsB: destA, triangles: mesh.triangles,
                size: canvas, t: 0)
            else { return nil }
            applyFeather(overlay, points: destA, to: o, w: w, h: h)
        }
        return ctxOut.makeImage()
    }

    /// Multiply the premultiplied RGBA canvas by the overlay's per-vertex
    /// feather alpha, interpolated across each triangle as the GPU does it.
    private static func applyFeather(
        _ overlay: MorphMeshData, points: [CGPoint],
        to pixels: UnsafeMutablePointer<UInt8>, w: Int, h: Int
    ) {
        var alpha = [Float](repeating: 0, count: w * h)
        let index = overlay.triangleIndices
        alpha.withUnsafeMutableBufferPointer { alpha in
            for k in stride(from: 0, to: index.count - 2, by: 3) {
                let (i0, i1, i2) = (Int(index[k]), Int(index[k + 1]), Int(index[k + 2]))
                let (p0, p1, p2) = (points[i0], points[i1], points[i2])
                let area = (p1.x - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (p1.y - p0.y)
                guard abs(area) > 1e-6 else { continue }
                let (f0, f1, f2) = (overlay.featherAlphaA[i0], overlay.featherAlphaA[i1],
                                    overlay.featherAlphaA[i2])
                let minX = max(0, Int(min(p0.x, p1.x, p2.x))), maxX = min(w - 1, Int(max(p0.x, p1.x, p2.x)))
                let minY = max(0, Int(min(p0.y, p1.y, p2.y))), maxY = min(h - 1, Int(max(p0.y, p1.y, p2.y)))
                guard minX <= maxX, minY <= maxY else { continue }
                for y in minY...maxY {
                    let cy = CGFloat(y) + 0.5
                    for x in minX...maxX {
                        let cx = CGFloat(x) + 0.5
                        let b1 = ((cx - p0.x) * (p2.y - p0.y) - (p2.x - p0.x) * (cy - p0.y)) / area
                        let b2 = ((p1.x - p0.x) * (cy - p0.y) - (cx - p0.x) * (p1.y - p0.y)) / area
                        let b0 = 1 - b1 - b2
                        // Slack so a pixel on a shared edge is never missed.
                        guard b0 >= -1e-3, b1 >= -1e-3, b2 >= -1e-3 else { continue }
                        alpha[y * w + x] = f0 * Float(b0) + f1 * Float(b1) + f2 * Float(b2)
                    }
                }
            }
            for i in 0..<(w * h) where alpha[i] < 1 {
                let f = max(0, alpha[i])
                for c in 0..<4 { pixels[i * 4 + c] = UInt8(Float(pixels[i * 4 + c]) * f + 0.5) }
            }
        }
    }

    /// Draw `source` textured through the affine map `src → dst`, clipped to
    /// the destination triangle `dst`. Degenerate (near-zero area) triangles
    /// are skipped.
    private static func warp(
        _ ctx: CGContext, source: CGImage,
        src: [CGPoint], dst: [CGPoint]
    ) {
        guard let xform = affine(src: src, dst: dst) else { return }
        // Draws into the context's full size, whatever the source's own size.
        // The context is bottom-left-origin (y-up user space) while all
        // landmark points are image-space (y-down). The draw pipeline is
        // implicitly conjugated by F: (x, y) → (x, h − y) — draw(image:in:)
        // places the image's top row at the rect's user-space maxY, and
        // makeImage() flips back on output. An affine fitted on y-down
        // points must therefore be conjugated by F (CTM = F·T·F), or every
        // rotation/shear component acts MIRRORED about the horizontal:
        // x-translations and pure scales survive (why the x-shift dot probe
        // passed) while vertical shifts INVERT and off-eye-line content
        // displaces wrongly — the 2026-10-10 canonical-bake residual
        // (eyes locked, mouth/oval ~10px off; python replica of the same
        // warp: 1.5px). WarpedToTargetTests pins vertical + rotation now.
        let w = CGFloat(ctx.width), h = CGFloat(ctx.height)
        let flip = CGAffineTransform(
            a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        ctx.saveGState()
        // Hard-edged clip: with antialiasing, two neighbours each cover half
        // of the pixels on their shared edge and leave a see-through hairline.
        ctx.setShouldAntialias(false)
        // Clip where the conjugated content will LAND in user space:
        // user position of a destination landmark = dst · F = (x_d, h − y_d).
        // (Pre-conjugation the clip sat at raw y-down dst and only matched
        // approximately, because near-identity warps hug the mirror line.)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: dst[0].x, y: h - dst[0].y))
        path.addLine(to: CGPoint(x: dst[1].x, y: h - dst[1].y))
        path.addLine(to: CGPoint(x: dst[2].x, y: h - dst[2].y))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.clip()
        ctx.concatenate(flip)    // F·T·F — see conjugation note above
        ctx.concatenate(xform)
        ctx.concatenate(flip)
        ctx.draw(
            source,
            in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()
    }

    /// Exact affine transform (2×3) mapping the triangle `src` onto `dst`,
    /// solved directly from the three point correspondences. Returns nil when
    /// the source triangle is degenerate (|det| below epsilon).
    private static func affine(src s: [CGPoint], dst d: [CGPoint]) -> CGAffineTransform? {
        let det = (s[1].x - s[0].x) * (s[2].y - s[0].y)
                - (s[2].x - s[0].x) * (s[1].y - s[0].y)
        guard abs(det) > 1e-6 else { return nil }
        let a  = ((d[1].x - d[0].x) * (s[2].y - s[0].y)
                - (d[2].x - d[0].x) * (s[1].y - s[0].y)) / det
        let c  = ((d[2].x - d[0].x) * (s[1].x - s[0].x)
                - (d[1].x - d[0].x) * (s[2].x - s[0].x)) / det
        let b  = ((d[1].y - d[0].y) * (s[2].y - s[0].y)
                - (d[2].y - d[0].y) * (s[1].y - s[0].y)) / det
        let dd = ((d[2].y - d[0].y) * (s[1].x - s[0].x)
                - (d[1].y - d[0].y) * (s[2].x - s[0].x)) / det
        let tx = d[0].x - a * s[0].x - c * s[0].y
        let ty = d[0].y - b * s[0].x - dd * s[0].y
        return CGAffineTransform(a: a, b: b, c: c, d: dd, tx: tx, ty: ty)
    }

    /// RGBA8 premultiplied sRGB bitmap context (the render canvas format).
    private static func makeContext(w: Int, h: Int) -> CGContext? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

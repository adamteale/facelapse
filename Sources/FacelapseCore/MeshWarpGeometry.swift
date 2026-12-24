import CoreGraphics
import Foundation
import simd

/// Metal shader source for the player's mesh-warp morph overlay. Lives in
/// FacelapseCore (next to the geometry that produces its vertex payload) so
/// the payload layout, the shader's attributes, and the CPU exporter all
/// share one module; the player's `MeshWarpOverlay` compiles it at init.
///
/// Inputs match `MorphMeshData.interleavedVertices()` exactly: per vertex
/// [px, py, uA, vA, uB, vB] as float2s (attribute offsets 0/8/16 in
/// buffer 0), plus a per-vertex feather alpha (one float, buffer 1).
/// Inputs arrive through a [[stage_in]] struct mapped entirely by the
/// pipeline's MTLVertexDescriptor — direct [[attribute]] parameters reject
/// `packed_float2` on this toolchain, and the stage_in form is the
/// descriptor-driven path whose offsets don't depend on struct ABI.
public enum MeshWarpShader {
    public static let meshShaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct MeshVaryings {
            float4 position [[position]];
            float2 uvA;
            float2 uvB;
            float feather;
        };

        // morphBlend: A->B texture mix weight inside the mesh (== the
        // crossfade t; also the pass-B draw weight in split mode).
        // edgeAlpha: composite opacity of this draw over what's below.
        // passSelect: 0 = sample mix(texA, texB, morphBlend) (single-pass
        // mode, and split-mode pass A with morphBlend 0), 1 = sample texB
        // only (split-mode pass B).
        struct MeshUniforms {
            float morphBlend;
            float edgeAlpha;
            float passSelect;
            float zoom;
            float2 pan;
        };

        struct MeshVertexIn {
            float2 position [[attribute(0)]];
            float2 uvA      [[attribute(1)]];
            float2 uvB      [[attribute(2)]];
            float feather   [[attribute(3)]];
        };

        // Positions arrive normalized 0-1 with y already flipped
        // (bottom-left origin), so clip space is just *2 - 1.
        vertex MeshVaryings meshVertex(MeshVertexIn in [[stage_in]]) {
            MeshVaryings v;
            v.position = float4(in.position * 2.0 - 1.0, 0.0, 1.0);
            v.uvA = in.uvA;
            v.uvB = in.uvB;
            v.feather = in.feather;
            return v;
        }

        fragment float4 meshFragment(MeshVaryings v         [[stage_in]],
                                     texture2d<float> texA  [[texture(0)]],
                                     texture2d<float> texB  [[texture(1)]],
                                     constant MeshUniforms &u [[buffer(0)]],
                                     sampler s              [[sampler(0)]]) {
            float2 uvA = (v.uvA - 0.5) / u.zoom + u.pan + 0.5;
            float2 uvB = (v.uvB - 0.5) / u.zoom + u.pan + 0.5;
            float4 c = (u.passSelect < 0.5)
                ? mix(texA.sample(s, uvA), texB.sample(s, uvB), u.morphBlend)
                : texB.sample(s, uvB);
            // Feather: alpha ramps to 0 approaching the landmark hull, so
            // the mesh dissolves into the background quad instead of
            // showing a hard seam at the hull boundary.
            return float4(c.rgb, u.edgeAlpha * v.feather);
        }
        """
}

/// Pure geometry for the player's mesh-warp morph crossfade.
///
/// Given the 76-point landmark sets of two aligned same-size crops (crop
/// pixel space, top-left origin, y-down — the space `FaceLandmarks.extract`
/// produces) plus the shared canonical triangulation, a morph parameter
/// `t`, and an optional canonical reference layout, this computes
/// everything the GPU needs to draw the warped face:
///
///  - `positionsA` / `positionsB`: per-pass destination geometry,
///    normalized to 0–1 and y-flipped (bottom-left origin) so the vertex
///    shader only needs `pos * 2 - 1` to reach clip space.
///    * Linear mode (`canonical == nil`): both equal the lerped
///      `lerp(A_i, B_i, t)` — the classic shared-geometry morph.
///    * Canonical-lock mode (`canonical != nil`, parallel to the point
///      sets): each pass lerps from its OWN landmarks toward the shared
///      canonical layout on a triangle ramp `k(t) = min(2t, 2(1-t))`:
///          destA = lerp(pointsA, canonical, k(t))
///          destB = lerp(pointsB, canonical, k(t))
///      so at t = 0 both passes sit at their own pose, at t = 0.5 BOTH sit
///      exactly at the canonical pose (pose-normalized crossfade — the
///      faces meet at the canonical nose, not at a halfway sheared
///      geometry), and at t = 1 they are back at their own poses. The ramp
///      is shared by both passes; only the source landmarks differ.
///  - `uvA` / `uvB`: per-vertex texture coordinates in normalized sample
///    space (top-left origin, matching Metal's texture layout, where (0,0)
///    is texel row 0). Each vertex carries BOTH frames' landmark UVs, so a
///    triangle warped to the destination geometry samples A and B across
///    the same facial feature. UVs are never lerped — A's vertex always
///    shows A's landmark. In canonical-lock mode the GPU draws the two
///    passes as separate vertex regions (`interleavedVerticesSplit()`);
///    UVs are identical in both regions.
///  - `featherAlphaA` / `featherAlphaB`: per-vertex composite alpha that
///    ramps smoothly 0 → 1 over a band inside the hull boundary, so the
///    mesh layer dissolves into the background crossfade quad at the hull
///    rim instead of cutting off (the interpolated alpha reaches ~0 at the
///    hull edge and 1 at `featherWidthFraction`·min(w,h) inside it).
///    * Linear mode: distances are measured against the hull of the
///      CURRENT lerped destination geometry — recomputed on every build,
///      deterministic, and O(vertices × hull edges), so memoization would
///      cost more than it saves.
///    * Canonical-lock mode: distances are measured against the CANONICAL
///      hull for BOTH passes. The reference is therefore stable across the
///      whole fade (no crawling feather), and both passes converge onto it
///      exactly at t = 0.5.
///
/// Linear ops commute with the y-flip, so `position = lerp(flip(A), flip(B), t)`
/// equals `flip(lerp(A, B, t))` — tested explicitly.
///
/// Deterministic: pure arithmetic, no Date/randomness. Cheap per frame
/// (76 vertices; hull + distance math is a few thousand float ops) — safe
/// to rebuild every display frame during a crossfade.
public struct MorphMeshData: Equatable, Sendable {
    /// Feather band width as a fraction of min(crop width, height): the
    /// alpha goes 0 at the hull edge to 1 this far inside it. Chosen at 8%
    /// (mid-range of the 6–10% design spec).
    public static let featherWidthFraction: Float = 0.08

    /// Largest yaw difference (radians) a pair may morph across; beyond it
    /// 2D correspondence breaks down (nose and mouth sweep over the face),
    /// so the player and the exporter both dissolve instead.
    public static let maxYawGap: Double = 0.44

    /// Pass-A destination vertex positions, normalized 0–1 crop space,
    /// y-flipped for Metal (y = 0 is the crop's BOTTOM edge).
    public let positionsA: [SIMD2<Float>]
    /// Pass-B destination vertex positions (same space). Equals
    /// `positionsA` in linear mode.
    public let positionsB: [SIMD2<Float>]
    /// Backward-compatible alias for the pass-A geometry — the single
    /// shared lerped geometry in linear mode.
    public var positions: [SIMD2<Float>] { positionsA }
    /// Texture A sample coordinates, normalized 0–1, top-left origin.
    public let uvA: [SIMD2<Float>]
    /// Texture B sample coordinates, normalized 0–1, top-left origin.
    public let uvB: [SIMD2<Float>]
    /// Flat triangle index list (3 per triangle), validated against the
    /// vertex count. Degenerate/invalid triangles are skipped.
    public let triangleIndices: [UInt16]
    /// Per-vertex feather alpha for pass A: 0 at the hull boundary,
    /// smoothstepping to 1 at the feather width inside it.
    public let featherAlphaA: [Float]
    /// Per-vertex feather alpha for pass B (equals A in linear mode).
    public let featherAlphaB: [Float]
    /// True when canonical-lock targets were used (per-pass asymmetric
    /// geometry; the GPU must draw the two passes as split regions).
    public let usesCanonicalTargets: Bool

    /// Builds the morph mesh, or nil for unusable input: count mismatch,
    /// empty points, non-positive crop size, canonical layout with a
    /// mismatched count, or no valid triangle left.
    public init?(
        pointsA: [CGPoint],
        pointsB: [CGPoint],
        triangles: [[Int]],
        size: CGSize,
        t: Double,
        canonicalA: [CGPoint]? = nil,
        canonicalB: [CGPoint]? = nil
    ) {
        guard pointsA.count == pointsB.count, !pointsA.isEmpty,
              pointsA.count <= Int(UInt16.max),
              size.width > 0, size.height > 0
        else { return nil }
        // Canonical targets must be parallel to their landmark sets.
        if let canonicalA, canonicalA.count != pointsA.count { return nil }
        if let canonicalB, canonicalB.count != pointsB.count { return nil }

        let t = min(max(t, 0), 1)
        let w = Float(size.width)
        let h = Float(size.height)
        let n = pointsA.count
        let ft = Float(t)
        // Canonical (locked-head) mode pins BOTH passes to their canonical
        // targets for the whole fade: the crossfade becomes a pure texture
        // dissolve between two canonically-registered faces (one coherent
        // head, no shear). Per-pass targets allow asymmetric registration;
        // a pass without a target stays at its own landmarks.
        let canonicalMode = canonicalA != nil || canonicalB != nil

        var positionsA = [SIMD2<Float>]()
        var positionsB = [SIMD2<Float>]()
        var uvA = [SIMD2<Float>]()
        var uvB = [SIMD2<Float>]()
        positionsA.reserveCapacity(n)
        positionsB.reserveCapacity(n)
        uvA.reserveCapacity(n)
        uvB.reserveCapacity(n)

        for i in 0..<n {
            // Normalized sample space (top-left origin, y-down) — these ARE
            // the texture coordinates for each frame's texture.
            let na = SIMD2<Float>(Float(pointsA[i].x) / w, Float(pointsA[i].y) / h)
            let nb = SIMD2<Float>(Float(pointsB[i].x) / w, Float(pointsB[i].y) / h)
            uvA.append(na)
            uvB.append(nb)
            let da: SIMD2<Float>
            let db: SIMD2<Float>
            if canonicalMode {
                // Per-pass target: canonicalA/B when given, else the pass's
                // own landmarks. PINNED (no ramp): the head is canonical for
                // the entire fade, not just mid-fade.
                if let ca = canonicalA?[i] {
                    da = SIMD2<Float>(Float(ca.x) / w, Float(ca.y) / h)
                } else {
                    da = na
                }
                if let cb = canonicalB?[i] {
                    db = SIMD2<Float>(Float(cb.x) / w, Float(cb.y) / h)
                } else {
                    db = nb
                }
            } else {
                da = na + (nb - na) * ft
                db = da
            }
            // Y-flip for Metal: bottom-left origin positions.
            positionsA.append(SIMD2<Float>(da.x, 1 - da.y))
            positionsB.append(SIMD2<Float>(db.x, 1 - db.y))
        }

        var indices = [UInt16]()
        indices.reserveCapacity(triangles.count * 3)
        for tri in triangles where tri.count == 3 {
            let (i0, i1, i2) = (tri[0], tri[1], tri[2])
            guard i0 < n, i1 < n, i2 < n else { continue }
            indices.append(UInt16(i0))
            indices.append(UInt16(i1))
            indices.append(UInt16(i2))
        }
        guard indices.count >= 3 else { return nil }

        // Feather: per-vertex alpha measured against the reference hull
        // (canonical hull in canonical-lock mode — stable across the fade;
        // current lerped hull in linear mode).
        let width = MorphMeshData.featherWidthFraction * min(w, h)
        let featherAlphaA: [Float]
        let featherAlphaB: [Float]
        if canonicalMode {
            let hullA = MorphMeshData.convexHull(
                MorphMeshData.pixelPoints(positionsA, w: w, h: h))
            let hullB = MorphMeshData.convexHull(
                MorphMeshData.pixelPoints(positionsB, w: w, h: h))
            featherAlphaA = MorphMeshData.featherAlphas(
                MorphMeshData.pixelPoints(positionsA, w: w, h: h), hull: hullA, width: width)
            featherAlphaB = MorphMeshData.featherAlphas(
                MorphMeshData.pixelPoints(positionsB, w: w, h: h), hull: hullB, width: width)
        } else {
            // Same geometry for both passes — one hull, one alpha set.
            let pixels = MorphMeshData.pixelPoints(positionsA, w: w, h: h)
            let hull = MorphMeshData.convexHull(pixels)
            let alpha = MorphMeshData.featherAlphas(pixels, hull: hull, width: width)
            featherAlphaA = alpha
            featherAlphaB = alpha
        }

        self.positionsA = positionsA
        self.positionsB = positionsB
        self.uvA = uvA
        self.uvB = uvB
        self.triangleIndices = indices
        self.featherAlphaA = featherAlphaA
        self.featherAlphaB = featherAlphaB
        self.usesCanonicalTargets = canonicalMode
    }

    /// Canonical-lock progress ramp: `k(t) = min(2t, 2(1-t))` clamped to
    /// 0…1. Both passes lerp from their own landmarks toward the canonical
    /// layout by this amount — own pose at t = 0/1, canonical pose at
    /// t = 0.5. Shared by the GPU mesh and the CPU exporter.
    public static func canonicalRamp(t: Double) -> Double {
        let t = min(max(t, 0), 1)
        return min(2 * t, 2 * (1 - t))
    }

    /// Interleaved vertex payload for a single MTLBuffer:
    /// per vertex `[px, py, uA, vA, uB, vB]` (24 bytes, matching the player's
    /// MTLVertexDescriptor: position @0, uvA @8, uvB @16). In canonical-lock
    /// mode use `interleavedVerticesSplit()` instead.
    public func interleavedVertices() -> [Float] {
        interleaved(positions: positionsA)
    }

    /// Split-pass payload for canonical-lock rendering: the interleaved
    /// region built from `positionsA` followed by the region built from
    /// `positionsB`, each `floatsPerRegion` = vertexCount × 6 floats,
    /// identical format to `interleavedVertices()`. Draw both regions with
    /// the same index buffer, the second at a 256-byte-aligned buffer
    /// offset of `floatsPerRegion × 4` bytes.
    public func interleavedVerticesSplit() -> (payload: [Float], floatsPerRegion: Int) {
        let a = interleaved(positions: positionsA)
        let b = interleaved(positions: positionsB)
        return (a + b, a.count)
    }

    private func interleaved(positions: [SIMD2<Float>]) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(positions.count * 6)
        for i in 0..<positions.count {
            out.append(positions[i].x)
            out.append(positions[i].y)
            out.append(uvA[i].x)
            out.append(uvA[i].y)
            out.append(uvB[i].x)
            out.append(uvB[i].y)
        }
        return out
    }

    /// Composite opacity of the morph mesh OVER the linear-crossfaded
    /// background quad. 0 at t = 0/1 (the background already shows exactly
    /// the right image, so the overlay would only alias), 1 mid-fade where
    /// the geometry displacement — and the ghosting it removes — peaks.
    /// Deterministic smoothstep ramp: 0→1 over t ∈ 0…0.25, 1→0 over 0.75…1.
    public static func compositeAlpha(t: Double) -> Float {
        func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
            let k = min(max((x - e0) / (e1 - e0), 0), 1)
            return k * k * (3 - 2 * k)
        }
        return Float(smoothstep(0, 0.25, t) * (1 - smoothstep(0.75, 1, t)))
    }

    // MARK: - Feather math (crop pixel space, top-left origin, y-down)

    /// Normalized y-flipped GPU positions → crop pixel points (y-down).
    private static func pixelPoints(
        _ positions: [SIMD2<Float>], w: Float, h: Float
    ) -> [CGPoint] {
        positions.map {
            CGPoint(x: CGFloat($0.x * w), y: CGFloat((1 - $0.y) * h))
        }
    }

    /// Per-vertex feather alpha for one pass's pixel points against the
    /// reference hull. Degenerate hull or width → alpha 1 everywhere
    /// (feather disabled rather than a visible hard edge).
    private static func featherAlphas(
        _ points: [CGPoint], hull: [CGPoint], width: Float
    ) -> [Float] {
        guard hull.count >= 3, width > 0 else {
            return [Float](repeating: 1, count: points.count)
        }
        return points.map {
            featherAlpha(distance: hullSignedDistance($0, hull: hull), width: width)
        }
    }

    /// Smoothstep 0→1 over `0 … width` of the signed hull distance:
    /// ≈0 at/beyond the boundary, ≈1 well inside it.
    private static func featherAlpha(distance: Float, width: Float) -> Float {
        let k = min(max(distance / width, 0), 1)
        return k * k * (3 - 2 * k)
    }

    /// Signed distance from `p` to the convex hull boundary (positive
    /// inside, 0 on an edge, negative outside). Uses the exact distance to
    /// the nearest hull SEGMENT plus a convex inside test, so it is correct
    /// for near-boundary points on either side regardless of winding.
    private static func hullSignedDistance(_ p: CGPoint, hull: [CGPoint]) -> Float {
        // Winding from the COMPLETE shoelace sum (a partial sum's sign is
        // not the polygon's orientation).
        var area2 = 0.0
        for i in 0..<hull.count {
            let a = hull[i]
            let b = hull[(i + 1) % hull.count]
            area2 += a.x * b.y - b.x * a.y
        }
        let ccw = area2 > 0
        var best = Double.infinity
        var inside = true
        for i in 0..<hull.count {
            let a = hull[i]
            let b = hull[(i + 1) % hull.count]
            let cr = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            // Interior of a CCW (shoelace-positive) hull is strictly
            // left of every edge; CW is strictly right. On-edge points
            // (cross == 0) count as inside — their distance is 0 anyway.
            if ccw ? cr < 0 : cr > 0 { inside = false }
            best = min(best, pointSegmentDistance(p, a, b))
        }
        return Float(inside ? best : -best)
    }

    private static func pointSegmentDistance(
        _ p: CGPoint, _ a: CGPoint, _ b: CGPoint
    ) -> Double {
        let abx = b.x - a.x, aby = b.y - a.y
        let len2 = abx * abx + aby * aby
        let t: Double
        if len2 == 0 {
            t = 0
        } else {
            t = min(1, max(0, ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2))
        }
        let dx = p.x - (a.x + t * abx)
        let dy = p.y - (a.y + t * aby)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Andrew's monotone chain convex hull, deterministic. Collinear and
    /// duplicate points are dropped; fewer than 3 unique points → [].
    private static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        var unique = [CGPoint]()
        unique.reserveCapacity(sorted.count)
        for p in sorted where unique.last != p { unique.append(p) }
        guard unique.count >= 3 else { return [] }

        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }

        var hull = [CGPoint]()
        for p in unique {
            while hull.count >= 2, cross(hull[hull.count - 2], hull[hull.count - 1], p) <= 0 {
                hull.removeLast()
            }
            hull.append(p)
        }
        let lowerCount = hull.count + 1
        for p in unique.reversed() {
            while hull.count >= lowerCount,
                  cross(hull[hull.count - 2], hull[hull.count - 1], p) <= 0 {
                hull.removeLast()
            }
            hull.append(p)
        }
        hull.removeLast()
        return hull
    }
}

/// Neutral pose template for canonical-lock / locked-head rendering.
/// A per-index coordinate-wise MEDIAN across many landmark sets — robust to
/// outlier frames, unlike a mean, and unlike reusing one frame's landmarks
/// (which degenerates canonical-lock into "warp B toward A's pose").
public enum CanonicalTemplate {
    /// Returns nil unless ≥3 equal-count sets are supplied.
    public static func median(from sets: [[CGPoint]]) -> [CGPoint]? {
        guard let first = sets.first, sets.count >= 3,
              sets.allSatisfy({ $0.count == first.count }), !first.isEmpty
        else { return nil }
        return (0..<first.count).map { i in
            let xs = sets.map { $0[i].x }.sorted()
            let ys = sets.map { $0[i].y }.sorted()
            let n = sets.count
            let mid = n / 2
            let mx = n % 2 == 1 ? xs[mid] : (xs[mid - 1] + xs[mid]) / 2
            let my = n % 2 == 1 ? ys[mid] : (ys[mid - 1] + ys[mid]) / 2
            return CGPoint(x: mx, y: my)
        }
    }
}

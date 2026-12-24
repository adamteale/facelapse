import XCTest
import Metal
import CoreGraphics
@testable import FacelapseCore

/// Pure-geometry tests for the player's mesh-warp morph (MorphMeshData).
/// The GPU path is verified by building + running the player; these tests
/// pin the math: invariance for identical point sets, exact midpoints at
/// t = 0.5, normalized ranges, and validation of unusable input.
final class MorphMeshTests: XCTestCase {
    /// 76 deterministic points on a grid inside a 512×512 crop (mimics the
    /// real 76-point landmark layout scale).
    private func grid76(scale: Double = 10, offset: Double = 20) -> [CGPoint] {
        (0..<76).map {
            CGPoint(
                x: offset + Double($0 % 8) * scale,
                y: offset + Double($0 / 8) * scale)
        }
    }

    private var mesh76: CanonicalFaceMesh {
        CanonicalFaceMesh.build(reference: grid76())
    }

    // MARK: Required cases

    /// Identical point sets → lerped positions == source positions
    /// (y-flipped) for every t; uvA == uvB == source UVs.
    func testIdenticalPointSetsAreInvariantInT() {
        let pts = grid76()
        let mesh = mesh76
        for t in [0.0, 0.1, 0.5, 0.9, 1.0] {
            let data = MorphMeshData(
                pointsA: pts, pointsB: pts, triangles: mesh.triangles,
                size: CGSize(width: 512, height: 512), t: t)
            XCTAssertNotNil(data)
            XCTAssertEqual(data!.positions.count, 76)
            XCTAssertEqual(data!.uvA.count, 76)
            XCTAssertEqual(data!.uvB.count, 76)
            for i in 0..<76 {
                // Position: source point, y-flipped to Metal's bottom-left origin.
                XCTAssertEqual(data!.positions[i].x, Float(pts[i].x / 512), accuracy: 1e-6)
                XCTAssertEqual(data!.positions[i].y, 1 - Float(pts[i].y / 512), accuracy: 1e-6)
                // UVs: source point in top-left-origin sample space, both frames.
                XCTAssertEqual(data!.uvA[i].x, Float(pts[i].x / 512), accuracy: 1e-6)
                XCTAssertEqual(data!.uvA[i].y, Float(pts[i].y / 512), accuracy: 1e-6)
                XCTAssertEqual(data!.uvB[i], data!.uvA[i])
            }
            // Triangle topology passes through unchanged.
            XCTAssertEqual(data!.triangleIndices.count, mesh.triangles.count * 3)
        }
    }

    /// t = 0.5 with one point shifted 20px in B → that vertex lands exactly
    /// on the midpoint; every other vertex is untouched; uvA/uvB carry
    /// their respective (unlerped) frames' coordinates.
    func testMidpointWithTwentyPixelShiftAtHalfT() {
        let a = grid76()
        var b = a
        b[0] = CGPoint(x: b[0].x + 20, y: b[0].y)
        let data = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.5)
        XCTAssertNotNil(data)

        // Shifted vertex: exact midpoint (a.x + 10)/512, y unchanged (flipped).
        XCTAssertEqual(data!.positions[0].x, Float((a[0].x + 10) / 512), accuracy: 1e-6)
        XCTAssertEqual(data!.positions[0].y, 1 - Float(a[0].y / 512), accuracy: 1e-6)
        // Unshifted vertices identical to their sources.
        for i in 1..<76 {
            XCTAssertEqual(data!.positions[i].x, Float(a[i].x / 512), accuracy: 1e-6)
            XCTAssertEqual(data!.positions[i].y, 1 - Float(a[i].y / 512), accuracy: 1e-6)
        }
        // UVs are NOT lerped: A's vertex shows A's landmark, B's shows B's.
        XCTAssertEqual(data!.uvA[0].x, Float(a[0].x / 512), accuracy: 1e-6)
        XCTAssertEqual(data!.uvB[0].x, Float((a[0].x + 20) / 512), accuracy: 1e-6)
        XCTAssertEqual(data!.uvB[0].x - data!.uvA[0].x, Float(20.0 / 512.0), accuracy: 1e-6)
    }

    /// All positions and UVs stay within 0…1 for in-crop landmarks.
    func testUVsAndPositionsStayInUnitRange() {
        let a = grid76()
        var b = grid76(scale: 9, offset: 25)   // slightly different, still in-crop
        b[10] = CGPoint(x: b[10].x + 5, y: b[10].y - 3)
        let data = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.37)
        XCTAssertNotNil(data)
        for vertex in data!.positions + data!.uvA + data!.uvB {
            XCTAssertGreaterThanOrEqual(vertex.x, 0)
            XCTAssertLessThanOrEqual(vertex.x, 1)
            XCTAssertGreaterThanOrEqual(vertex.y, 0)
            XCTAssertLessThanOrEqual(vertex.y, 1)
        }
    }

    // MARK: Validation

    func testInvalidInputsReturnNil() {
        let pts = grid76()
        let tris = mesh76.triangles
        let size = CGSize(width: 512, height: 512)

        // Count mismatch between frames.
        XCTAssertNil(MorphMeshData(
            pointsA: pts, pointsB: Array(pts.dropLast()), triangles: tris,
            size: size, t: 0.5))
        // Empty input.
        XCTAssertNil(MorphMeshData(
            pointsA: [], pointsB: [], triangles: tris, size: size, t: 0.5))
        // Degenerate crop size.
        XCTAssertNil(MorphMeshData(
            pointsA: pts, pointsB: pts, triangles: tris, size: .zero, t: 0.5))
        // No usable triangles (collinear points → Delaunay returns nothing).
        let collinear = [
            CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 20),
        ]
        XCTAssertNil(MorphMeshData(
            pointsA: collinear, pointsB: collinear, triangles: [],
            size: size, t: 0.5))
    }

    /// Triangles referencing out-of-range vertices are skipped, not fatal —
    /// as long as at least one valid triangle remains.
    func testOutOfRangeTriangleIndicesAreSkipped() {
        let pts = grid76()
        var tris = mesh76.triangles
        tris.insert([999, 1000, 1001], at: 0)
        let data = MorphMeshData(
            pointsA: pts, pointsB: pts, triangles: tris,
            size: CGSize(width: 512, height: 512), t: 0.5)
        XCTAssertNotNil(data)
        XCTAssertEqual(data!.triangleIndices.count, mesh76.triangles.count * 3)
        // All surviving indices are in range.
        for idx in data!.triangleIndices where Int(idx) >= pts.count {
            XCTFail("index \(idx) out of range")
        }
    }

    // MARK: Interop with the Metal vertex layout

    /// Interleaved payload matches the shader's MTLVertexDescriptor:
    /// 6 floats per vertex — position, uvA, uvB.
    func testInterleavedVertexLayout() {
        let a = grid76()
        var b = a
        b[3] = CGPoint(x: b[3].x, y: b[3].y + 8)
        let data = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.25)
        XCTAssertNotNil(data)
        let flat = data!.interleavedVertices()
        XCTAssertEqual(flat.count, 76 * 6)
        for i in 0..<76 {
            XCTAssertEqual(flat[i * 6 + 0], data!.positions[i].x, accuracy: 1e-7)
            XCTAssertEqual(flat[i * 6 + 1], data!.positions[i].y, accuracy: 1e-7)
            XCTAssertEqual(flat[i * 6 + 2], data!.uvA[i].x, accuracy: 1e-7)
            XCTAssertEqual(flat[i * 6 + 3], data!.uvA[i].y, accuracy: 1e-7)
            XCTAssertEqual(flat[i * 6 + 4], data!.uvB[i].x, accuracy: 1e-7)
            XCTAssertEqual(flat[i * 6 + 5], data!.uvB[i].y, accuracy: 1e-7)
        }
    }

    // MARK: Overlay composite ramp

    /// The morph overlay fades out exactly where the linear crossfade is
    /// already correct (t = 0 and t = 1) and is fully opaque mid-fade.
    func testCompositeAlphaRamp() {
        XCTAssertEqual(MorphMeshData.compositeAlpha(t: 0), 0, accuracy: 1e-6)
        XCTAssertEqual(MorphMeshData.compositeAlpha(t: 1), 0, accuracy: 1e-6)
        XCTAssertEqual(MorphMeshData.compositeAlpha(t: 0.5), 1, accuracy: 1e-6)
        XCTAssertGreaterThan(MorphMeshData.compositeAlpha(t: 0.25), 0.9)
        XCTAssertLessThan(MorphMeshData.compositeAlpha(t: 0.1),
                          MorphMeshData.compositeAlpha(t: 0.5))
        // Clamped outside 0…1.
        XCTAssertEqual(MorphMeshData.compositeAlpha(t: -1), 0, accuracy: 1e-6)
        XCTAssertEqual(MorphMeshData.compositeAlpha(t: 2), 0, accuracy: 1e-6)
    }

    /// Pure function: same inputs, same output.
    func testDeterministic() {
        let a = grid76()
        var b = a
        b[7] = CGPoint(x: b[7].x - 12, y: b[7].y + 4)
        let first = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.6)
        let second = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.6)
        XCTAssertEqual(first, second)
    }

    // MARK: - Feather (hull-boundary alpha ramp)

    /// Feather alpha ≈ 0 at the hull boundary, ≈ 1 well inside, and a
    /// smooth mid value halfway up the band (width = 8% of 512 ≈ 41 px).
    func testFeatherAlphaRampsFromHullEdgeToInterior() {
        // Square hull (100…412)² plus probes at increasing depth.
        let pts: [CGPoint] = [
            CGPoint(x: 100, y: 100), CGPoint(x: 412, y: 100),      // 0–3 hull corners
            CGPoint(x: 412, y: 412), CGPoint(x: 100, y: 412),
            CGPoint(x: 256, y: 256),                               // 4 deep interior (d ≈ 156 px)
            CGPoint(x: 140, y: 256),                               // 5 one band inside (d = 40 px)
            CGPoint(x: 120, y: 256),                               // 6 half a band inside (d = 20 px)
            CGPoint(x: 100, y: 256),                               // 7 exactly on the boundary
        ]
        let mesh = CanonicalFaceMesh.build(reference: pts)
        let data = MorphMeshData(
            pointsA: pts, pointsB: pts, triangles: mesh.triangles,
            size: CGSize(width: 512, height: 512), t: 0.5)
        XCTAssertNotNil(data)
        // At/beyond the hull edge → ≈ 0.
        for i in 0..<4 {
            XCTAssertEqual(data!.featherAlphaA[i], 0, accuracy: 1e-6)
            XCTAssertEqual(data!.featherAlphaB[i], 0, accuracy: 1e-6)
        }
        XCTAssertEqual(data!.featherAlphaA[7], 0, accuracy: 1e-6)
        // Well inside → ≈ 1.
        XCTAssertEqual(data!.featherAlphaA[4], 1, accuracy: 1e-6)
        XCTAssertGreaterThan(data!.featherAlphaA[5], 0.9)
        // Halfway up the band → smooth mid value (monotone ramp).
        XCTAssertGreaterThan(data!.featherAlphaA[6], 0.3)
        XCTAssertLessThan(data!.featherAlphaA[6], 0.7)
        // Linear mode: both passes share one geometry → one alpha set.
        XCTAssertEqual(data!.featherAlphaA, data!.featherAlphaB)
    }

    /// Canonical-lock mode measures the feather against the CANONICAL hull
    /// for BOTH passes: a pass still outside the canonical hull reads ≈ 0
    /// (beyond the edge), and the band is stable across the fade.
    func testCanonicalFeatherUsesCanonicalHull() {
        let canonical: [CGPoint] = [
            CGPoint(x: 200, y: 200), CGPoint(x: 312, y: 200),      // 0–3 canonical hull
            CGPoint(x: 312, y: 312), CGPoint(x: 200, y: 312),
            CGPoint(x: 256, y: 256),                               // 4 deep inside
        ]
        let a = canonical                                          // pass A already canonical
        let b: [CGPoint] = [
            CGPoint(x: 100, y: 100), CGPoint(x: 412, y: 100),      // much larger pose
            CGPoint(x: 412, y: 412), CGPoint(x: 100, y: 412),
            CGPoint(x: 256, y: 256),
        ]
        let mesh = CanonicalFaceMesh.build(reference: a)
        func build(_ t: Double) -> MorphMeshData {
            MorphMeshData(
                pointsA: a, pointsB: b, triangles: mesh.triangles,
                size: CGSize(width: 512, height: 512), t: t, canonicalA: canonical, canonicalB: canonical)!
        }
        let early = build(0.25)   // k = 0.5 → pass B corners still outside
        // Pass A sits exactly on the canonical layout: corners 0, core 1.
        for i in 0..<4 { XCTAssertEqual(early.featherAlphaA[i], 0, accuracy: 1e-6) }
        XCTAssertEqual(early.featherAlphaA[4], 1, accuracy: 1e-6)
        // Pass B at k = 0.5 (corners lerped to 150/362) is outside the
        // canonical hull (200…312) → beyond the edge → ≈ 0.
        for i in 0..<4 { XCTAssertEqual(early.featherAlphaB[i], 0, accuracy: 1e-6) }
        XCTAssertEqual(early.featherAlphaB[4], 1, accuracy: 1e-6)
        // Same k at t = 0.75 → identical alphas: the reference hull (and so
        // the feather) is stable across the fade.
        let late = build(0.75)
        XCTAssertEqual(early.featherAlphaA, late.featherAlphaA)
        XCTAssertEqual(early.featherAlphaB, late.featherAlphaB)
    }

    // MARK: - Locked head (pinned canonical geometry)

    /// Locked-head canonical mode: positions are PINNED to the canonical
    /// targets for the entire fade (both passes) — the crossfade becomes a
    /// pure texture dissolve between two canonically-registered faces.
    /// UVs are unchanged; per-pass targets allow asymmetric registration.
    func testCanonicalLockGeometry() {
        let a = grid76()                       // offset 20
        let b = grid76(offset: 34)
        let canonical = grid76(offset: 27)
        let mesh = mesh76
        let size = CGSize(width: 512, height: 512)

        func build(_ t: Double) -> MorphMeshData {
            MorphMeshData(
                pointsA: a, pointsB: b, triangles: mesh.triangles,
                size: size, t: t, canonicalA: canonical, canonicalB: canonical)!
        }

        // Pinned: canonical geometry at EVERY t.
        for t in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let data = build(t)
            XCTAssertTrue(data.usesCanonicalTargets)
            for i in 0..<76 {
                let c = SIMD2<Float>(Float(canonical[i].x / 512), 1 - Float(canonical[i].y / 512))
                XCTAssertEqual(data.positionsA[i].x, c.x, accuracy: 1e-6)
                XCTAssertEqual(data.positionsA[i].y, c.y, accuracy: 1e-6)
                XCTAssertEqual(data.positionsB[i].x, c.x, accuracy: 1e-6)
                XCTAssertEqual(data.positionsB[i].y, c.y, accuracy: 1e-6)
            }
        }

        // Per-pass targets: canonicalA only → pass A canonical, pass B at
        // its own landmarks.
        let asym = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh.triangles,
            size: size, t: 0.5, canonicalA: canonical)!
        for i in 0..<76 {
            let c = SIMD2<Float>(Float(canonical[i].x / 512), 1 - Float(canonical[i].y / 512))
            XCTAssertEqual(asym.positionsA[i].x, c.x, accuracy: 1e-5)
            XCTAssertEqual(asym.positionsB[i].x, Float(b[i].x / 512), accuracy: 1e-5)
        }

        // No targets → linear morph (shared lerped geometry).
        let lin = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh.triangles,
            size: size, t: 0.5)!
        let linX = Float((a[0].x + b[0].x) / 2 / 512)
        let linY = 1 - Float((a[0].y + b[0].y) / 2 / 512)
        XCTAssertEqual(lin.positionsA[0].x, linX, accuracy: 1e-6)
        XCTAssertEqual(lin.positionsA[0].y, linY, accuracy: 1e-6)
        XCTAssertFalse(lin.usesCanonicalTargets)

        // UVs unchanged by canonical mode: identical to a linear build.
        XCTAssertEqual(build(0.25).uvA, lin.uvA)
        XCTAssertEqual(build(0.25).uvB, lin.uvB)
    }

    /// Canonical layout must be parallel to the landmark sets; canonical
    /// builds stay deterministic and Equatable; linear builds report
    /// symmetric geometry.
    func testCanonicalLockValidationAndDeterminism() {
        let a = grid76()
        let b = grid76(offset: 30)
        let canonical = grid76(offset: 27)
        let tris = mesh76.triangles
        let size = CGSize(width: 512, height: 512)

        // Count-mismatched canonical layout → nil.
        XCTAssertNil(MorphMeshData(
            pointsA: a, pointsB: b, triangles: tris, size: size, t: 0.5,
            canonicalA: Array(canonical.dropLast())))

        let first = MorphMeshData(
            pointsA: a, pointsB: b, triangles: tris, size: size, t: 0.4,
            canonicalA: canonical, canonicalB: canonical)
        let second = MorphMeshData(
            pointsA: a, pointsB: b, triangles: tris, size: size, t: 0.4,
            canonicalA: canonical, canonicalB: canonical)
        XCTAssertEqual(first, second)

        // Linear builds keep the shared-geometry contract.
        let linear = MorphMeshData(
            pointsA: a, pointsB: b, triangles: tris, size: size, t: 0.4)!
        XCTAssertFalse(linear.usesCanonicalTargets)
        XCTAssertEqual(linear.positionsA, linear.positionsB)
        XCTAssertEqual(linear.positionsA, linear.positions)
    }

    /// Split-pass payload: two interleaved regions (pass A then pass B),
    /// each with the documented 6-float layout and shared UVs.
    func testInterleavedVerticesSplitPayload() {
        let a = grid76()
        let b = grid76(offset: 30)
        let canonical = grid76(offset: 27)
        let data = MorphMeshData(
            pointsA: a, pointsB: b, triangles: mesh76.triangles,
            size: CGSize(width: 512, height: 512), t: 0.5, canonicalA: canonical, canonicalB: canonical)!
        let (payload, perRegion) = data.interleavedVerticesSplit()
        XCTAssertEqual(perRegion, 76 * 6)
        XCTAssertEqual(payload.count, 2 * perRegion)
        let off = perRegion
        for i in 0..<76 {
            // Region A → positionsA, region B → positionsB.
            XCTAssertEqual(payload[i * 6 + 0], data.positionsA[i].x, accuracy: 1e-7)
            XCTAssertEqual(payload[i * 6 + 1], data.positionsA[i].y, accuracy: 1e-7)
            XCTAssertEqual(payload[off + i * 6 + 0], data.positionsB[i].x, accuracy: 1e-7)
            XCTAssertEqual(payload[off + i * 6 + 1], data.positionsB[i].y, accuracy: 1e-7)
            // Both regions carry identical UVs.
            XCTAssertEqual(payload[i * 6 + 2], payload[off + i * 6 + 2], accuracy: 1e-7)
            XCTAssertEqual(payload[i * 6 + 5], payload[off + i * 6 + 5], accuracy: 1e-7)
        }
    }
}

/// Headless shader-compile guard: the mesh-warp shader is a runtime string —
/// this exact gap shipped a crash once (unpacked float2 attribute inputs).
/// Compiling it here turns any shader syntax/ABI error into a test failure.
extension MorphMeshTests {
    func testMeshShaderCompilesOnDevice() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("no Metal device")
        }
        let library = try device.makeLibrary(
            source: MeshWarpShader.meshShaderSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: "meshVertex"))
        XCTAssertNotNil(library.makeFunction(name: "meshFragment"))
    }
}

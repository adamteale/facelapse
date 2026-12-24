import XCTest
import CoreGraphics
@testable import FacelapseCore

final class FaceMorphTests: XCTestCase {
    private func pt(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x, y: y)
    }

    /// Total signed area of the triangulation must equal the polygon area —
    /// i.e. the triangles cover all points without overlap for convex sets.
    func testDelaunaySquarePlusCenter() {
        let pts = [pt(0, 0), pt(10, 0), pt(10, 10), pt(0, 10), pt(5, 5)]
        let tris = Delaunay.triangulate(pts)
        XCTAssertFalse(tris.isEmpty)
        // Convex hull area = 100; sum of triangle areas must equal it.
        let total = tris.reduce(0.0) { acc, t in
            let a = pts[t.a], b = pts[t.b], c = pts[t.c]
            return acc + abs((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)) / 2
        }
        XCTAssertEqual(total, 100.0, accuracy: 1e-6)
        // No triangle reuses an index.
        for t in tris {
            XCTAssertNotEqual(t.a, t.b); XCTAssertNotEqual(t.b, t.c); XCTAssertNotEqual(t.c, t.a)
        }
    }

    func testDelaunayDeterministic() {
        let pts = (0..<40).map {
            pt(Double(($0 * 37) % 100), Double(($0 * 61) % 100))
        }
        let a = Delaunay.triangulate(pts)
        let b = Delaunay.triangulate(pts)
        XCTAssertEqual(a, b, "triangulation must be deterministic")
    }

    func testDelaunayDegenerateInputs() {
        XCTAssertEqual(Delaunay.triangulate([]).count, 0)
        XCTAssertEqual(Delaunay.triangulate([pt(0, 0)]).count, 0)
        XCTAssertEqual(
            Delaunay.triangulate([pt(0, 0), pt(1, 1), pt(2, 2), pt(3, 3)]).count, 0,
            "fully collinear points have no valid triangulation")
    }

    func testCanonicalMeshShape() {
        let ref = (0..<76).map {
            pt(Double($0 % 8) * 10 + 5, Double($0 / 8) * 10 + 5)
        }
        let mesh = CanonicalFaceMesh.build(reference: ref)
        XCTAssertEqual(mesh.points.count, 76)
        XCTAssertFalse(mesh.triangles.isEmpty)
        // Every point appears in the triangulation (76 scattered points,
        // none collinear throughout).
        var covered = Set<Int>()
        for t in mesh.triangles { covered.formUnion(t) }
        XCTAssertEqual(covered.count, 76)
    }

    func testLandmarkExtractionOnRealCrop() throws {
        // Integration: confirm Vision returns the full 76-point topology on
        // a materialized crop. Skips when the cache has none (fresh machines).
        let pts = try RealCrops.firstReadable().points
        XCTAssertEqual(pts.count, 76, "Vision allPoints topology is fixed at 76")
        // Upright guard: mouth centroid below eye line (y-down space);
        // empirically verified allPoints layout (eyes 0-13, outerLips 26-39).
        let eyeY = (pts[0].y + pts[1].y + pts[7].y + pts[8].y) / 4
        let mouthY = (pts[26].y + pts[32].y + pts[38].y) / 3
        XCTAssertGreaterThan(mouthY, eyeY, "extracted face must be upright")
        // Mesh builds over real landmarks; every point participates.
        let mesh = FaceLandmarks.mesh(for: pts)
        XCTAssertGreaterThan(mesh.triangles.count, 60)
        var covered = Set<Int>()
        for t in mesh.triangles { covered.formUnion(t) }
        XCTAssertEqual(covered.count, 76, "triangulation must cover all landmarks")
    }
}

extension FaceMorphTests {
    func testPoseFrontalized() throws {
        // Build a symmetric 76-point face around midline x=100 at eye y=50.
        var pts = (0..<76).map { i -> CGPoint in
            let row = i / 8, col = Double(i % 8)
            return CGPoint(x: 100 + (col - 3.5) * 10, y: Double(row) * 10 + 5)
        }
        // Inner eye corners at indices 1 and 8 (verified layout).
        pts[1] = CGPoint(x: 95, y: 50)
        pts[8] = CGPoint(x: 105, y: 50)

        // Zero yaw = identity.
        XCTAssertEqual(
            FaceLandmarks.poseFrontalized(pts, yaw: 0).map { $0.x }, pts.map { $0.x })

        // 30° yaw: points expand about the midline by 1/cos(30°) ≈ 1.155.
        let out = FaceLandmarks.poseFrontalized(pts, yaw: 0.5236)
        let before30 = pts[0].x - 100   // outermost point offset from midline
        let after30 = out[0].x - 100
        XCTAssertEqual(after30 / before30, 1 / cos(0.5236), accuracy: 0.001)
        // Points ON the midline don't move; offset points move proportionally.
        let midlinePt = CGPoint(x: 100, y: 50)
        var withMidline = pts
        withMidline[20] = midlinePt
        XCTAssertEqual(FaceLandmarks.poseFrontalized(withMidline, yaw: 0.5236)[20].x,
                       100, accuracy: 0.001)
        XCTAssertEqual(out[1].x - 100, (pts[1].x - 100) / cos(0.5236), accuracy: 0.001)

        // Clamp: extreme yaw saturates at maxAbsYaw.
        let clamped = FaceLandmarks.poseFrontalized(pts, yaw: 1.2, maxAbsYaw: 0.35)
        let scaleClamped = (clamped[0].x - 100) / before30
        XCTAssertEqual(scaleClamped, 1 / cos(0.35), accuracy: 0.001)
        // Y unchanged (horizontal-only correction).
        XCTAssertEqual(out.map { $0.y }, pts.map { $0.y })
    }
}

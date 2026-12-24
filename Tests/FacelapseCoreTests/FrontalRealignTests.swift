import XCTest
@testable import FacelapseCore

/// realign-v2 plumbing: JSON contract with tools/mp_realign.py + adoption
/// decisions. The python side owns the gates; these tests pin the Swift
/// decoder and the ok/already-adopt, fail-fallback mapping.
final class FrontalRealignTests: XCTestCase {
    private let fixture = """
    {"n": 4, "ok": 2, "already": 1, "fail": 1,
     "model": "/tmp/face_landmarker.task", "size": 512.0,
     "results": [
       {"file": "/staging/0A1B2C3D-1111-2222-3333-444455556666.jpg--drv.jpg",
        "uuid": "0A1B2C3D-1111-2222-3333-444455556666", "status": "ok",
        "off_px": 57.3, "roll_deg": 0.4, "scale": 1.04},
       {"file": "/staging/1B2C3D4E-1111-2222-3333-444455556666.jpg--drv.jpg",
        "uuid": "1B2C3D4E-1111-2222-3333-444455556666", "status": "already",
        "off_px": 0.8, "roll_deg": 0.1},
       {"file": "/staging/2C3D4E5F-1111-2222-3333-444455556666.jpg--drv.jpg",
        "uuid": "2C3D4E5F-1111-2222-3333-444455556666", "status": "fail",
        "reason": "no-face"},
       {"file": "/staging/3D4E5F6A-1111-2222-3333-444455556666.jpg--drv.jpg",
        "uuid": "3D4E5F6A-1111-2222-3333-444455556666", "status": "fail",
        "reason": "roll", "off_px": 30.1, "roll_deg": 14.2}
     ]}
    """

    private func decode() throws -> FrontalRealign.Report {
        try JSONDecoder().decode(FrontalRealign.Report.self, from: Data(fixture.utf8))
    }

    func testDecodeCountsAndResults() throws {
        let report = try decode()
        XCTAssertEqual(report.n, 4)
        XCTAssertEqual(report.ok, 2)
        XCTAssertEqual(report.already, 1)
        XCTAssertEqual(report.fail, 1)
        XCTAssertEqual(report.results.count, 4)
        XCTAssertEqual(report.summary,
                       "mediapipe realign: 2 warped, 1 already aligned, 1 rejected (of 4)")
    }

    func testLookupByUUID() throws {
        // Harvest matches staged filenames by faceUUID; mp_realign emits the
        // uuid as the staged basename's first dot-component ("<uuid>.jpg--
        // <driving>.jpg" → "<uuid>") — the full UUID, no extension.
        let report = try decode()
        XCTAssertEqual(report.result(forUUID: "0A1B2C3D-1111-2222-3333-444455556666")?.status, "ok")
        XCTAssertEqual(report.result(forUUID: "2C3D4E5F-1111-2222-3333-444455556666")?.reason, "no-face")
        XCTAssertNil(report.result(forUUID: "FFFF"))  // missing
    }

    func testAdoptionDecisions() throws {
        let report = try decode()
        let byStatus = Dictionary(uniqueKeysWithValues:
            report.results.map { ($0.status + "-" + String($0.uuid.prefix(4)), $0) })
        // ok and already → adopt (aligned framing, trusted measurement).
        XCTAssertTrue(byStatus["ok-0A1B"]!.adoptable)
        XCTAssertTrue(byStatus["already-1B2C"]!.adoptable)
        // fail (any reason) → raw fallback — unmeasured/untrusted renders
        // must never enter the tier.
        XCTAssertFalse(byStatus["fail-2C3D"]!.adoptable)
        XCTAssertFalse(byStatus["fail-3D4E"]!.adoptable)
    }

    func testEmptyReportRoundTrip() throws {
        let report = FrontalRealign.Report(n: 0, ok: 0, already: 0, fail: 0, results: [])
        let data = try JSONEncoder().encode(report)
        let back = try JSONDecoder().decode(FrontalRealign.Report.self, from: data)
        XCTAssertEqual(back, report)
        XCTAssertEqual(back.summary, "mediapipe realign: 0 warped, 0 already aligned, 0 rejected (of 0)")
    }
}

extension FrontalRealignTests {
    func testDenseSidecarDecodeShape() throws {
        // tools/mp_realign.py --dense-root emits {"points": [[x,y]×468],
        // "source": "mediapipe-468"} — 478 minus the two iris sets.
        var points = (0..<468).map { [Double($0), Double($0) * 2] }
        let json = try JSONSerialization.data(withJSONObject: [
            "points": points, "source": "mediapipe-468",
        ])
        let sidecar = try JSONDecoder().decode(DenseLandmarkSidecar.self, from: json)
        XCTAssertEqual(sidecar.points.count, DenseLandmarkSidecar.expectedCount)
        XCTAssertEqual(sidecar.source, "mediapipe-468")
        // A wrong-count sidecar (e.g. untrimmed 478 with iris) must be
        // rejected by the consumer so layouts never mix.
        points.append([1, 2])
        let bad = try JSONSerialization.data(withJSONObject: ["points": points])
        let badSidecar = try JSONDecoder().decode(DenseLandmarkSidecar.self, from: bad)
        XCTAssertNotEqual(badSidecar.points.count, DenseLandmarkSidecar.expectedCount)
    }
}

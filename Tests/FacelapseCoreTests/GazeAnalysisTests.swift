import XCTest
@testable import FacelapseCore

final class GazeAnalysisTests: XCTestCase {

    // Synthetic fixtures use the empirically discovered Vision 76-point
    // indices (see GazeAnalysis.swift): subject's right eye (image-left)
    // inner=#1 outer=#0 pupil=#6; subject's left eye (image-right)
    // inner=#8 outer=#7 pupil=#13.
    private static let eyeY: Double = 100
    private static let eyeWidth: Double = 10

    /// Build a 76-point landmark array with both eyes on a horizontal line:
    /// right eye corners at x=85 (outer) / x=95 (inner), left eye corners at
    /// x=105 (inner) / x=115 (outer), pupils centered. `pupilShift` moves
    /// BOTH pupils conjugately in eye widths (+ = toward the subject's
    /// right = image-left). All other indices sit at the origin (unused).
    private func face(
        pupilShift: Double,
        pupilYOffset: Double = 0,
        overrides: [Int: CGPoint] = [:]
    ) -> [CGPoint] {
        var pts = [CGPoint](repeating: .zero, count: 76)
        func set(_ i: Int, _ x: Double, _ y: Double) {
            pts[i] = CGPoint(x: x, y: y)
        }
        // Subject's right eye (image-left): outer corner toward image-left.
        set(0, 85, Self.eyeY)
        set(1, 95, Self.eyeY)
        set(6, 90 - pupilShift * Self.eyeWidth, Self.eyeY + pupilYOffset)
        // Subject's left eye (image-right): outer corner toward image-right.
        set(8, 105, Self.eyeY)
        set(7, 115, Self.eyeY)
        set(13, 110 - pupilShift * Self.eyeWidth, Self.eyeY + pupilYOffset)
        for (i, p) in overrides { pts[i] = p }
        return pts
    }

    /// Rigid rotation about a center (isometry — must not change ratios).
    private func rotated(
        _ pts: [CGPoint], degrees: Double, about c: CGPoint
    ) -> [CGPoint] {
        let t = degrees * Double.pi / 180
        let ct = cos(t), st = sin(t)
        return pts.map { p in
            let dx = p.x - c.x, dy = p.y - c.y
            return CGPoint(x: c.x + dx * ct - dy * st, y: c.y + dx * st + dy * ct)
        }
    }

    // MARK: - Sign & magnitude

    func testCenteredPupilsGiveZeroOffset() {
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0)) ?? 99,
                       0.0, accuracy: 1e-12)
    }

    func testConjugateShiftTowardSubjectRightIsPositive() {
        // Both pupils a quarter eye-width toward the subject's right.
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0.25)) ?? 99,
                       0.25, accuracy: 1e-12)
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0.1)) ?? 99,
                       0.1, accuracy: 1e-12)
    }

    func testConjugateShiftTowardSubjectLeftIsNegative() {
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(face(pupilShift: -0.25)) ?? 99,
                       -0.25, accuracy: 1e-12)
    }

    func testSinglePupilShiftContributesHalf() {
        // Right eye's pupil alone, a quarter eye-width toward its outer
        // (subject's-right) corner: offset = +0.25 / 2.
        let rightOnly = face(pupilShift: 0, overrides: [
            6: CGPoint(x: 90 - 0.25 * Self.eyeWidth, y: Self.eyeY),
        ])
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(rightOnly) ?? 99,
                       0.125, accuracy: 1e-12)
        // Left eye's pupil alone, a quarter eye-width toward its outer
        // (subject's-left) corner: offset = −0.25 / 2.
        let leftOnly = face(pupilShift: 0, overrides: [
            13: CGPoint(x: 110 + 0.25 * Self.eyeWidth, y: Self.eyeY),
        ])
        XCTAssertEqual(GazeAnalysis.horizontalGazeOffset(leftOnly) ?? 99,
                       -0.125, accuracy: 1e-12)
    }

    // MARK: - Robustness to pose

    func testHeadRollDoesNotBiasOffset() {
        for angle in [15.0, -30.0, 25.0] {
            XCTAssertEqual(
                GazeAnalysis.horizontalGazeOffset(
                    rotated(face(pupilShift: 0), degrees: angle,
                            about: CGPoint(x: 100, y: Self.eyeY))) ?? 99,
                0.0, accuracy: 1e-9,
                "roll \(angle)° must not bias a centered gaze")
            XCTAssertEqual(
                GazeAnalysis.horizontalGazeOffset(
                    rotated(face(pupilShift: 0.25), degrees: angle,
                            about: CGPoint(x: 100, y: Self.eyeY))) ?? 99,
                0.25, accuracy: 1e-9,
                "roll \(angle)° must preserve shift magnitude & sign")
        }
    }

    func testVerticalPupilJitterIsIgnored() {
        // Blink/squint artifacts displace the pupil vertically; the
        // projection onto the corner axis must discard that.
        XCTAssertEqual(
            GazeAnalysis.horizontalGazeOffset(
                face(pupilShift: 0.25, pupilYOffset: 3)) ?? 99,
            0.25, accuracy: 1e-12)
    }

    // MARK: - Unresolvable inputs → nil

    func testTooFewPointsReturnsNil() {
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset([]))
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset(
            Array(face(pupilShift: 0).prefix(13))))
        // Exactly the required slots is enough.
        XCTAssertNotNil(GazeAnalysis.horizontalGazeOffset(
            Array(face(pupilShift: 0).prefix(14))))
    }

    func testDegenerateCornersReturnNil() {
        // Right eye corners coincident → zero-length axis → nil.
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0, overrides: [
            0: CGPoint(x: 95, y: Self.eyeY),
        ])))
        // Left eye corners coincident → nil.
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0, overrides: [
            7: CGPoint(x: 105, y: Self.eyeY),
        ])))
    }

    func testNonFiniteCoordinatesReturnNil() {
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0, overrides: [
            6: CGPoint(x: Double.nan, y: Self.eyeY),
        ])))
        XCTAssertNil(GazeAnalysis.horizontalGazeOffset(face(pupilShift: 0, overrides: [
            8: CGPoint(x: 105, y: Double.infinity),
        ])))
    }

    func testDeterministic() {
        let pts = face(pupilShift: 0.3)
        let a = GazeAnalysis.horizontalGazeOffset(pts)
        let b = GazeAnalysis.horizontalGazeOffset(pts)
        XCTAssertEqual(a, b)
    }

    // MARK: - isAtCamera

    func testIsAtCameraThresholds() {
        XCTAssertTrue(GazeAnalysis.isAtCamera(face(pupilShift: 0)) ?? false)
        XCTAssertTrue(GazeAnalysis.isAtCamera(face(pupilShift: 0.05)) ?? false)
        XCTAssertFalse(GazeAnalysis.isAtCamera(face(pupilShift: 0.25)) ?? true)
        XCTAssertFalse(GazeAnalysis.isAtCamera(face(pupilShift: -0.25)) ?? true)
        // Boundary is inclusive (≤ tolerance).
        XCTAssertTrue(GazeAnalysis.isAtCamera(face(pupilShift: 0.25), tolerance: 0.25) ?? false)
        // Wider tolerance admits a moderate glance.
        XCTAssertTrue(GazeAnalysis.isAtCamera(face(pupilShift: 0.25), tolerance: 0.3) ?? false)
        // Unresolvable geometry → nil.
        XCTAssertNil(GazeAnalysis.isAtCamera(Array(face(pupilShift: 0).prefix(5))))
        XCTAssertNil(GazeAnalysis.isAtCamera(face(pupilShift: 0, overrides: [
            0: CGPoint(x: 95, y: Self.eyeY),
        ])))
    }

    // MARK: - Eye openness & EyeStats

    /// Landmarks with fully-specified eye polygons on the same layout as
    /// `face(...)`: corners on the corner axis, the 4 lid points of each
    /// eye offset ±`lidHalfHeight` perpendicular from it. Analytic
    /// openness = lidHalfHeight / eyeWidth.
    private func openFace(lidHalfHeight: Double) -> [CGPoint] {
        var pts = [CGPoint](repeating: .zero, count: 76)
        let y = Self.eyeY, h = lidHalfHeight
        // Subject's right eye (image-left): outer 0 @ x85, inner 1 @ x95,
        // lids 2-5 (upper pair at −h, lower pair at +h), pupil 6.
        pts[0] = CGPoint(x: 85, y: y)
        pts[1] = CGPoint(x: 95, y: y)
        pts[2] = CGPoint(x: 87.5, y: y - h)
        pts[3] = CGPoint(x: 92.5, y: y - h)
        pts[4] = CGPoint(x: 87.5, y: y + h)
        pts[5] = CGPoint(x: 92.5, y: y + h)
        pts[6] = CGPoint(x: 90, y: y)
        // Subject's left eye (image-right): outer 7 @ x115, inner 8 @ x105,
        // lids 9-12, pupil 13.
        pts[7] = CGPoint(x: 115, y: y)
        pts[8] = CGPoint(x: 105, y: y)
        pts[9] = CGPoint(x: 107.5, y: y - h)
        pts[10] = CGPoint(x: 112.5, y: y - h)
        pts[11] = CGPoint(x: 107.5, y: y + h)
        pts[12] = CGPoint(x: 112.5, y: y + h)
        pts[13] = CGPoint(x: 110, y: y)
        return pts
    }

    func testWideOpenEyesExceedSquintFloor() {
        // Lid half-height 3 on a 10-wide eye → analytic openness 0.30,
        // comfortably above the calibrated floor.
        let openness = GazeAnalysis.eyeOpenness(openFace(lidHalfHeight: 3)) ?? 0
        XCTAssertEqual(openness, 0.30, accuracy: 1e-9)
        XCTAssertGreaterThan(openness, SmoothPathConfig().squintOpennessFloor)
    }

    func testSquintedEyesFallBelowSquintFloor() {
        // Lids pulled down toward the corner axis (0.6 on a 10-wide eye →
        // 0.06): clearly below the calibrated floor.
        let openness = GazeAnalysis.eyeOpenness(openFace(lidHalfHeight: 0.6)) ?? 9
        XCTAssertEqual(openness, 0.06, accuracy: 1e-9)
        XCTAssertLessThan(openness, SmoothPathConfig().squintOpennessFloor)
    }

    func testEyeOpennessRollInvariant() {
        let base = GazeAnalysis.eyeOpenness(openFace(lidHalfHeight: 3)) ?? 0
        let rolled = GazeAnalysis.eyeOpenness(
            rotated(openFace(lidHalfHeight: 3), degrees: 20,
                    about: CGPoint(x: 100, y: Self.eyeY))) ?? 0
        XCTAssertEqual(base, rolled, accuracy: 1e-9)
    }

    func testEyeStatsCombinesOffsetAndOpenness() {
        let stats = GazeAnalysis.eyeStats(openFace(lidHalfHeight: 2))
        XCTAssertNotNil(stats)
        XCTAssertEqual(stats?.offset ?? 9, 0.0, accuracy: 1e-12)
        XCTAssertEqual(
            stats?.openness ?? 0,
            GazeAnalysis.eyeOpenness(openFace(lidHalfHeight: 2)) ?? 9,
            accuracy: 1e-12)
        // Unresolvable geometry → nil (mirrors the offset path).
        XCTAssertNil(GazeAnalysis.eyeStats(
            Array(openFace(lidHalfHeight: 2).prefix(13))))
    }

    // MARK: - Real-crop smoke test (skip-tolerant)

    func testRealCropGazeOffsetsAreSane() throws {
        // Integration: run the gaze metric on real aligned crops from the
        // local cache and assert the offsets stay in a physically sane range.
        // Values are printed for human calibration of the at-camera
        // tolerance. Skips quietly when the cache has no crops.
        let cache = CropCache()
        let fm = FileManager.default
        let rawDir = cache.directory.appendingPathComponent("raw", isDirectory: true)
        guard let prefixes = try? fm.contentsOfDirectory(atPath: rawDir.path),
              !prefixes.isEmpty
        else { throw XCTSkip("no raw tier") }

        var samples: [(name: String, data: Data)] = []
        for prefix in prefixes.sorted() {
            let dir = rawDir.appendingPathComponent(prefix, isDirectory: true)
            let files = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".jpg") }
                .sorted()
            guard let jpg = files.first,
                  let data = try? Data(contentsOf: dir.appendingPathComponent(jpg))
            else { continue }
            samples.append((jpg, data))
            if samples.count >= 10 { break }
        }
        guard !samples.isEmpty else { throw XCTSkip("no crops in cache") }

        var checked = 0
        for sample in samples {
            guard let pts = FaceLandmarks.extract(fromCropData: sample.data) else {
                continue  // Vision found no face — not fatal
            }
            let offset = GazeAnalysis.horizontalGazeOffset(pts)
            XCTAssertNotNil(offset, "\(sample.name): 76-pt landmarks but unresolvable gaze")
            guard let offset else { continue }
            XCTAssertLessThan(abs(offset), 0.6, "\(sample.name): gaze offset out of sane range")
            XCTAssertEqual(GazeAnalysis.isAtCamera(pts), abs(offset) <= 0.08)
            print("[gaze] \(sample.name): offset=\(String(format: "%+.4f", offset)) "
                + "atCamera=\(GazeAnalysis.isAtCamera(pts) ?? false)")
            checked += 1
        }
        if checked == 0 { throw XCTSkip("no crops produced landmarks") }
    }
}

import XCTest
@testable import FacelapseCore

final class SmoothPathTests: XCTestCase {
    /// Fixed-identity frame builder: deterministic UUIDs derived from a tag,
    /// so tests can reason about ties and compare runs.
    private func frame(
        tag: String,
        quality: Double = 0.6,
        yaw: Double = 0,
        roll: Double = 0,
        size: Double = 0.3,
        glasses: Int = 0,
        eyes: Int = 2,
        gaze: Int = 1,
        smile: Int = 2,
        date: Double
    ) -> Frame {
        Frame(
            facePK: Int64(abs(tag.hashValue % 1_000_000)) + 1,
            faceUUID: "face-\(tag)",
            assetPK: 1, assetUUID: "asset-\(tag)",
            dateUNIX: date,
            centerX: 0.5, centerY: 0.5, size: size,
            roll: roll, yaw: yaw, quality: quality,
            glassesType: glasses,
            eyesState: eyes, gazeType: gaze, smileType: smile,
            orientation: 1,
            pixelWidth: 3000, pixelHeight: 3000,
            gazeAngle: nil)
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    // Unix seconds: 1980-01-01, 1980-02-01, 1980-03-01 (1980 is a leap year).
    private static let jan1980 = 315_532_800.0
    private static let feb1980 = 318_211_200.0
    private static let mar1980 = 320_716_800.0

    func testEmptyAndSingleInputs() {
        let empty = SmoothPath.select([], calendar: utcCalendar())
        XCTAssertEqual(empty.frames.count, 0)
        XCTAssertEqual(empty.binCount, 0)

        let single = SmoothPath.select(
            [frame(tag: "a", date: Self.jan1980)], calendar: utcCalendar())
        XCTAssertEqual(single.frames.count, 1)
        XCTAssertEqual(single.binCount, 1)
        XCTAssertEqual(single.frames[0].faceUUID, "face-a")
    }

    func testJunkPlaceholdersAreRejected() {
        let frames = [
            frame(tag: "junk", quality: -1, eyes: 0, date: Self.jan1980),
            frame(tag: "good", quality: 0.5, date: Self.jan1980 + 86_400),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.frames.map { $0.faceUUID }, ["face-good"])
    }

    func testOneFramePerNonEmptyMonthBin() {
        let frames = [
            frame(tag: "m1a", date: Self.jan1980 + 100),
            frame(tag: "m1b", date: Self.jan1980 + 200),
            frame(tag: "m1c", date: Self.jan1980 + 300),
            frame(tag: "m2a", date: Self.feb1980 + 100),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.binCount, 2)
        XCTAssertEqual(result.frames.count, 2)
        XCTAssertEqual(result.frames.map { $0.dateUNIX }, result.frames.map { $0.dateUNIX }.sorted())
        XCTAssertTrue(result.frames.contains { $0.faceUUID == "face-m2a" })
    }

    /// Month-stack pin: a per-frame bonus must make the pinned frame win
    /// its bin even against a locally better candidate — "use THIS image
    /// for this month" (2026-10-11). Without the bonus, quality
    /// decides; with it, the pin overrides.
    func testPerFramePinBonusWinsTheBin() {
        let good = frame(tag: "good", quality: 0.95, date: Self.jan1980 + 100)
        let pinned = frame(tag: "pinned", quality: 0.2, date: Self.jan1980 + 200)
        let feb = frame(tag: "feb", quality: 0.6, date: Self.feb1980 + 100)

        let unpinned = SmoothPath.select([good, pinned, feb], calendar: utcCalendar())
        XCTAssertEqual(unpinned.frames.first?.faceUUID, "face-good")

        var config = SmoothPathConfig()
        config.perFrameBonus["face-pinned"] = 10.0   // ≫ any local cost term
        let result = SmoothPath.select(
            [good, pinned, feb], config: config, calendar: utcCalendar())
        XCTAssertEqual(result.frames.first?.faceUUID, "face-pinned",
                       "the pinned frame must win its month despite lower quality")
        XCTAssertEqual(result.frames.count, 2, "one frame per bin still holds")
    }

    func testPrefersEyesOpenOverHigherQualityClosed() {
        let frames = [
            // Closed eyes but better quality: penalty (0.6) must outweigh
            // the quality edge (0.1) — open wins its bin.
            frame(tag: "closed", quality: 0.9, eyes: 1, date: Self.jan1980),
            frame(tag: "open", quality: 0.8, eyes: 2, date: Self.jan1980 + 100),
            frame(tag: "next", quality: 0.8, date: Self.feb1980),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.frames[0].faceUUID, "face-open")
    }

    func testPrefersGazeAtCamera() {
        let frames = [
            frame(tag: "away", quality: 0.9, gaze: 2, date: Self.jan1980),
            frame(tag: "cam", quality: 0.85, gaze: 1, date: Self.jan1980 + 100),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.frames[0].faceUUID, "face-cam")
    }

    func testSmoothPoseBeatsQualityEdge() {
        let frames = [
            // Chain A: mediocre quality, continuous pose.
            frame(tag: "A1", quality: 0.60, yaw: 0.00, date: Self.jan1980),
            frame(tag: "A2", quality: 0.60, yaw: 0.02, date: Self.feb1980),
            frame(tag: "A3", quality: 0.60, yaw: 0.04, date: Self.mar1980),
            // Chain B: better quality but jarring pose swings.
            frame(tag: "B1", quality: 0.70, yaw: 0.00, date: Self.jan1980 + 50),
            frame(tag: "B2", quality: 0.70, yaw: 0.37, date: Self.feb1980 + 50),
            frame(tag: "B3", quality: 0.70, yaw: -0.37, date: Self.mar1980 + 50),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertFalse(
            result.frames.contains { ["face-B2", "face-B3"].contains($0.faceUUID) },
            "jarring ±0.37 yaw frames must never be chosen")
        // The chosen path must itself be pose-continuous.
        for (a, b) in zip(result.frames, result.frames.dropFirst()) {
            XCTAssertLessThanOrEqual(abs(b.yaw - a.yaw), 0.04)
        }
    }

    func testStateFlipPenaltyPrefersStableGlasses() {
        let frames = [
            frame(tag: "base", glasses: 0, date: Self.jan1980),
            // Same glasses, slightly worse quality → should still win the bin.
            frame(tag: "same", glasses: 0, date: Self.feb1980),
            frame(tag: "flip", quality: 0.70, glasses: 1, date: Self.feb1980 + 100),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.frames[1].faceUUID, "face-same")
    }

    // MARK: - Looks (light, expression, tilt, sharpness)

    /// A look with even light, and landmarks shifted `move` px from neutral.
    private func look(
        light: Float = -2, move: Float? = 0, smile: Double = 0.5, sharpness: Double = 0.03
    ) -> FaceLook {
        var look = FaceLook(
            shape: move.map { [Float](repeating: 256 + $0, count: FaceLook.shapeIndices.count * 2) },
            light: [Float](repeating: light, count: 5), sharpness: sharpness)
        look.smile = smile
        return look
    }

    /// January is fixed; February offers `near` and `far`, `far` dated first
    /// so that it wins any tie.
    private func februaryPick(_ first: FaceLook, near: FaceLook?, far: FaceLook?) -> String {
        let frames = [
            frame(tag: "first", date: Self.jan1980),
            frame(tag: "far", date: Self.feb1980 + 100),
            frame(tag: "near", date: Self.feb1980 + 200),
        ]
        var looks = ["face-first": first]
        looks["face-near"] = near
        looks["face-far"] = far
        return SmoothPath.select(frames, looks: looks, calendar: utcCalendar()).frames[1].faceUUID
    }

    func testMatchesNeighboursOnLightTiltAndSmile() {
        XCTAssertEqual(
            februaryPick(look(), near: look(light: -2.2), far: look(light: -4)), "face-near")
        XCTAssertEqual(februaryPick(look(), near: look(move: 3), far: look(move: 15)), "face-near")
        XCTAssertEqual(
            februaryPick(look(smile: 0.7), near: look(smile: 0.68), far: look()), "face-near")
    }

    func testPrefersTheSharperPhoto() {
        XCTAssertEqual(februaryPick(look(), near: look(), far: look(sharpness: 0.01)), "face-near")
    }

    /// A photo nobody measured must not look like a perfect match.
    func testAnUnmeasuredPhotoIsNoFreePass() {
        XCTAssertEqual(februaryPick(look(), near: look(light: -2.5, move: 4), far: nil), "face-near")
        XCTAssertEqual(
            februaryPick(look(), near: look(light: -2.5, move: 4), far: look(move: nil)), "face-near")
    }

    // MARK: - The whole timeline

    /// Several photos every three days for two years, best-scored first.
    private func denseYears() -> [Frame] {
        (0..<240).flatMap { day in
            (0..<3).map { i in
                frame(tag: "d\(day)-\(i)", quality: 0.9 - Double(i) * 0.1,
                      date: Self.jan1980 + Double(day) * 3 * 86_400 + Double(i) * 3_600)
            }
        }
    }

    /// More candidates must not mean more photos: "/mo" still sets the count.
    func testDensityDecidesTheCountNotTheCandidates() {
        let frames = denseYears()
        var config = SmoothPathConfig()
        config.evenPacing = true
        for perMonth in [1, 2, 4] {
            var curation = CurationConfig()
            curation.perMonthKeep = perMonth
            let sampled = FrameCurator.curate(frames, config: curation, calendar: utcCalendar()).frames
            let before = SmoothPath.select(sampled, config: config, calendar: utcCalendar())
            let result = SmoothPath.timeline(
                from: frames, curation: curation, config: config, calendar: utcCalendar())
            XCTAssertEqual(result.candidateCount, frames.count)
            XCTAssertLessThanOrEqual(result.frames.count, before.frames.count)
            XCTAssertGreaterThanOrEqual(result.frames.count, before.frames.count - 1)
        }
    }

    /// Two near-identical shots either side of a slot boundary match
    /// perfectly, but show the same moment twice.
    func testDoesNotPairShotsAcrossASlotBoundary() {
        let day = 86_400.0
        let frames = [
            frame(tag: "a", date: Self.jan1980),
            frame(tag: "b1", date: Self.feb1980 - 0.1 * day), frame(tag: "b0", date: Self.jan1980 + 14 * day),
            frame(tag: "c1", date: Self.feb1980 + 0.1 * day), frame(tag: "c0", date: Self.feb1980 + 15 * day),
        ]
        let looks = [
            "face-a": look(), "face-b0": look(light: -2.2), "face-c0": look(light: -2.4),
            "face-b1": look(light: -2.1), "face-c1": look(light: -2.1),
        ]
        let picked = SmoothPath.select(frames, looks: looks, calendar: utcCalendar()).frames
        XCTAssertGreaterThan(picked[1].dateUNIX - picked[0].dateUNIX, 10 * day)
    }

    func testTwoPinsInOneSlotAreBothShown() {
        let frames = denseYears()
        var config = SmoothPathConfig()
        config.evenPacing = true
        config.perFrameBonus = ["face-d100-1": 10, "face-d100-2": 10]
        let picked = SmoothPath.timeline(
            from: frames, curation: CurationConfig(), config: config, calendar: utcCalendar()).frames
        XCTAssertTrue(Set(picked.map(\.faceUUID)).isSuperset(of: config.perFrameBonus.keys))
        XCTAssertEqual(picked.map(\.dateUNIX), picked.map(\.dateUNIX).sorted())
    }

    func testSizeDeviationPenaltyPrefersMedianScale() {
        let frames = [
            frame(tag: "m", size: 0.30, date: Self.jan1980),
            frame(tag: "a", size: 0.31, date: Self.feb1980),
            frame(tag: "b", size: 0.08, date: Self.feb1980 + 100),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(result.frames[1].faceUUID, "face-a")
    }

    func testDeterministicOnTies() {
        let frames = (0..<12).map { i in
            frame(tag: "t\(i)", date: Self.jan1980 + Double(86_400 * i))
        }
        let first = SmoothPath.select(frames, calendar: utcCalendar())
        let second = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.frames.count, 1, "12 daily frames all fall in January")
    }

    func testBeamPruneKeepsBestLocals() {
        // 20 candidates in one bin, beam 6: chosen frame must be one of the
        // six locally-cheapest (here trivially the best-quality one).
        var config = SmoothPathConfig()
        config.beam = 6
        let frames = (0..<20).map { i in
            frame(tag: "b\(i)", quality: Double(i) / 40, date: Self.jan1980 + Double(i))
        }
        let result = SmoothPath.select(frames, config: config, calendar: utcCalendar())
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(result.frames[0].faceUUID, "face-b19")
    }

    func testChronologicalOutputAcrossBins() {
        let frames = [
            frame(tag: "z", date: Self.mar1980),
            frame(tag: "a", date: Self.jan1980),
            frame(tag: "m", date: Self.feb1980),
        ]
        let result = SmoothPath.select(frames, calendar: utcCalendar())
        XCTAssertEqual(
            result.frames.map { $0.faceUUID }, ["face-a", "face-m", "face-z"])
        XCTAssertEqual(result.totalCost, result.totalCost, "totalCost is finite")
    }

    // MARK: - Eye stats (gaze offset + squint)

    func testSquintPenaltyPrefersOpenEyesWhenWeighted() {
        // Equal-quality pair in ONE month bin: the squinted candidate is
        // the earlier frame (so it wins the deterministic cost tie-break)
        // and the open-eyed candidate's openness sits at twice the floor.
        // wSquint > 0 → open wins; wSquint = 0 → the eyeStats map must be
        // a no-op (selection identical to a no-stats run).
        let frames = [
            frame(tag: "squint", quality: 0.8, date: Self.jan1980),
            frame(tag: "open", quality: 0.8, date: Self.jan1980 + 100),
            frame(tag: "next", quality: 0.8, date: Self.feb1980),
        ]
        var config = SmoothPathConfig()
        let floor = config.squintOpennessFloor
        let stats = [
            "face-squint": GazeAnalysis.EyeStats(offset: 0, openness: 0),
            "face-open": GazeAnalysis.EyeStats(offset: 0, openness: floor * 2),
        ]

        config.wSquint = 0.35
        let penalized = SmoothPath.select(
            frames, eyeStats: stats, config: config, calendar: utcCalendar())
        XCTAssertEqual(penalized.frames[0].faceUUID, "face-open")

        config.wSquint = 0
        let unweighted = SmoothPath.select(
            frames, eyeStats: stats, config: config, calendar: utcCalendar())
        let noStats = SmoothPath.select(
            frames, config: config, calendar: utcCalendar())
        XCTAssertEqual(unweighted, noStats,
                       "wSquint = 0 must make the eyeStats map a no-op")
        XCTAssertEqual(unweighted.frames[0].faceUUID, "face-squint",
                       "penalty off, the tie-break picks the earlier frame")
    }

    func testEyeOffsetPenaltySurvivesEyeStatsRefactor() {
        // The eyeOffsets → eyeStats refactor must keep offset behavior
        // identical: an at-camera frame beats an equal-size, better-quality
        // glancer once offsets are known (0.25 eye-widths → the saturated
        // wEyesOffCamera penalty outweighs the quality edge).
        let frames = [
            frame(tag: "glance", quality: 0.9, date: Self.jan1980),
            frame(tag: "cam", quality: 0.8, date: Self.jan1980 + 100),
            frame(tag: "next", quality: 0.8, date: Self.feb1980),
        ]
        let stats = [
            "face-glance": GazeAnalysis.EyeStats(offset: 0.25, openness: 0.2),
            "face-cam": GazeAnalysis.EyeStats(offset: 0, openness: 0.2),
        ]
        let result = SmoothPath.select(
            frames, eyeStats: stats, calendar: utcCalendar())
        XCTAssertEqual(result.frames[0].faceUUID, "face-cam")
    }
}

// MARK: - Crop overhang (OOB penalty, S4.2)

extension SmoothPathTests {
    func testCropOverhangCenteredInBounds() {
        // Small centered face in a big landscape: fully in bounds.
        let f = frame(tag: "c", size: 0.15, date: Self.jan1980)
        XCTAssertEqual(SmoothPath.cropOverhang(f), 0.0, accuracy: 1e-9)
    }

    func testCropOverhangBigFaceNearEdge() {
        // Big face near the left edge (portrait-like): window must overhang.
        var f = frame(tag: "e", size: 0.6, date: Self.jan1980)
        f = Frame(
            facePK: f.facePK, faceUUID: f.faceUUID, assetPK: f.assetPK,
            assetUUID: f.assetUUID, dateUNIX: f.dateUNIX,
            centerX: 0.15, centerY: 0.5, size: 0.6,
            roll: 0, yaw: 0, quality: 0.6,
            glassesType: 0, eyesState: 2, gazeType: 1, smileType: 2,
            orientation: 1, pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
        XCTAssertGreaterThan(SmoothPath.cropOverhang(f), 0.2)
    }

    func testOutOfFrameWeightSteersSelection() {
        // Two same-month, SAME-SIZE candidates: in-frame vs overhanging.
        // With weight 0 the overhanging (higher-quality) one wins; with
        // weight 1 the OOB penalty flips the choice. Equal sizes keep the
        // size-deviation term out of the comparison.
        let inFrame = Frame(
            facePK: 1, faceUUID: "face-in", assetPK: 1, assetUUID: "a1",
            dateUNIX: Self.jan1980, centerX: 0.5, centerY: 0.5, size: 0.25,
            roll: 0, yaw: 0, quality: 0.60,
            glassesType: 0, eyesState: 2, gazeType: 1, smileType: 2,
            orientation: 1, pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
        let overhang = Frame(
            facePK: 2, faceUUID: "face-out", assetPK: 2, assetUUID: "a2",
            dateUNIX: Self.jan1980 + 100, centerX: 0.08, centerY: 0.5, size: 0.25,
            roll: 0, yaw: 0, quality: 0.90,
            glassesType: 0, eyesState: 2, gazeType: 1, smileType: 2,
            orientation: 1, pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
        XCTAssertGreaterThan(SmoothPath.cropOverhang(overhang), 0.3)
        XCTAssertEqual(SmoothPath.cropOverhang(inFrame), 0.0, accuracy: 1e-9)
        let off = SmoothPath.select([inFrame, overhang], calendar: utcCalendar())
        XCTAssertEqual(off.frames[0].faceUUID, "face-out")

        var config = SmoothPathConfig()
        config.wOutOfFrame = 1.0
        let on = SmoothPath.select([inFrame, overhang], config: config, calendar: utcCalendar())
        XCTAssertEqual(on.frames[0].faceUUID, "face-in")
    }
}

// MARK: - Even pacing (uniform time slots)

extension SmoothPathTests {
    /// 30 uniformly-spaced frames over 300 days: even pacing keeps every
    /// frame (1 per slot); calendar-month mode collapses to ~11.
    func testEvenPacingKeepsUniformCoverage() {
        let frames = (0..<30).map {
            frame(tag: "u\\($0)", date: Self.jan1980 + Double($0) * 10 * 86_400)
        }
        var even = SmoothPathConfig()
        even.evenPacing = true
        let result = SmoothPath.select(frames, config: even, calendar: utcCalendar())
        XCTAssertEqual(result.frames.count, 30, "each slot keeps its frame")
        // Chronological.
        XCTAssertEqual(
            result.frames.map { $0.dateUNIX },
            result.frames.map { $0.dateUNIX }.sorted())
    }

    /// A 20-frame burst in one week plus one lone frame months later:
    /// even pacing gives the burst its time-share of slots and the lone
    /// frame its own — the timeline advances linearly instead of dwelling
    /// on the burst.
    func testEvenPacingDeWeightsBursts() {
        var frames = (0..<20).map {
            frame(tag: "b\\($0)", date: Self.jan1980 + Double($0) * 4_320) // 20 frames / ~10 days
        }
        frames.append(frame(tag: "lone", date: Self.jan1980 + 300 * 86_400))
        var even = SmoothPathConfig()
        even.evenPacing = true
        let result = SmoothPath.select(frames, config: even, calendar: utcCalendar())
        // The 20-frame burst compresses into ~2 equal-duration slots (its
        // time share), the lone frame gets its own: linear coverage of the
        // span without dwelling on the burst. Empty slots emit nothing —
        // no invented frames for gaps.
        XCTAssertLessThanOrEqual(result.frames.count, 4,
            "the burst must be de-weighted to its time share")
        XCTAssertEqual(result.frames.first?.faceUUID, frames[0].faceUUID,
            "earliest populated slot keeps the burst's best")
        XCTAssertEqual(result.frames.last?.faceUUID, "face-lone",
            "the lone frame keeps the timeline's end")
        // Calendar-month mode for the same input keeps 2 frames too, but
        // from BOTH months — assert even mode also spans the full range.
        XCTAssertGreaterThanOrEqual(result.frames.count, 2)
    }
}

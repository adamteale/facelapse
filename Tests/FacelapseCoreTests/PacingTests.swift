import XCTest
@testable import FacelapseCore

final class PacingTests: XCTestCase {
    private func frames(_ days: [Double]) -> [Frame] {
        days.enumerated().map { i, day in
            Frame(facePK: 0, faceUUID: "F\(i)", assetPK: 0, assetUUID: "",
                  dateUNIX: 1.6e9 + day * 86_400, centerX: 0, centerY: 0, size: 0,
                  roll: 0, yaw: 0, quality: 0, glassesType: 0, eyesState: 0,
                  gazeType: 0, smileType: 0, orientation: 1,
                  pixelWidth: 0, pixelHeight: 0, gazeAngle: nil)
        }
    }

    /// The old sliders shortened the fade as playback slowed, until slow
    /// timelines were hard cuts.
    func testSlowingDownLengthensTheMorphs() {
        var pacing = Pacing()
        for speed in [12.0, 6, 3, 1] {
            pacing.setSpeed(speed)
            XCTAssertEqual(pacing.fadeSeconds, 1 / speed, accuracy: 1e-9)
            XCTAssertEqual(TemporalBlend.halfWidth(
                fadeFrames: pacing.fadeFrames, contentFPS: speed), 1, accuracy: 1e-9)
        }
    }

    func testChosenLengthSurvivesPhotosComingAndGoing() {
        var pacing = Pacing()
        pacing.setDuration(20, count: 101)
        XCTAssertEqual(pacing.photosPerSecond, 5, accuracy: 1e-9)
        pacing.refit(count: 61)
        XCTAssertEqual(pacing.photosPerSecond, 3, accuracy: 1e-9)
        XCTAssertEqual(pacing.duration(count: 61), 20, accuracy: 1e-9)
        pacing.refit(count: 0)   // switching person empties the timeline first
        XCTAssertEqual(pacing.photosPerSecond, 3, accuracy: 1e-9)
    }

    func testChosenSpeedSurvivesPhotosComingAndGoing() {
        var pacing = Pacing()
        pacing.setDuration(20, count: 101)
        pacing.setSpeed(3)
        pacing.refit(count: 500)
        XCTAssertEqual(pacing.photosPerSecond, 3)
    }

    func testOldTemposSlowDownButKeepTheirBlend() {
        // Two real files: 12.2 photos/s, and 6.4.
        let fast = Pacing(legacySpeed: 73.0 / 6, legacyFadeFrames: 73.0 / 12)
        XCTAssertEqual(fast.photosPerSecond, 4)
        XCTAssertEqual(fast.fade, 1.2336, accuracy: 1e-3)
        XCTAssertNil(fast.targetDuration)
        XCTAssertEqual(Pacing(legacySpeed: 6.4, legacyFadeFrames: 8).fade, 0.8533, accuracy: 1e-3)
        XCTAssertEqual(Pacing(legacySpeed: 2, legacyFadeFrames: 30).photosPerSecond, 2,
                       "already slow enough")
        XCTAssertEqual(Pacing(legacySpeed: nil, legacyFadeFrames: nil), Pacing())
    }

    func testLimits() {
        var pacing = Pacing()
        pacing.setSpeed(0)
        XCTAssertEqual(pacing.photosPerSecond, 1)
        pacing.setDuration(1, count: 1000)
        XCTAssertEqual(pacing.photosPerSecond, 30)
        pacing.setFade(9)
        XCTAssertEqual(pacing.fade, 1.8)
    }

    /// Every photo gets a quarter second of video at the player's 60 fps.
    func testDefaultExportGivesEachPhotoFifteenVideoFrames() {
        var shown: [Int: Int] = [:]
        for i in 0..<150 {
            shown[TimelapseExporter.temporalMix(i, frames: 11, options: .init()).index, default: 0] += 1
        }
        for photo in 1..<10 { XCTAssertEqual(shown[photo] ?? 0, 15, accuracy: 1) }
    }

    /// The label used to add part of the NEXT gap to the incoming photo's
    /// date: after a long gap it ran months ahead, then fell back.
    func testDateLabelShowsEachPhotosOwnMonthAndNeverGoesBack() {
        let photos = frames([0, 10, 400, 410, 900])
        let options = TimelapseExporter.Options(birthUNIX: 1.6e9 - 3 * 365.2425 * 86_400)
        var seen: [String] = []
        for i in 0...60 {
            let label = TimelapseExporter.dateLabel(i, frames: photos, options: options)
            if seen.last != label { seen.append(label) }
        }
        // 13 Sep 2020 + 0/10, 400/410 and 900 days; mid-month in any time zone.
        XCTAssertEqual(seen, ["September 2020 · Age 3", "October 2021 · Age 4", "March 2023 · Age 5"])
    }
}

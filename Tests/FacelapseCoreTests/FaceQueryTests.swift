import XCTest
@testable import FacelapseCore

final class FaceQueryTests: XCTestCase {
    private func frame(
        quality: Double = 0.6,
        yaw: Double = 0,
        roll: Double = 0,
        size: Double = 0.3,
        assetDim: Int = 3000,
        date: Double,
        glasses: Int = 0
    ) -> Frame {
        Frame(
            facePK: .random(in: 1...1_000_000),
            faceUUID: UUID().uuidString,
            assetPK: .random(in: 1...1_000_000),
            assetUUID: UUID().uuidString,
            dateUNIX: date,
            centerX: 0.5, centerY: 0.5, size: size,
            roll: roll, yaw: yaw, quality: quality,
            glassesType: glasses,
            eyesState: 2, gazeType: 1, smileType: 2,
            orientation: 1,
            pixelWidth: assetDim, pixelHeight: assetDim,
            gazeAngle: nil)
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    // Unix seconds: 1980-01-01.
    private static let jan1980 = 315_532_800.0

    func testHardFiltersWithReasons() {
        let base = Self.jan1980 + 1
        let input = [
            frame(quality: 0.2, date: base),        // lowQuality
            frame(yaw: 0.9, date: base + 100),      // yaw
            frame(roll: -0.8, date: base + 200),    // roll
            frame(size: 0.03, date: base + 300),    // smallFace
            frame(assetDim: 800, date: base + 400), // smallAsset
            frame(date: base + 500),                // survives
        ]
        let result = FrameCurator.curate(input, calendar: utcCalendar())
        XCTAssertEqual(result.stats.afterQuality, 1)
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(result.stats.rejectedCounts[.lowQuality], 1)
        XCTAssertEqual(result.stats.rejectedCounts[.yaw], 1)
        XCTAssertEqual(result.stats.rejectedCounts[.roll], 1)
        XCTAssertEqual(result.stats.rejectedCounts[.smallFace], 1)
        XCTAssertEqual(result.stats.rejectedCounts[.smallAsset], 1)
        XCTAssertEqual(result.rejected.count, 5)
    }

    func testBurstDedupeKeepsBestQuality() {
        let base = Self.jan1980 + 10
        let burst = [
            frame(quality: 0.5, date: base),        // in burst with next
            frame(quality: 0.9, date: base + 2.0),  // best in burst → keep
            frame(quality: 0.46, date: base + 60),  // outside window → keep
        ]
        let result = FrameCurator.curate(
            burst,
            config: { var c = CurationConfig(); c.perMonthKeep = 0; return c }())
        XCTAssertEqual(result.stats.afterBurstDedupe, 2)
        XCTAssertEqual(
            result.frames.first?.facePK,
            burst[1].facePK,
            "burst survivor should be the highest-quality frame")
        XCTAssertEqual(result.stats.rejectedCounts[.burstDuplicate], 1)
    }

    func testDensitySamplingTwoPerMonth() {
        let calendar = utcCalendar()
        let jan = Self.jan1980
        func monthAfter(_ unix: Double) -> Double {
            var comps = calendar.dateComponents(
                [Calendar.Component.year, Calendar.Component.month], from: Date(timeIntervalSince1970: unix))
            comps.month! += 1
            return calendar.date(from: comps)!.timeIntervalSince1970
        }
        let febStart = monthAfter(jan)
        var config = CurationConfig()
        config.perMonthKeep = 1

        let input = [
            frame(quality: 0.50, date: jan + 100),
            frame(quality: 0.95, date: jan + 200), // jan winner
            frame(quality: 0.70, date: jan + 300),
            frame(quality: 0.60, date: febStart + 100),
            frame(quality: 0.55, date: febStart + 200),
        ]
        let result = FrameCurator.curate(input, config: config, calendar: calendar)
        XCTAssertEqual(result.stats.finalCount, 2)
        XCTAssertEqual(result.frames.map { $0.quality }, [0.95, 0.60])
        for entry in result.frames {
            XCTAssertNotEqual(
                result.rejected[entry], .densitySampledOut,
                "kept frame must not itself be marked density-rejected")
        }
        XCTAssertEqual(result.stats.rejectedCounts[.densitySampledOut], 3)
    }

    func testOutputIsChronological() {
        let jan = Self.jan1980
        let frames = (0..<30).map { frame(quality: Double($0) / 100, date: jan + Double(86_400 * $0)) }
        var config = CurationConfig()
        config.perMonthKeep = 3
        let result = FrameCurator.curate(frames, config: config, calendar: utcCalendar())
        XCTAssertEqual(result.frames.map { $0.dateUNIX }, result.frames.map { $0.dateUNIX }.sorted())
        XCTAssertEqual(result.stats.firstDateUNIX, result.frames.first?.dateUNIX)
        XCTAssertEqual(result.stats.lastDateUNIX, result.frames.last?.dateUNIX)
    }
}
extension FaceQueryTests {
    func testDateRangeFilter() {
        let base = Self.jan1980
        let frames = [
            frame(quality: 0.6, date: base),                    // Jan
            frame(quality: 0.6, date: base + 86_400 * 30),      // ~Jan 31
            frame(quality: 0.6, date: base + 86_400 * 45),      // ~Feb 15
            frame(quality: 0.6, date: base + 86_400 * 400),     // 1981
        ]
        // Unbounded = identity.
        XCTAssertEqual(FrameCurator.filterByDate(frames, from: nil, to: nil).count, 4)
        // Inclusive bounds.
        XCTAssertEqual(
            FrameCurator.filterByDate(frames, from: base, to: base + 86_400 * 30).count, 2)
        // One-sided.
        XCTAssertEqual(FrameCurator.filterByDate(frames, from: nil, to: base + 1).count, 1)
        XCTAssertEqual(FrameCurator.filterByDate(frames, from: base + 86_400 * 31, to: nil).count, 2)
        // Order-independent.
        XCTAssertEqual(FrameCurator.filterByDate(frames.reversed(), from: base, to: base).count, 1)
    }
    func testExcludingGlassesTypes() {
        let base = Self.jan1980
        func glassesFrame(_ value: Int, _ date: Double) -> Frame {
            frame(quality: 0.6, date: date, glasses: value)
        }
        let frames = [
            glassesFrame(0, base),
            glassesFrame(2, base + 10),
            glassesFrame(3, base + 20),
            glassesFrame(2, base + 30),
        ]
        XCTAssertEqual(FrameCurator.excludingGlassesTypes(frames, values: []).count, 4)
        XCTAssertEqual(
            FrameCurator.excludingGlassesTypes(frames, values: [2]).count, 2,
            "sunglasses faces hard-excluded")
        XCTAssertEqual(
            FrameCurator.excludingGlassesTypes(frames, values: [1, 2]).count, 2)
    }
}

extension FaceQueryTests {
    func testPersonAgeLabels() {
        let birth = Self.jan1980
        // Unborn → nil.
        XCTAssertNil(PersonAge.label(birthday: birth, date: birth - 1))
        // Day of birth → 0y 0m.
        XCTAssertEqual(PersonAge.label(birthday: birth, date: birth), "0y 0m")
        // 7 months old.
        XCTAssertEqual(
            PersonAge.label(birthday: birth, date: birth + 7 * PersonAge.monthSeconds),
            "0y 7m")
        // ~2 years → plain years.
        XCTAssertEqual(
            PersonAge.label(birthday: birth, date: birth + 2.05 * PersonAge.yearSeconds),
            "2")
        // 14 years.
        let y14 = PersonAge.years(birthday: birth, date: birth + 14.4 * PersonAge.yearSeconds)
        XCTAssertEqual(y14, 14)
    }
}

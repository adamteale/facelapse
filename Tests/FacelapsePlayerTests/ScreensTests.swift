import FacelapseCore
import XCTest
@testable import facelapse_player

/// What the Photos screen lists and how the player words things.
final class ScreensTests: XCTestCase {
    private func row(_ id: String, _ date: String = "2016-01-01", _ status: String = "ok") -> MaterializeRow {
        MaterializeRow(faceUUID: id, assetUUID: "", dateLabel: date, status: status, fraction: 1, error: nil)
    }

    func testPhotoFilters() {
        let rows = [row("plays"), row("out"), row("spare"),
                    row("bad", "2016-01-01", "failed"), row("cloud", "2016-01-01", "inCloud"),
                    row("next", "2016-01-01", "waiting")]
        func shown(_ filter: PhotoFilter) -> [String] {
            rows.filter { filter.includes($0, timeline: ["plays"], leftOut: ["out"]) }.map(\.faceUUID)
        }
        XCTAssertEqual(shown(.all).count, 6)
        XCTAssertEqual(shown(.timeline), ["plays"])
        XCTAssertEqual(shown(.leftOut), ["out"])
        XCTAssertEqual(shown(.problems), ["bad", "cloud"])
    }

    func testPhotosAreGroupedByYearInOrder() {
        let groups = PhotoGrid.byYear([
            row("a", "2014-05-28"), row("b", "2014-12-31"), row("c", "2016-01-01")])
        XCTAssertEqual(groups.map(\.year), ["2014", "2016"])
        XCTAssertEqual(groups.map { $0.rows.map(\.faceUUID) }, [["a", "b"], ["c"]])
        XCTAssertTrue(PhotoGrid.byYear([]).isEmpty)
    }

    func testWording() {
        XCTAssertEqual(PlayerText.length(36.5), "36.5 s")
        XCTAssertEqual(PlayerText.length(125), "2:05")
        XCTAssertEqual(PlayerText.clock(59.6), "1:00")
        XCTAssertEqual(PlayerText.version("frontal"), "Straightened")
        XCTAssertEqual(PlayerText.version("relit-window"), "Relit, window")
    }

    // MARK: - Exports

    func testEachShapeHasItsOwnFile() {
        XCTAssertEqual(ExportButton.fileName(person: "Ana", shape: .square), "facelapse-Ana.mov")
        XCTAssertEqual(
            Set(ExportShape.allCases.map { ExportButton.fileName(person: "Ana", shape: $0) }).count,
            ExportShape.allCases.count)
        for format in ExportButton.formats + ExportButton.otherSquares {
            let size = format.shape.size(width: format.width)
            XCTAssertTrue(format.label.hasSuffix("\(size.width) × \(size.height)"), format.label)
        }
    }

    // MARK: - Choosing a light

    private func sample(_ i: Int, _ lights: Set<String> = []) -> LightSample {
        LightSample(uuid: "\(i)", date: Double(i), plain: "raw", lights: lights)
    }

    func testLightSamplesSpanTheTimeline() {
        let photos = (0..<60).map { sample($0) }
        let first = LightSample.pick(from: photos, count: 6, round: 0)
        XCTAssertEqual(first.map { Int($0.date) / 10 }, Array(0..<6))
        let next = LightSample.pick(from: photos, count: 6, round: 1)
        XCTAssertEqual(next.map { Int($0.date) / 10 }, Array(0..<6))
        XCTAssertTrue(Set(first.map(\.uuid)).isDisjoint(with: next.map(\.uuid)))
        XCTAssertEqual(LightSample.pick(from: Array(photos.prefix(2)), count: 6, round: 9).count, 2)
        XCTAssertEqual(LightSample.pick(from: [], count: 6, round: 0), [])
    }

    func testTheLightOnShowIsRelitFirst() {
        var greyscale = sample(2)
        greyscale.unlit = ["golden"]
        let wanted = LightSample.wanted(
            [sample(0, ["golden", "shade"]), sample(1, ["shade"]), greyscale], light: "golden")
        XCTAssertEqual(wanted.map { "\($0.uuid) \($0.light)" }, [
            "1 golden", "0 window", "1 window", "2 window", "2 shade",
            "0 softbox", "1 softbox", "2 softbox"])
        XCTAssertEqual(LightSample.wanted([sample(0, Set(Lights.all))], light: nil), [])
    }

    func testLightSamplesPreferPhotosMadeInEveryLight() {
        let photos = (0..<20).map { sample($0, $0 % 10 == 7 ? ["window", "shade"] : ["window"]) }
        for round in 0..<3 {
            XCTAssertEqual(
                LightSample.pick(from: photos, count: 2, round: round).map(\.uuid), ["7", "17"])
        }
    }
}

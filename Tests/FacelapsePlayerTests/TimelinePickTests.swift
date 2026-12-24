import FacelapseTestSupport
import XCTest
@testable import FacelapseCore
@testable import facelapse_player

/// Which photos the timeline ends up showing, through the app model.
final class TimelinePickTests: XCTestCase {
    private var sandbox: SandboxCache!
    private var model: AppModel!

    override func setUp() {
        sandbox = SandboxCache("picks")
        model = AppModel(cache: sandbox.cache)
        model.launchRelitBake = { _, _, _ in }
    }

    override func tearDown() { sandbox.remove() }

    private static let jan = 1_262_304_000.0   // 2010-01-01
    private static let month = 30.44 * 86_400

    private func photo(_ id: String, month: Int, day: Double = 10, quality: Double) -> Frame {
        Frame(facePK: Int64(abs(id.hashValue % 100_000)), faceUUID: id, assetPK: 0, assetUUID: "",
              dateUNIX: Self.jan + Double(month) * Self.month + day * 86_400,
              centerX: 0.5, centerY: 0.5, size: 0.3, roll: 0, yaw: 0, quality: quality,
              glassesType: 0, eyesState: 2, gazeType: 1, smileType: 0, orientation: 1,
              pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
    }

    private func open(_ photos: [Frame], brightness: [String: Double] = [:]) throws {
        for p in photos {
            let v = brightness[p.faceUUID, default: 0.5]
            try sandbox.write(TestCrops.jpeg((v, v, v)), faceUUID: p.faceUUID, tier: "raw")
        }
        model.filters.preferEyeContact = false
        model.bindForTesting(personPK: 1, frames: photos)
        model.refreshPlaylistFromCache()
    }

    /// The third-best-scored photo of a month is the one that matches its
    /// neighbours' light. It used to be dropped before matching started.
    func testEveryUsablePhotoIsConsidered() throws {
        var photos: [Frame] = [], light: [String: Double] = [:]
        for m in 0..<4 {
            // A and B swing between dark and bright months; C stays the same.
            for (id, quality, v) in [("A", 0.66, m % 2 == 0 ? 0.05 : 1.0),
                                     ("B", 0.65, m % 2 == 0 ? 0.06 : 0.98), ("C", 0.60, 0.5)] {
                photos.append(photo("\(id)\(m)", month: m, quality: quality))
                light["\(id)\(m)"] = v
            }
        }
        model.filters.evenPacing = false
        try open(photos, brightness: light)
        XCTAssertEqual(model.playlist.map(\.faceUUID), ["C0", "C1", "C2", "C3"])
    }

    /// The month stack offers every photo of the month to pin.
    func testAnyPhotoOfTheMonthCanBePinned() throws {
        let photos = [photo("A0", month: 0, quality: 0.9), photo("A1", month: 0, day: 11, quality: 0.9),
                      photo("A2", month: 0, day: 12, quality: 0.4),   // below the quality slider
                      photo("A3", month: 1, quality: 0.9), photo("A4", month: 2, quality: 0.9)]
        for even in [false, true] {
            model.filters.evenPacing = even
            try open(photos)
            XCTAssertFalse(model.playlist.contains { $0.faceUUID == "A2" })
            model.togglePin("A2")
            XCTAssertTrue(model.playlist.contains { $0.faceUUID == "A2" }, "even pacing \(even)")
            model.togglePin("A2")
        }
    }
}

import FacelapseTestSupport
import XCTest
@testable import FacelapseCore

final class FacePointsTests: XCTestCase {
    private var sandbox: SandboxCache!
    private let white = (r: 1.0, g: 1.0, b: 1.0)

    override func setUp() { sandbox = SandboxCache("points") }
    override func tearDown() { sandbox.remove() }

    func testEveryVersionOfAPhotoHasItsOwn() throws {
        let raw = try sandbox.write(TestCrops.jpeg(white), faceUUID: "F", tier: "raw")
        let straightened = try sandbox.write(TestCrops.jpeg(white), faceUUID: "F", tier: "frontal")
        try sandbox.writeFacePoints(of: raw, centerX: 216)
        try sandbox.writeFacePoints(of: straightened, centerX: 296)
        let a = try XCTUnwrap(sandbox.cache.facePoints(of: raw))
        let b = try XCTUnwrap(sandbox.cache.facePoints(of: straightened))
        XCTAssertEqual(b[0].x - a[0].x, 80, accuracy: 0.01)
    }

    /// Points found before a crop was replaced are of the old picture. Here
    /// the new one has no face, so there are none.
    func testAReplacedCropIsReadAgain() throws {
        let raw = try sandbox.write(TestCrops.jpeg(white), faceUUID: "F", tier: "raw")
        try sandbox.writeFacePoints(of: raw, centerX: 216)
        XCTAssertNotNil(sandbox.cache.facePoints(of: raw))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: raw.path)
        XCTAssertNil(sandbox.cache.facePoints(of: raw))
    }
}

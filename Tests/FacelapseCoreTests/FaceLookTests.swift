import CoreGraphics
import FacelapseTestSupport
import XCTest
@testable import FacelapseCore

final class FaceLookTests: XCTestCase {
    private typealias Color = (r: Double, g: Double, b: Double)
    private let gray: Color = (0.5, 0.5, 0.5)

    private func look(_ crop: Data, dense: [CGPoint]? = nil) throws -> FaceLook {
        try XCTUnwrap(FaceLook(cropData: crop, dense: dense))
    }

    func testLightIsMeasuredInStopsWhereItFalls() throws {
        let dim = try look(TestCrops.jpeg(gray)), bright = try look(TestCrops.jpeg((0.8, 0.8, 0.8)))
        for (a, b) in zip(dim.light, bright.light) { XCTAssertEqual(b - a, 1.5, accuracy: 0.1) }
        // A bright patch over the image-left cheek only. The square is
        // centred vertically, so make it tall enough to reach.
        let side = try look(TestCrops.jpeg(gray, square: (1, 1, 1), squareX: 150, squareHalf: 70))
        XCTAssertGreaterThan(side.light[1], side.light[2] + 1)
        XCTAssertEqual(side.light[2], dim.light[2], accuracy: 0.05)
    }

    /// Relit crops are 1024 px; the numbers must not depend on it.
    func testCropSizeDoesNotMatter() throws {
        let small = try look(TestCrops.jpeg(gray, square: (1, 1, 1), squareX: 180, squareHalf: 60))
        let large = try look(TestCrops.jpeg(
            gray, square: (1, 1, 1), squareX: 180, squareHalf: 60, pixels: 1024))
        for (a, b) in zip(small.light, large.light) { XCTAssertEqual(a, b, accuracy: 0.05) }
    }

    func testDetailRaisesSharpness() throws {
        let flat = try look(TestCrops.jpeg(gray))
        let edges = try look(TestCrops.jpeg(gray, square: (0.9, 0.9, 0.9), squareHalf: 40))
        XCTAssertLessThan(flat.sharpness, 0.01)
        XCTAssertGreaterThan(edges.sharpness, flat.sharpness * 3)
    }

    /// 468 points with the ones the look reads placed like a face.
    private func face(mouth: Double = 60, eyeHeight: Double = 12, noseX: Double = 256) -> [CGPoint] {
        var p = [CGPoint](repeating: CGPoint(x: 256, y: 300), count: 468)
        for (i, x, y) in [
            (33, 180, 230), (133, 214, 230), (362, 298, 230), (263, 332, 230),
            (159, 197, 230 - eyeHeight / 2), (145, 197, 230 + eyeHeight / 2),
            (386, 315, 230 - eyeHeight / 2), (374, 315, 230 + eyeHeight / 2),
            (1, noseX, 288), (152, 256, 400), (234, 130, 250), (454, 382, 250),
            (61, 256 - mouth / 2, 345), (291, 256 + mouth / 2, 345),
        ] as [(Int, Double, Double)] { p[i] = CGPoint(x: x, y: y) }
        return p
    }

    func testExpressionAndTurnComeFromTheLandmarks() throws {
        let crop = try TestCrops.jpeg(gray)
        let neutral = try look(crop, dense: face())
        XCTAssertEqual(neutral.yaw, 0, accuracy: 0.5)
        XCTAssertEqual(neutral.shape?.count, FaceLook.shapeIndices.count * 2)
        XCTAssertGreaterThan(try look(crop, dense: face(mouth: 95)).smile, neutral.smile + 0.15)
        XCTAssertLessThan(try look(crop, dense: face(eyeHeight: 3)).eyesOpen, 0.15)
        XCTAssertGreaterThan(abs(try look(crop, dense: face(noseX: 300)).yaw), 8)
    }

    func testNoLandmarksStillMeasuresLight() throws {
        let crop = try TestCrops.jpeg(gray)
        XCTAssertNil(try look(crop).shape)
        XCTAssertNil(try look(crop, dense: [CGPoint](repeating: .zero, count: 468)).shape)
        XCTAssertNil(FaceLook(cropData: Data("not a photo".utf8), dense: nil))
    }
}

import XCTest
@testable import FacelapseCore

final class PhotoLibraryDBTests: XCTestCase {
    func testCoreDataEpochConversion() {
        // 1980-01-01 in unix seconds, expressed in the Core Data epoch.
        // 1980-01-01 in unix seconds, expressed in the Core Data epoch.
        let coreData1980 = -Double(978_307_200 - 315_532_800)
        XCTAssertEqual(unixSeconds(fromPhotoKit: coreData1980), 315_532_800.0, accuracy: 0.001)

        // 2025-09-05 02:20:11 UTC from the spike sample row.
        let spikeDate = 778_731_611.5592
        let expected = 778_731_611.5592 + 978_307_200
        XCTAssertEqual(unixSeconds(fromPhotoKit: spikeDate), expected, accuracy: 0.001)
    }
}
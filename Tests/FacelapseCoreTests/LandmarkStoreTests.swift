import XCTest
@testable import FacelapseCore

final class LandmarkStoreTests: XCTestCase {
    // MARK: - Sidecar wrapper

    func testSidecarJSONRoundtrip() throws {
        let points = (0..<76).map { CGPoint(x: Double($0) * 1.5, y: Double(75 - $0) / 3) }
        let sidecar = LandmarkSidecar(points: points)
        XCTAssertEqual(sidecar.version, LandmarkSidecar.currentVersion)

        let data = try JSONEncoder().encode(sidecar)
        let decoded = try JSONDecoder().decode(LandmarkSidecar.self, from: data)
        XCTAssertEqual(decoded, sidecar)
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.points, points, "coordinates must survive JSON exactly")
    }

    func testSidecarExplicitVersionRoundtrip() throws {
        let future = LandmarkSidecar(version: 2, points: [CGPoint(x: 1, y: 2)])
        let data = try JSONEncoder().encode(future)
        let decoded = try JSONDecoder().decode(LandmarkSidecar.self, from: data)
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.points.count, 1)
    }

    func testSidecarCorruptJSONIsAMiss() {
        let garbage = Data("not json".utf8)
        XCTAssertNil(try? JSONDecoder().decode(LandmarkSidecar.self, from: garbage))
    }

    // MARK: - Path layout

    func testLandmarksURLMirrorsCropLayout() {
        let cache = CropCache(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("facelapse-landmark-path-test", isDirectory: true))
        let uuid = "ABC123-test-face"
        let sidecar = cache.landmarksURL(for: uuid)
        XCTAssertEqual(
            sidecar.path,
            cache.directory
                .appendingPathComponent("raw", isDirectory: true)
                .appendingPathComponent("A", isDirectory: true)
                .appendingPathComponent("\(uuid).landmarks.json", isDirectory: false).path)
        // Sits in the same tier folder as the crop itself.
        XCTAssertEqual(
            sidecar.deletingLastPathComponent(), cache.cropURL(faceUUID: uuid).deletingLastPathComponent())
        XCTAssertEqual(sidecar.lastPathComponent, "\(uuid).landmarks.json")
    }

    // MARK: - Memoization on a real crop

    func testCropLandmarksMemoization() throws {
        let sample = try RealCrops.firstReadable()

        // Isolated sandbox cache — the real cache is never written.
        let sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-landmark-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandboxURL) }
        let sandbox = CropCache(directory: sandboxURL)

        // Seed the sandbox with the real crop bytes.
        let cropURL = sandbox.cropURL(faceUUID: sample.faceUUID)
        try FileManager.default.createDirectory(
            at: cropURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sample.data.write(to: cropURL)

        let sidecarURL = sandbox.landmarksURL(for: sample.faceUUID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))

        // First call: extraction from the crop + sidecar written.
        let first = try XCTUnwrap(sandbox.cropLandmarks(faceUUID: sample.faceUUID))
        XCTAssertEqual(first.count, 76)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path),
                      "sidecar must be created after a successful extraction")
        let stored = try JSONDecoder().decode(
            LandmarkSidecar.self, from: Data(contentsOf: sidecarURL))
        XCTAssertEqual(stored.version, 1)
        XCTAssertEqual(stored.points, first)

        // Second call must short-circuit: plant a sentinel sidecar and check
        // the next read returns the sentinel instead of re-extracting.
        let sentinel = LandmarkSidecar(points: [CGPoint(x: 7, y: 8), CGPoint(x: 9, y: 10)])
        try JSONEncoder().encode(sentinel).write(to: sidecarURL, options: .atomic)
        XCTAssertEqual(sandbox.cropLandmarks(faceUUID: sample.faceUUID), sentinel.points)

        // Corrupt sidecar = cache miss: re-extracts and rewrites a valid one.
        try Data("corrupt".utf8).write(to: sidecarURL, options: .atomic)
        XCTAssertEqual(sandbox.cropLandmarks(faceUUID: sample.faceUUID), first)
        let repaired = try JSONDecoder().decode(
            LandmarkSidecar.self, from: Data(contentsOf: sidecarURL))
        XCTAssertEqual(repaired.points, first)

        // Empty sidecar is also treated as a miss.
        try JSONEncoder().encode(LandmarkSidecar(points: []))
            .write(to: sidecarURL, options: .atomic)
        XCTAssertEqual(sandbox.cropLandmarks(faceUUID: sample.faceUUID), first)
    }

    func testCropLandmarksNilWithoutCrop() throws {
        let sandboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-landmark-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandboxURL) }
        let sandbox = CropCache(directory: sandboxURL)
        XCTAssertNil(sandbox.cropLandmarks(faceUUID: "nosuchface-0001"),
                     "no sidecar and no crop → nil")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: sandbox.landmarksURL(for: "nosuchface-0001").path),
            "a failed lookup must not write a sidecar")
    }
}

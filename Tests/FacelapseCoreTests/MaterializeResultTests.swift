import XCTest
@testable import FacelapseCore

/// Bookkeeping of CropCache.materialize and the color-pass decision that
/// hangs off it. Runs on a sandbox cache whose crops already exist, so no
/// photo is ever loaded.
final class MaterializeResultTests: XCTestCase {
    private var cache: CropCache!

    override func setUpWithError() throws {
        cache = CropCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-materialize-\(UUID().uuidString)"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: cache.directory)
    }

    private func makeFrames(_ count: Int) -> [Frame] {
        (0..<count).map { .stub(faceUUID: "A\($0)") }
    }

    private func touch(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    func testCacheHitsAreNotNewRenders() throws {
        let frames = makeFrames(20)
        for f in frames { try touch(cache.rawURL(for: f)) }
        let result = cache.materialize(frames: frames)
        XCTAssertEqual(result.succeeded, 20)
        XCTAssertEqual(result.cached, 20)
        XCTAssertEqual(result.newlyRendered, 0)
    }

    /// Progress used to read the shared result after unlocking: torn counts
    /// at best, a crash inside the dictionary at worst.
    func testProgressSnapshotsAreConsistent() throws {
        let frames = makeFrames(2000)
        for f in frames { try touch(cache.rawURL(for: f)) }
        let lock = NSLock()
        var torn = 0
        _ = cache.materialize(frames: frames, onProgress: { p in
            let outcomes = p.running.failureReasons.values.reduce(0, +)
            if outcomes != p.done { lock.lock(); torn += 1; lock.unlock() }
        })
        XCTAssertEqual(torn, 0)
    }

    /// Each report carries its own frame's outcome: reports from concurrent
    /// workers can reach the caller out of order, so diffing the running
    /// totals between reports loses some. iCloud-only originals count as
    /// skipped, not failed.
    func testEachReportCarriesItsFramesOutcome() throws {
        func frame(_ asset: String) -> Frame {
            Frame(facePK: 0, faceUUID: "face-\(asset)", assetPK: 0, assetUUID: asset,
                  dateUNIX: 0, centerX: 0.5, centerY: 0.5, size: 0.2,
                  roll: 0, yaw: 0, quality: 1,
                  glassesType: 0, eyesState: 0, gazeType: 0, smileType: 0,
                  orientation: 1, pixelWidth: 100, pixelHeight: 100, gazeAngle: nil)
        }
        let frames = ["cached", "cloud", "missing", "broken"].map(frame)
        try touch(cache.rawURL(for: frames[0]))
        cache.imageLoader = { asset, _, _ in
            switch asset {
            case "cloud": throw AssetLoadError.inCloud(asset)
            case "missing": throw AssetLoadError.notFound(asset)
            default: throw AssetLoadError.failed("decoder gave up")
            }
        }
        let lock = NSLock()
        var outcomes: [String: MaterializeOutcome] = [:]
        var reported: [Int] = []
        let result = cache.materialize(frames: frames, onProgress: { p in
            lock.lock()
            outcomes[p.frame.assetUUID] = p.outcome
            reported.append(p.done)
            lock.unlock()
        })

        XCTAssertEqual(outcomes, [
            "cached": .ok(cached: true),
            "cloud": .inCloud,
            "missing": .failed("asset/missing: not found in library index"),
            "broken": .failed(AssetLoadError.failed("decoder gave up").localizedDescription),
        ])
        XCTAssertEqual(reported.sorted(), [1, 2, 3, 4])
        XCTAssertEqual(result.succeeded, 1)
        XCTAssertEqual(result.cached, 1)
        XCTAssertEqual(result.skippedCloud, 1, "iCloud-only originals are skipped, not failed")
        XCTAssertEqual(result.failed, 2)
    }

    func testFullyGradedCacheHitResumeSkipsColorPass() throws {
        let frames = makeFrames(5)
        for f in frames {
            try touch(cache.rawURL(for: f))
            try touch(cache.fixedURL(for: f))
        }
        let result = cache.materialize(frames: frames)
        XCTAssertFalse(cache.needsColorPass(personPK: 1, after: result, cachedFrames: frames))
    }

    func testColorPassRunsWhenTheTierCannotBeTrusted() throws {
        let frames = makeFrames(5)
        for f in frames {
            try touch(cache.rawURL(for: f))
            try touch(cache.fixedURL(for: f))
        }
        var result = cache.materialize(frames: frames)

        // Interrupted pass: every file exists, but grades may be mixed.
        cache.beginColorPass(personPK: 1)
        XCTAssertTrue(cache.needsColorPass(personPK: 1, after: result, cachedFrames: frames))
        XCTAssertFalse(cache.needsColorPass(personPK: 2, after: result, cachedFrames: frames))
        cache.endColorPass(personPK: 1)
        XCTAssertFalse(cache.needsColorPass(personPK: 1, after: result, cachedFrames: frames))

        // New crop.
        result.succeeded += 1
        XCTAssertTrue(cache.needsColorPass(personPK: 1, after: result, cachedFrames: frames))
        result.succeeded -= 1

        // Crop without a graded twin.
        try FileManager.default.removeItem(at: cache.fixedURL(for: frames[2]))
        XCTAssertTrue(cache.needsColorPass(personPK: 1, after: result, cachedFrames: frames))
    }
}

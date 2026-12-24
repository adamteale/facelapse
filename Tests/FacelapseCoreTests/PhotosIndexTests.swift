import FacelapseTestSupport
import SQLite3
import XCTest
@testable import FacelapseCore

/// Queries and snapshots, on a fake Photos library.
final class PhotosIndexTests: XCTestCase {
    private var root: URL!
    private var library: FakePhotosLibrary!
    private var snapshots: URL { root.appendingPathComponent("index") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-index-\(UUID().uuidString)")
        library = try FakePhotosLibrary(at: root.appendingPathComponent("live/Photos.sqlite"))
    }

    override func tearDown() {
        library.close()
        try? FileManager.default.removeItem(at: root)
    }

    private func open() throws -> PhotoLibraryDB { try PhotoLibraryDB(copyAt: library.url) }

    private func face(
        _ uuid: String, person: Int64 = 1, day: Double = 0,
        _ change: (inout FakePhotosLibrary.Face) -> Void = { _ in }
    ) throws -> Int64 {
        var face = FakePhotosLibrary.Face(uuid, person: person, date: 1_600_000_000 + day * 86_400)
        change(&face)
        return try library.add(face)
    }

    // MARK: - Queries

    func testFramesAreOldestFirstWithEveryColumnInPlace() throws {
        try library.addPerson(1, name: "Ada")
        try library.addPerson(2, name: "Ben")
        _ = try face("LATE", day: 2)
        let pk = try face("EARLY", day: 1) { $0.yaw = -0.2; $0.gazeAngle = 12.5 }
        _ = try face("OTHER", person: 2)

        let frames = try open().frames(personPK: 1)
        XCTAssertEqual(frames.map(\.faceUUID), ["EARLY", "LATE"])
        XCTAssertEqual(frames[0], Frame(
            facePK: pk, faceUUID: "EARLY", assetPK: pk, assetUUID: "asset-EARLY",
            dateUNIX: 1_600_086_400, centerX: 0.25, centerY: 0.75, size: 0.3,
            roll: 0.01, yaw: -0.2, quality: 0.9, glassesType: 1, eyesState: 2,
            gazeType: 3, smileType: 4, orientation: 1, pixelWidth: 4000,
            pixelHeight: 3000, gazeAngle: 12.5))
        XCTAssertNil(frames[1].gazeAngle, "NULL is unknown, not zero degrees")
        XCTAssertEqual(try open().frames(personPK: 1, limit: 1).map(\.faceUUID), ["EARLY"])
    }

    func testHiddenAndTrashedFacesStayOut() throws {
        try library.addPerson(1, name: "Ada")
        _ = try face("SEEN", day: 0)
        _ = try face("HIDDEN", day: 1) { $0.isHidden = true }
        _ = try face("TRASHED", day: 2) { $0.isTrashed = true }
        XCTAssertEqual(try open().frames(personPK: 1).map(\.faceUUID), ["SEEN"])
        XCTAssertEqual(
            try open().frames(personPK: 1, includeHiddenAssets: true).map(\.faceUUID),
            ["SEEN", "HIDDEN"])
    }

    func testPeopleListsNamedClustersByFaceCount() throws {
        let key = try face("KEY")
        try library.addPerson(1, name: "Ada", displayName: "A", faceCount: 5, keyFacePK: key)
        try library.addPerson(2, name: "Ben", faceCount: 9)
        try library.addPerson(3, name: nil, faceCount: 50)
        try library.addPerson(4, name: "  ", faceCount: 50)
        try library.addPerson(5, name: "Empty", faceCount: 0)
        let people = try open().people()
        XCTAssertEqual(people.map(\.fullName), ["Ben", "Ada"])
        XCTAssertNil(people[0].keyFacePK)
        XCTAssertEqual(people[1], Person(
            id: 1, fullName: "Ada", displayName: "A", faceCount: 5,
            keyFacePK: key, keyFaceUUID: "KEY"))
        XCTAssertEqual(try open().people(limit: 1).map(\.fullName), ["Ben"])
    }

    func testPersonLookupPrefersTheExactName() throws {
        try library.addPerson(1, name: "Ann", displayName: "Annie", faceCount: 2)
        try library.addPerson(2, name: "Ann", faceCount: 7)
        try library.addPerson(3, name: "Joann Smith", displayName: "Jo", faceCount: 90)
        let db = try open()
        XCTAssertEqual(try db.person(named: " ann ")?.id, 2, "exact name, biggest cluster")
        XCTAssertEqual(try db.person(named: "annie")?.id, 1)
        XCTAssertEqual(try db.person(named: "smith")?.id, 3)
        XCTAssertNil(try db.person(named: "nobody"))
        XCTAssertNil(try db.person(named: " "))
    }

    func testThumbnailFallsBackToTheBestFaceWithACrop() throws {
        let key = try face("KEY")
        _ = try face("OK") { $0.quality = 0.5; $0.cropJPEG = Data([1]) }
        _ = try face("BEST") { $0.quality = 0.8; $0.cropJPEG = Data([2, 3]) }
        let withCrop = try face("CROPPED") { $0.quality = 0.1; $0.cropJPEG = Data([4]) }
        try library.addPerson(1, name: "Ada", keyFacePK: key)
        try library.addPerson(2, name: "Ben", keyFacePK: withCrop)
        let db = try open()
        XCTAssertEqual(try db.keyFaceJPEG(for: XCTUnwrap(db.person(named: "Ada"))), Data([2, 3]))
        XCTAssertEqual(try db.keyFaceJPEG(for: XCTUnwrap(db.person(named: "Ben"))), Data([4]))
    }

    func testFrameLookupByFaceOrAssetPrefix() throws {
        _ = try face("ABC-1")
        let db = try open()
        XCTAssertEqual(try db.frame(uuidPrefix: "ABC")?.faceUUID, "ABC-1")
        XCTAssertEqual(try db.frame(uuidPrefix: "asset-AB")?.faceUUID, "ABC-1")
        XCTAssertNil(try db.frame(uuidPrefix: "ZZZ"))
    }

    func testOpenedDatabaseRefusesWrites() throws {
        _ = try face("KEEP")
        let db = try open()
        XCTAssertNotEqual(
            sqlite3_exec(db.handle, "DELETE FROM ZDETECTEDFACE", nil, nil, nil), SQLITE_OK)
        XCTAssertNotNil(try db.frame(uuidPrefix: "KEEP"))
    }

    /// A read error must throw, not look like the end of the data (which
    /// would silently drop frames from the timeline).
    func testReadErrorsAreReported() throws {
        try library.addPerson(1, name: "Ada")
        try library.exec("BEGIN")
        for i in 0..<1000 { _ = try face("F\(i)", day: Double(i)) }
        try library.exec("COMMIT")
        library.close()
        let file = try FileHandle(forUpdating: library.url)
        let size = try file.seekToEnd()
        try file.seek(toOffset: size / 2 / 4096 * 4096)
        try file.write(contentsOf: Data(repeating: 0xFF, count: 4 * 4096))
        try file.close()

        let db = try open()
        XCTAssertThrowsError(try db.frames(personPK: 1)) { error in
            guard case PhotoLibraryError.readFailed = error else {
                return XCTFail("expected readFailed, got \(error)")
            }
        }
    }

    // MARK: - Snapshots

    @discardableResult
    private func snapshot(refresh: Bool = false) throws -> URL {
        try PhotoLibraryDB.prepareIndexCopy(
            from: library.url, into: snapshots, refresh: refresh)
    }

    private func snapshotFaces() throws -> [String] {
        try PhotoLibraryDB(copyAt: snapshots.appendingPathComponent("Photos.sqlite"))
            .frames(personPK: 1).map(\.faceUUID)
    }

    private func modified(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default
            .attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    /// Photos keeps recent changes in the -wal file until it checkpoints.
    func testSnapshotIncludesChangesStillInTheWAL() throws {
        try library.exec("PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0")
        try library.addPerson(1, name: "Ada")
        _ = try face("NEW")
        let wal = URL(fileURLWithPath: library.url.path + "-wal")
        XCTAssertGreaterThan(try Data(contentsOf: wal).count, 0)
        try snapshot()
        XCTAssertEqual(try snapshotFaces(), ["NEW"])
    }

    func testSnapshotIsReusedUntilTheLibraryChanges() throws {
        try library.addPerson(1, name: "Ada")
        _ = try face("ONE", day: 1)
        let first = try modified(snapshot())
        XCTAssertEqual(try modified(snapshot()), first, "unchanged library: no new copy")

        _ = try face("TWO", day: 2)
        try snapshot()
        XCTAssertEqual(try snapshotFaces(), ["ONE", "TWO"])

        let second = try modified(snapshot())
        XCTAssertGreaterThan(try modified(snapshot(refresh: true)), second)
    }

    func testLeftoverWALDoesNotReachTheNewSnapshot() throws {
        try library.addPerson(1, name: "Ada")
        _ = try face("ONE")
        let db = try snapshot()
        for suffix in ["-wal", "-shm"] {
            try Data("stale".utf8).write(to: URL(fileURLWithPath: db.path + suffix))
        }
        try snapshot(refresh: true)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: snapshots.path), ["Photos.sqlite"])
        XCTAssertEqual(try snapshotFaces(), ["ONE"])
    }

    func testFailedSnapshotKeepsTheOldOne() throws {
        try library.addPerson(1, name: "Ada")
        _ = try face("ONE")
        try snapshot()
        library.close()
        try Data(repeating: 0xFF, count: 8192).write(to: library.url)
        XCTAssertThrowsError(try snapshot(refresh: true))
        XCTAssertEqual(try snapshotFaces(), ["ONE"])
    }
}

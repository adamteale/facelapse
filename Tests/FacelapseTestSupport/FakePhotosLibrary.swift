import Foundation
import SQLite3

/// A tiny Photos.sqlite with the tables and columns the app queries, so
/// tests never open the real library or its snapshot.
public final class FakePhotosLibrary {
    public struct SQLError: Error { public let message: String }

    public struct Face {
        public var uuid: String
        public var assetUUID: String
        public var personPK: Int64
        /// Capture date, unix seconds.
        public var date: Double
        /// Where the face is, as fractions of the photo, y up.
        public var centerX = 0.25, centerY = 0.75, size = 0.3
        /// The photo's, in pixels.
        public var width = 4000, height = 3000
        public var yaw = 0.0
        public var quality = 0.9
        public var isHidden = false
        public var isTrashed = false
        public var gazeAngle: Double?
        public var cropJPEG: Data?

        public init(_ uuid: String, person: Int64, date: Double) {
            self.uuid = uuid
            assetUUID = "asset-\(uuid)"
            self.personPK = person
            self.date = date
        }
    }

    public let url: URL
    private var handle: OpaquePointer?
    private var nextPK: Int64 = 1

    public init(at url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw SQLError(message: "cannot create \(url.path)")
        }
        try exec("""
            CREATE TABLE ZPERSON (Z_PK INTEGER PRIMARY KEY, ZFACECOUNT INTEGER,
                ZKEYFACE INTEGER, ZFULLNAME VARCHAR, ZDISPLAYNAME VARCHAR);
            CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID VARCHAR,
                ZDATECREATED TIMESTAMP, ZORIENTATION INTEGER, ZWIDTH INTEGER,
                ZHEIGHT INTEGER, ZHIDDEN INTEGER);
            CREATE TABLE ZFACECROP (Z_PK INTEGER PRIMARY KEY, ZRESOURCEDATA BLOB);
            CREATE TABLE ZDETECTEDFACE (Z_PK INTEGER PRIMARY KEY, ZUUID VARCHAR,
                ZPERSONFORFACE INTEGER, ZASSETFORFACE INTEGER, ZFACECROP INTEGER,
                ZCENTERX FLOAT, ZCENTERY FLOAT, ZSIZE FLOAT, ZROLL FLOAT,
                ZPOSEYAW FLOAT, ZQUALITY FLOAT, ZGLASSESTYPE INTEGER,
                ZEYESSTATE INTEGER, ZGAZETYPE INTEGER, ZSMILETYPE INTEGER,
                ZGAZEANGLE FLOAT, ZISINTRASH INTEGER);
            """)
    }

    deinit { close() }

    public func close() {
        sqlite3_close(handle)
        handle = nil
    }

    public func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw SQLError(message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    public func addPerson(
        _ pk: Int64, name: String?, displayName: String = "",
        faceCount: Int = 1, keyFacePK: Int64? = nil
    ) throws {
        try exec("""
            INSERT INTO ZPERSON VALUES (\(pk), \(faceCount),
                \(keyFacePK.map(String.init) ?? "NULL"),
                \(name.map { "'\($0)'" } ?? "NULL"), '\(displayName)')
            """)
    }

    /// Adds the face and its asset; returns the face's primary key.
    @discardableResult
    public func add(_ face: Face) throws -> Int64 {
        let pk = nextPK
        nextPK += 1
        let hex = face.cropJPEG.map { $0.map { String(format: "%02x", $0) }.joined() }
        if let hex { try exec("INSERT INTO ZFACECROP VALUES (\(pk), x'\(hex)')") }
        try exec("""
            INSERT INTO ZASSET VALUES (\(pk), '\(face.assetUUID)',
                \(face.date - 978_307_200), 1, \(face.width), \(face.height), \(face.isHidden ? 1 : 0));
            INSERT INTO ZDETECTEDFACE VALUES (\(pk), '\(face.uuid)',
                \(face.personPK), \(pk), \(hex == nil ? "NULL" : "\(pk)"),
                \(face.centerX), \(face.centerY), \(face.size), 0.01, \(face.yaw), \(face.quality), 1, 2, 3, 4,
                \(face.gazeAngle.map { "\($0)" } ?? "NULL"),
                \(face.isTrashed ? 1 : 0));
            """)
        return pk
    }
}

import Foundation
import SQLite3

/// A named person cluster from the Photos library face index.
public struct Person: Identifiable, Sendable, Equatable {
    /// ZPERSON.Z_PK — primary key used to join all face queries.
    public let id: Int64
    public let fullName: String
    public let displayName: String
    /// Apple's own computed face count for this cluster.
    public let faceCount: Int
    /// PK of the key face, for extracting the picker thumbnail (ZFACECROP).
    public let keyFacePK: Int64?
    /// UUID of the key face, for rendering the picker thumbnail.
    public let keyFaceUUID: String?
}

public enum PhotoLibraryError: Error, LocalizedError {
    case libraryNotFound(String)
    case databaseCopyFailed(String)
    case databaseOpenFailed(String)
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case .libraryNotFound(let path):
            return "Photos database not found at \(path)"
        case .databaseCopyFailed(let why):
            return "Failed to copy Photos database: \(why)"
        case .databaseOpenFailed(let why):
            return "Failed to open database copy: \(why)"
        case .readFailed(let why):
            return "Failed to read the Photos index: \(why)"
        }
    }
}

/// Read-only access to the Photos library face index.
///
/// Design rule : never open the live library database —
/// always work on a snapshot copy under Application Support. The copy is
/// opened allowing WAL recovery (SQLite writes the checkpoint into the
/// copy), then immediately locked to queries via `PRAGMA query_only`.
public final class PhotoLibraryDB {
    /// Internal so same-module extensions (Frames.swift, FaceCrop.swift) can query.
    var handle: OpaquePointer?
    private let url: URL

    // MARK: - Paths

    /// The app's snapshot directory: ~/Library/Application Support/Facelapse/index/
    public static func indexDirectory() -> URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Facelapse/index", isDirectory: true)
    }

    /// Default Photos library location.
    public static func defaultLibrary() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Photos Library.photoslibrary",
                                    isDirectory: true)
    }

    /// Default live database inside the library package.
    public static func defaultDatabase(in library: URL? = nil) -> URL {
        (library ?? defaultLibrary())
            .appendingPathComponent("database/Photos.sqlite", isDirectory: false)
    }

    /// Copy the live database (+wal/+shm) to the snapshot directory.
    /// Copies are staged to `.tmp` then moved, so an interrupted copy never
    /// leaves a half-written "current" snapshot behind.
    /// - Parameters:
    ///   - source: live Photos.sqlite (defaults to the standard library).
    ///   - directory: snapshot directory (defaults to `indexDirectory()`).
    ///   - refresh: re-copy even if a snapshot already exists.
    /// - Returns: URL of the snapshot database.
    @discardableResult
    public static func prepareIndexCopy(
        from source: URL? = nil,
        into directory: URL? = nil,
        refresh: Bool = false
    ) throws -> URL {
        let src = try source ?? {
            let candidate = defaultDatabase()
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                throw PhotoLibraryError.libraryNotFound(candidate.path)
            }
            return candidate
        }()

        let fm = FileManager.default
        let dir = directory ?? indexDirectory()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("Photos.sqlite", isDirectory: false)

        // Reuse the snapshot only while the live library hasn't changed
        // since it was taken (2026-10-12: the snapshot was once-copied-)
        // forever, so new faces NEVER appeared — one person sat on an Oct-8
        // index for four days). Any source file (sqlite/-wal/-shm) newer
        // than the snapshot forces a re-copy; refresh: true forces it
        // regardless.
        if fm.fileExists(atPath: dst.path) && !refresh {
            let srcNewest = [src.path, src.path + "-wal", src.path + "-shm"]
                .compactMap { p -> Date? in
                    guard fm.fileExists(atPath: p) else { return nil }
                    return (try? fm.attributesOfItem(atPath: p))?[
                        .modificationDate] as? Date
                }
                .max()
            let dstMod = (try? fm.attributesOfItem(atPath: dst.path))?[
                .modificationDate] as? Date
            if let dstMod, let srcNewest, srcNewest <= dstMod {
                return dst
            }
        }

        // Consistent snapshot via SQLite's ONLINE BACKUP — a raw file copy
        // of a LIVE library tears: main db and -wal clone at different
        // instants while Photos writes, and WAL recovery then lands the
        // reader on an arbitrary earlier state (2026-10-12: one person's job
        // saw 4,224 of 11,388 faces from a mid-write clone). backup_step
        // reads the source through SQLite's locking, so the destination is
        // always a fully committed, fully checkpointed image — and the
        // leftover -wal/-shm of the previous snapshot must go, or they
        // would overlay the fresh copy with stale pages.
        let tmp = dir.appendingPathComponent("Photos.sqlite.tmp")
        try? fm.removeItem(at: tmp)
        try Self.backupConsistentCopy(from: src, to: tmp)
        try? fm.removeItem(at: dst)
        try? fm.removeItem(at: dir.appendingPathComponent("Photos.sqlite-wal"))
        try? fm.removeItem(at: dir.appendingPathComponent("Photos.sqlite-shm"))
        do {
            try fm.moveItem(at: tmp, to: dst)
        } catch {
            throw PhotoLibraryError.databaseCopyFailed(
                "\(dst.lastPathComponent): \(error.localizedDescription)")
        }
        return dst
    }

    /// Online-backup `src` into a fresh database file at `dst`.
    private static func backupConsistentCopy(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        var srcHandle: OpaquePointer?
        guard sqlite3_open_v2(src.path, &srcHandle, SQLITE_OPEN_READONLY, nil)
            == SQLITE_OK else {
            let message = srcHandle.map { String(cString: sqlite3_errmsg($0)) }
                ?? "unknown error"
            sqlite3_close(srcHandle)
            throw PhotoLibraryError.databaseCopyFailed(
                "open source: \(message)")
        }
        defer { sqlite3_close(srcHandle) }
        var dstHandle: OpaquePointer?
        guard sqlite3_open_v2(dst.path, &dstHandle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            let message = dstHandle.map { String(cString: sqlite3_errmsg($0)) }
                ?? "unknown error"
            sqlite3_close(dstHandle)
            throw PhotoLibraryError.databaseCopyFailed(
                "open destination: \(message)")
        }
        defer { sqlite3_close(dstHandle) }
        guard let backup = sqlite3_backup_init(dstHandle, "main", srcHandle, "main") else {
            throw PhotoLibraryError.databaseCopyFailed(
                "backup_init: \(String(cString: sqlite3_errmsg(dstHandle)))")
        }
        // Single step: copy all pages (blocking — bootstrap runs detached
        // in the background; ~seconds on APFS for a library-sized db).
        let rc = sqlite3_backup_step(backup, -1)
        sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE else {
            throw PhotoLibraryError.databaseCopyFailed(
                "backup step rc=\(rc): \(String(cString: sqlite3_errmsg(dstHandle)))")
        }
        _ = fm // silence unused warning when helpers change
    }

    // MARK: - Database access

    /// - Parameter url: snapshot copy (never the live file — see class docs).
    public init(copyAt url: URL) throws {
        self.url = url
        var handle: OpaquePointer?
        // READWRITE only so SQLite can recover/apply the copied WAL;
        // every statement is still guarded by PRAGMA query_only below.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw PhotoLibraryError.databaseOpenFailed(message)
        }
        self.handle = handle

        try exec("PRAGMA query_only = 1")
        try exec("PRAGMA busy_timeout = 5000")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    private func exec(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            if let errorMessage { sqlite3_free(errorMessage) }
            throw PhotoLibraryError.databaseOpenFailed("PRAGMA failed: \(message)")
        }
    }

    // MARK: - Queries

    /// Named people with faces, ordered by Apple's face count.
    /// - Note: filters empty/duplicate named clusters the way the spike
    ///   found them (`ZFACECOUNT > 0`); a name shared by several non-empty
    ///   clusters is returned as separate entries at this layer — the UI
    ///   merges duplicates with its own display rules.
    public func people(limit: Int? = nil) throws -> [Person] {
        var sql = """
            SELECT p.Z_PK, p.ZFULLNAME, p.ZDISPLAYNAME, p.ZFACECOUNT, f.Z_PK, f.ZUUID
            FROM ZPERSON p
            LEFT JOIN ZDETECTEDFACE f ON f.Z_PK = p.ZKEYFACE
            WHERE p.ZFULLNAME IS NOT NULL
              AND TRIM(p.ZFULLNAME) != ''
              AND p.ZFACECOUNT > 0
            ORDER BY p.ZFACECOUNT DESC
            """
        if let limit {
            sql += " LIMIT \(max(0, limit))"  // validated Int, no injection risk
        }

        var people: [Person] = []
        try forEachRow(sql) { stmt in
            people.append(Person(
                id: sqlite3_column_int64(stmt, 0),
                fullName: columnText(stmt, 1) ?? "",
                displayName: columnText(stmt, 2) ?? "",
                faceCount: Int(sqlite3_column_int64(stmt, 3)),
                keyFacePK: sqlite3_column_type(stmt, 4) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 4),
                keyFaceUUID: columnText(stmt, 5)))
        }
        return people
    }

    // MARK: - SQLite plumbing

    func forEachRow(
        _ sql: String,
        bind: ((OpaquePointer?) -> Void)? = nil,
        _ body: (OpaquePointer?) throws -> Void
    ) throws {
        let sqlC = sql.cString(using: .utf8)!
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sqlC, -1, &stmt, nil) == SQLITE_OK else {
            throw PhotoLibraryError.databaseOpenFailed(
                "SQL failed: \(String(cString: sqlite3_errmsg(handle)))")
        }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)

        // Anything but SQLITE_DONE after the last row is an error (a damaged
        // snapshot, say). Ending quietly there would hand the caller a short
        // result that looks complete.
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            try body(stmt)
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else {
            throw PhotoLibraryError.readFailed(String(cString: sqlite3_errmsg(handle)))
        }
    }

    func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }
}

/// PhotoKit timestamps are Core Data epochs (2001-01-01); convert to unix.
public func unixSeconds(fromPhotoKit date: Double) -> Double {
    date + 978_307_200
}

/// Thread-safe "YYYY-MM-DD" label (UTC). DateFormatter is non-thread-safe
/// and crashed under concurrent materialize workers (SIGSEGV in the
/// autorelease drain, 2026-10-08).
public func isoDayLabel(_ unix: Double) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = Date(timeIntervalSince1970: unix)
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d",
                  c.year ?? 0, c.month ?? 0, c.day ?? 0)
}
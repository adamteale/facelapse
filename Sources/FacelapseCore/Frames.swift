import Foundation
import SQLite3

/// One detected face of a person, joined to its source asset.
public struct Frame: Identifiable, Sendable, Hashable {
    public var id: String { faceUUID }
    public let facePK: Int64
    public let faceUUID: String
    public let assetPK: Int64
    public let assetUUID: String
    /// Capture date in unix seconds (already converted from Core Data epoch).
    public let dateUNIX: Double
    /// Face center as a fraction of image width/height (normalized,
    /// bottom-left origin, upright display space — calibrated 2026-10-08).
    public let centerX: Double
    public let centerY: Double
    /// Face diameter-like measure as fraction of largest image dimension.
    public let size: Double
    /// Pose in radians (roll CCW-positive in bottom-left space).
    public let roll: Double
    public let yaw: Double
    /// Apple's own 0–1 quality score.
    public let quality: Double
    /// Apple's internal glasses classification (value semantics unknown —
    /// we only use it to flag *changes* between adjacent frames).
    public let glassesType: Int
    /// Empirically-mapped (2026-10-08): 2 = eyes open, 1 = closed/squint,
    /// 0 = unanalyzed placeholder (comes with ZQUALITY = -1).
    public let eyesState: Int
    /// 1 = looking at camera (dominant + best-quality), graded away values
    /// (2/4/5/3), 0 = unanalyzed placeholder.
    public let gazeType: Int
    public let smileType: Int
    public let orientation: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Apple's measured gaze deviation in degrees (±180), when it computed
    /// one — populated ONLY for away faces (types 2/3/4); NULL for at-camera
    /// faces (calibrated 2026-10-09). nil = unknown.
    public let gazeAngle: Double?

    public var assetMinDimension: Int { min(pixelWidth, pixelHeight) }
}

extension PhotoLibraryDB {
    /// All detected faces belonging to a person, oldest capture first.
    public func frames(
        personPK: Int64,
        includeHiddenAssets: Bool = false,
        limit: Int? = nil
    ) throws -> [Frame] {
        var sql = """
            SELECT f.Z_PK, f.ZUUID, s.Z_PK, s.ZUUID,
                   s.ZDATECREATED + 978307200, f.ZCENTERX, f.ZCENTERY, f.ZSIZE,
                   f.ZROLL, f.ZPOSEYAW, f.ZQUALITY, f.ZGLASSESTYPE,
                   f.ZEYESSTATE, f.ZGAZETYPE, f.ZSMILETYPE,
                   s.ZORIENTATION, s.ZWIDTH, s.ZHEIGHT, f.ZGAZEANGLE
            FROM ZDETECTEDFACE f
            JOIN ZPERSON  p ON f.ZPERSONFORFACE = p.Z_PK
            JOIN ZASSET   s ON f.ZASSETFORFACE  = s.Z_PK
            WHERE p.Z_PK = ?
              AND f.ZISINTRASH != 1
            """
        if !includeHiddenAssets { sql += "\n  AND s.ZHIDDEN != 1" }
        sql += "\n  ORDER BY s.ZDATECREATED ASC"
        if let limit { sql += "\n  LIMIT \(max(0, limit))" }

        var frames: [Frame] = []
        try forEachRow(sql, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, personPK)
        }) { stmt in
            frames.append(Frame(
                facePK: sqlite3_column_int64(stmt, 0),
                faceUUID: columnText(stmt, 1) ?? "",
                assetPK: sqlite3_column_int64(stmt, 2),
                assetUUID: columnText(stmt, 3) ?? "",
                dateUNIX: sqlite3_column_double(stmt, 4),
                centerX: sqlite3_column_double(stmt, 5),
                centerY: sqlite3_column_double(stmt, 6),
                size: sqlite3_column_double(stmt, 7),
                roll: sqlite3_column_double(stmt, 8),
                yaw: sqlite3_column_double(stmt, 9),
                quality: sqlite3_column_double(stmt, 10),
                glassesType: Int(sqlite3_column_int64(stmt, 11)),
                eyesState: Int(sqlite3_column_int64(stmt, 12)),
                gazeType: Int(sqlite3_column_int64(stmt, 13)),
                smileType: Int(sqlite3_column_int64(stmt, 14)),
                orientation: Int(sqlite3_column_int64(stmt, 15)),
                pixelWidth: Int(sqlite3_column_int64(stmt, 16)),
                pixelHeight: Int(sqlite3_column_int64(stmt, 17)),
                gazeAngle: sqlite3_column_type(stmt, 18) == SQLITE_NULL
                    ? nil : sqlite3_column_double(stmt, 18)))
        }
        return frames
    }

    /// Resolve a person by name: exact (case-insensitive) match on full name
    /// first, then display name, then full-name prefix. If several clusters
    /// match, the one with the most faces wins (the query layer stays dumb;
    /// the caller decides how to surface ambiguity).
    public func person(named name: String) throws -> Person? {
        let all = try people()
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        func best(_ matches: [Person]) -> Person? {
            matches.max { $0.faceCount < $1.faceCount }
        }

        if let hit = best(all.filter {
            $0.fullName.compare(trimmed, options: .caseInsensitive) == .orderedSame
        }) { return hit }
        if let hit = best(all.filter {
            $0.displayName.compare(trimmed, options: .caseInsensitive) == .orderedSame
        }) { return hit }
        return best(all.filter {
            $0.fullName.range(of: trimmed, options: .caseInsensitive) != nil
        })
    }
}

/// Apple pre-renders some faces as plain JPEG blobs (ZFACECROP.ZRESOURCEDATA).
extension PhotoLibraryDB {
    /// JPEG data for a person's picker thumbnail. Prefers the key face's own
    /// crop; falls back to the best-quality face of that person that has one
    /// (key faces sometimes lack a generated crop — some don't).
    public func keyFaceJPEG(for person: Person) throws -> Data? {
        guard person.keyFacePK != nil else { return nil }
        var data: Data?
        try forEachRow("""
            SELECT c.ZRESOURCEDATA
            FROM ZDETECTEDFACE f
            LEFT JOIN ZFACECROP c ON c.Z_PK = f.ZFACECROP
            WHERE f.Z_PK = ?
            """, bind: { stmt in
                sqlite3_bind_int64(stmt, 1, person.keyFacePK!)
            }) { stmt in
            if data == nil, let blob = sqlite3_column_blob(stmt, 0) {
                data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
            }
        }
        if data != nil { return data }

        try forEachRow("""
            SELECT c.ZRESOURCEDATA
            FROM ZFACECROP c
            JOIN ZDETECTEDFACE f ON f.ZFACECROP = c.Z_PK
            WHERE f.ZPERSONFORFACE = ?
            ORDER BY f.ZQUALITY DESC
            LIMIT 1
            """, bind: { stmt in
                sqlite3_bind_int64(stmt, 1, person.id)
            }) { stmt in
            if let blob = sqlite3_column_blob(stmt, 0) {
                data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
            }
        }
        return data
    }
}

extension PhotoLibraryDB {
    /// Direct lookup of a frame by face or asset UUID prefix (debug tooling).
    public func frame(uuidPrefix: String) throws -> Frame? {
        var frames: [Frame] = []
        try forEachRow("""
            SELECT f.Z_PK, f.ZUUID, s.Z_PK, s.ZUUID,
                   s.ZDATECREATED + 978307200, f.ZCENTERX, f.ZCENTERY, f.ZSIZE,
                   f.ZROLL, f.ZPOSEYAW, f.ZQUALITY, f.ZGLASSESTYPE,
                   f.ZEYESSTATE, f.ZGAZETYPE, f.ZSMILETYPE,
                   s.ZORIENTATION, s.ZWIDTH, s.ZHEIGHT, f.ZGAZEANGLE
            FROM ZDETECTEDFACE f
            JOIN ZASSET s ON f.ZASSETFORFACE = s.Z_PK
            WHERE f.ZUUID LIKE ?1 || '%'
               OR s.ZUUID LIKE ?1 || '%'
            LIMIT 5
            """, bind: { stmt in
                sqlite3_bind_text(stmt, 1, uuidPrefix, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }) { stmt in
            frames.append(Frame(
                facePK: sqlite3_column_int64(stmt, 0),
                faceUUID: columnText(stmt, 1) ?? "",
                assetPK: sqlite3_column_int64(stmt, 2),
                assetUUID: columnText(stmt, 3) ?? "",
                dateUNIX: sqlite3_column_double(stmt, 4),
                centerX: sqlite3_column_double(stmt, 5),
                centerY: sqlite3_column_double(stmt, 6),
                size: sqlite3_column_double(stmt, 7),
                roll: sqlite3_column_double(stmt, 8),
                yaw: sqlite3_column_double(stmt, 9),
                quality: sqlite3_column_double(stmt, 10),
                glassesType: Int(sqlite3_column_int64(stmt, 11)),
                eyesState: Int(sqlite3_column_int64(stmt, 12)),
                gazeType: Int(sqlite3_column_int64(stmt, 13)),
                smileType: Int(sqlite3_column_int64(stmt, 14)),
                orientation: Int(sqlite3_column_int64(stmt, 15)),
                pixelWidth: Int(sqlite3_column_int64(stmt, 16)),
                pixelHeight: Int(sqlite3_column_int64(stmt, 17)),
                gazeAngle: sqlite3_column_type(stmt, 18) == SQLITE_NULL
                    ? nil : sqlite3_column_double(stmt, 18)))
        }
        return frames.first
    }
}
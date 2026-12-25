import Foundation

/// Tunable curation thresholds. 
public struct CurationConfig: Sendable, Equatable {
    public var minQuality: Double = 0.45
    public var maxAbsYaw: Double = 0.35
    public var maxAbsRoll: Double = 0.4
    /// Face diameter as a fraction of the image's largest dimension.
    public var minFaceSize: Double = 0.08
    /// Smallest image dimension to keep (rejects scans/thumbnails).
    public var minAssetDimension: Int = 1200
    /// Frames within this many seconds of capture time are "the same burst"
    /// and collapse to their best-quality member.
    public var burstWindowSeconds: Double = 2.5
    /// Per calendar month, how many frames survive density sampling
    /// (0 disables sampling — keep every survivor).
    public var perMonthKeep: Int = 2

    public init() {}

    /// Widened acquisition superset (player acquisition queue + CLI): a
    /// superset of every player slider position so live sliders can cut in
    /// BOTH directions. Keep in sync with FilterSettings ranges.
    public static var acquisition: CurationConfig {
        var c = CurationConfig()
        c.maxAbsYaw = 35.0 * .pi / 180
        c.minQuality = 0.35
        c.maxAbsRoll = 0.55
        c.minFaceSize = 0.07
        return c
    }
}

public enum RejectionReason: String, Sendable, CaseIterable, Equatable {
    case lowQuality
    case yaw
    case roll
    case smallFace
    case smallAsset
    case burstDuplicate
    case densitySampledOut
}

public struct CurationStats: Sendable, Equatable {
    public var totalFrames: Int = 0
    /// Count per rejection reason; survivors are not counted.
    public var rejectedCounts: [RejectionReason: Int] = [:]
    public var afterQuality: Int = 0
    public var afterBurstDedupe: Int = 0
    public var finalCount: Int = 0
    public var firstDateUNIX: Double?
    public var lastDateUNIX: Double?

    public init() {}
}

public struct CurationResult: Sendable, Equatable {
    /// The final playlist, chronological oldest → newest.
    public let frames: [Frame]
    /// Frames the user would see greyed out in the review strip, mapped to why.
    public let rejected: [Frame: RejectionReason]
    public let stats: CurationStats
}

public enum FrameCurator {
    /// Survivor set of the hard filters only (superset of any playlist) —
    /// used for materialization so later re-curations rarely need new renders.
    public static func hardFiltered(
        _ input: [Frame], config: CurationConfig = CurationConfig()
    ) -> [Frame] {
        input.filter { frame in
            frame.quality >= config.minQuality
                && abs(frame.yaw) <= config.maxAbsYaw
                && abs(frame.roll) <= config.maxAbsRoll
                && frame.size >= config.minFaceSize
                && frame.assetMinDimension >= config.minAssetDimension
        }
    }

    /// Pure, deterministic curation — no I/O, unit-testable.
    public static func curate(
        _ input: [Frame],
        config: CurationConfig = CurationConfig(),
        calendar: Calendar = .init(identifier: .gregorian)
    ) -> CurationResult {
        var stats = CurationStats()
        stats.totalFrames = input.count
        var rejected: [Frame: RejectionReason] = [:]
        let bump: (RejectionReason) -> Void = { reason in
            stats.rejectedCounts[reason, default: 0] += 1
        }

        // 1. Hard filters — first failing test wins the rejection slot.
        let survivors = input.filter { frame in
            func fail(_ reason: RejectionReason) -> Bool {
                bump(reason)
                rejected[frame] = reason
                return false
            }
            guard frame.quality >= config.minQuality else { return fail(.lowQuality) }
            guard abs(frame.yaw) <= config.maxAbsYaw else { return fail(.yaw) }
            guard abs(frame.roll) <= config.maxAbsRoll else { return fail(.roll) }
            guard frame.size >= config.minFaceSize else { return fail(.smallFace) }
            guard frame.assetMinDimension >= config.minAssetDimension
            else { return fail(.smallAsset) }
            stats.afterQuality += 1
            return true
        }

        // 2. Burst dedupe: chronological scan; keep the best-quality frame of
        //    each run of frames within `burstWindowSeconds` of the run start.
        let sorted = survivors.sorted { $0.dateUNIX < $1.dateUNIX }
        var deduped: [Frame] = []
        var runStart: Double?
        var runBuffer: [Frame] = []
        func flushRun() {
            let best = runBuffer.max(by: { $0.quality < $1.quality })
            if let best { deduped.append(best) }
            for loser in runBuffer where loser.id != best?.id {
                bump(.burstDuplicate)
                rejected[loser] = .burstDuplicate
            }
            runStart = nil
            runBuffer.removeAll()
        }
        for frame in sorted {
            if let start = runStart, frame.dateUNIX - start > config.burstWindowSeconds {
                flushRun()
            }
            if runStart == nil { runStart = frame.dateUNIX }
            runBuffer.append(frame)
        }
        flushRun()
        stats.afterBurstDedupe = deduped.count

        // 3. Density sampling: at most `perMonthKeep` best-quality frames per
        //    calendar month. Uses only calendar components, so callers pass a
        //    fixed calendar for reproducibility.
        guard config.perMonthKeep > 0 else {
            finalise(deduped)
            return CurationResult(frames: deduped, rejected: rejected, stats: stats)
        }
        var bucketBest: [String: [Frame]] = [:]
        for frame in deduped {
            let bucket = monthKey(frame.dateUNIX, calendar: calendar)
            bucketBest[bucket, default: []].append(frame)
        }
        let final = bucketBest.values
            .map { frames -> [Frame] in
                let top = Array(frames
                    .sorted { $0.quality > $1.quality }
                    .prefix(config.perMonthKeep))
                for loser in frames where !top.contains(where: { $0.id == loser.id }) {
                    bump(.densitySampledOut)
                    rejected[loser] = .densitySampledOut
                }
                return top
            }
            .flatMap { $0 }
            .sorted { $0.dateUNIX < $1.dateUNIX }

        finalise(final)
        return CurationResult(frames: final, rejected: rejected, stats: stats)

        func finalise(_ frames: [Frame]) {
            stats.finalCount = frames.count
            stats.firstDateUNIX = frames.first?.dateUNIX
            stats.lastDateUNIX = frames.last?.dateUNIX
        }
    }

    private static func monthKey(_ unix: Double, calendar: Calendar) -> String {
        let date = Date(timeIntervalSince1970: unix)
        let comps = calendar.dateComponents(in: calendar.timeZone, from: date)
        return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
    }
}
extension FrameCurator {
    /// Inclusive date-range filter (unix seconds; nil bound = unbounded).
    /// Pure; used by CLI --from/--to.
    public static func filterByDate(
        _ frames: [Frame], from: Double?, to: Double?
    ) -> [Frame] {
        frames.filter { frame in
            (from == nil || frame.dateUNIX >= from!)
                && (to == nil || frame.dateUNIX <= to!)
        }
    }

    /// The player's From and To: whole days, both included. A date picker
    /// hands back a hidden time of day along with the day, so ignore it.
    public static func filterByDay(
        _ frames: [Frame], from: Date?, to: Date?,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> [Frame] {
        let start = from.map { calendar.startOfDay(for: $0).timeIntervalSince1970 }
        let end = to.flatMap { calendar.dateInterval(of: .day, for: $0)?.end.timeIntervalSince1970 }
        return frames.filter { frame in
            (start == nil || frame.dateUNIX >= start!)
                && (end == nil || frame.dateUNIX < end!)
        }
    }

    /// Hard-exclude faces whose ZGLASSESTYPE is in `values` (e.g. the
    /// player's "no sunglasses" toggle). Pure.
    public static func excludingGlassesTypes(
        _ frames: [Frame], values: Set<Int>
    ) -> [Frame] {
        guard !values.isEmpty else { return frames }
        return frames.filter { !values.contains($0.glassesType) }
    }
}

/// The age shown over the timeline, for the player and exports alike.
public enum PersonAge {
    /// An average month, for spacing photos out. Ages use the calendar.
    static let monthSeconds: Double = 30.44 * 86_400

    /// "14" from age 2 up; "0y 7m"-style below that (months read better for
    /// babies). nil before the day of birth.
    ///
    /// Counts calendar days, so the age changes on the birthday itself. The
    /// time of day is ignored: a birthday carries whatever time it was set
    /// with.
    public static func label(
        birthday: Double, date: Double,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> String? {
        let born = calendar.startOfDay(for: Date(timeIntervalSince1970: birthday))
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: date))
        guard day >= born else { return nil }
        let age = calendar.dateComponents([.year, .month], from: born, to: day)
        guard let years = age.year, let months = age.month else { return nil }
        return years < 2 ? "\(years)y \(months)m" : "\(years)"
    }
}

public extension Frame {
    /// Placeholder frame for path/cache helpers that only need the UUID.
    static func stub(faceUUID: String) -> Frame {
        Frame(
            facePK: 0, faceUUID: faceUUID, assetPK: 0, assetUUID: "",
            dateUNIX: 0, centerX: 0, centerY: 0, size: 0,
            roll: 0, yaw: 0, quality: 0,
            glassesType: 0, eyesState: 0, gazeType: 0, smileType: 0,
            orientation: 1, pixelWidth: 0, pixelHeight: 0, gazeAngle: nil)
    }
}

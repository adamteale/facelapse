import Darwin
import Foundation

/// `relit-<target>/bake-state-<pk>.json`, written by tools/relight_tier.py.
/// The rules here mirror tools/bake_state.py; change them together.
public struct RelitBakeState: Decodable, Equatable, Sendable {
    public let pk: Int64
    public let target: String
    public let total: Int
    public let done: Int
    public let bwGuarded: Int?
    public let recipe: String?
    /// Only means "the bake never finished". Whether it is still alive is
    /// the lock's call — see `live(in:)`.
    public let running: Bool
    public let pid: Int32?
    /// Unix time the tier switched to `recipe`. nil in older state files.
    public let recipeSince: Double?
    /// Photos this light can't be made for: black and white, or no readable
    /// face.
    public let unlit: Set<String>?
    /// The bake makes only what the light chooser asks for.
    public let wantedOnly: Bool?

    private enum CodingKeys: String, CodingKey {
        case pk, target, total, done, recipe, running, pid, unlit
        case wantedOnly = "wanted_only"
        case bwGuarded = "bw_guarded"
        case recipeSince = "recipe_since"
    }

    public static func load(from url: URL) -> RelitBakeState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RelitBakeState.self, from: data)
    }

    public static func load(cache: URL, target: String, personPK: Int64) -> RelitBakeState? {
        load(from: cache
            .appendingPathComponent("relit-\(target)", isDirectory: true)
            .appendingPathComponent("bake-state-\(personPK).json", isDirectory: false))
    }

    /// Whether a relit file was baked under `recipe`. The state's recipe
    /// name is stamped when a bake starts, so it can't vouch for files an
    /// interrupted or timeline-scoped sweep never reached — those are older
    /// than `recipeSince`.
    public func isCurrent(_ file: URL, recipe: String) -> Bool {
        guard self.recipe == recipe,
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let written = attributes[.modificationDate] as? Date
        else { return false }
        return written.timeIntervalSince1970 >= (recipeSince ?? 0)
    }

    // MARK: - Photos being looked at

    /// `relit-wanted.json`: a bake re-reads it before every photo and makes
    /// these first, in the light asked for, whatever else it is making.
    public struct Wanted: Codable, Equatable, Sendable {
        public struct Photo: Codable, Hashable, Sendable {
            public let uuid, light: String
            public init(uuid: String, light: String) {
                self.uuid = uuid
                self.light = light
            }
        }
        public let pk: Int64
        /// Most wanted first.
        public let photos: [Photo]
        /// More may follow: keep the model loaded for a moment.
        public let stay: Bool

        public init(pk: Int64, photos: [Photo], stay: Bool) {
            self.pk = pk
            self.photos = photos
            self.stay = stay
        }

        public static func url(in cache: URL) -> URL {
            cache.appendingPathComponent("relit-wanted.json", isDirectory: false)
        }

        public func write(to cache: URL) throws {
            try JSONEncoder().encode(self).write(to: Self.url(in: cache), options: .atomic)
        }
    }

    // MARK: - Liveness

    /// Pid of the one bake running on this machine, for any person. The bake
    /// holds a lock the kernel drops when it dies, so a killed bake can
    /// never look alive. F_GETLK only asks; it never takes the lock.
    public static func livePID(cache: URL) -> Int32? {
        let fd = open(cache.appendingPathComponent("relit-bake.lock").path, O_RDWR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        guard fcntl(fd, F_GETLK, &query) == 0,
              query.l_type != Int16(F_UNLCK) else { return nil }
        return query.l_pid
    }

    /// Progress of the running bake, whoever it is for. nil when nothing is
    /// running, and briefly at startup before the bake's first state write.
    public static func live(in cache: URL) -> RelitBakeState? {
        guard let pid = livePID(cache: cache) else { return nil }
        let fm = FileManager.default
        let tiers = (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        for tier in tiers where tier.lastPathComponent.hasPrefix("relit-") {
            let files = (try? fm.contentsOfDirectory(at: tier, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix("bake-state-")
                && file.pathExtension == "json" {
                if let state = load(from: file), state.running, state.pid == pid {
                    return state
                }
            }
        }
        return nil
    }
}

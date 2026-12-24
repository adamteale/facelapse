import Foundation

/// How fast a timeline runs and how much of each photo's time goes to
/// blending into the next. The player, the exporter and the CLI all take
/// their tempo from here.
public struct Pacing: Codable, Equatable {
    /// Speeds the controls can reach.
    public static let speedRange = 1.0...30.0
    /// Above 1.8 the kernel would need more than three live photos.
    public static let fadeRange = 0.0...1.8

    /// A quarter of a second per photo: long enough to see a face change.
    public private(set) var photosPerSecond: Double = 4
    /// Blend time as a share of one photo's time. 0 = the shortest blend,
    /// 1 = always moving, above 1 = three photos overlap. A share rather than
    /// a length in seconds, so slowing down lengthens the morphs too.
    public private(set) var fade: Double = 1
    /// Total length to hold as photos come and go; nil = hold the speed.
    public private(set) var targetDuration: Double?

    public init() {}

    /// Tempo saved before 2026-12-23, as speed and fade in 60 Hz frames. The
    /// blend share is kept as it looked. The speed is capped: it came from
    /// squeezing the timeline into a fixed number of seconds, which left two
    /// or three video frames per photo. That fixed length goes with it.
    public init(legacySpeed: Double?, legacyFadeFrames: Double?) {
        guard let legacySpeed else { return }
        setFade((legacyFadeFrames ?? 3) * legacySpeed / 60)
        setSpeed(min(photosPerSecond, legacySpeed))
    }

    /// The fade in 60 Hz display frames, as `TemporalBlend.halfWidth` takes it.
    public var fadeFrames: Double { fade * 60 / photosPerSecond }
    public var fadeSeconds: Double { fade / photosPerSecond }

    /// Seconds from the first photo to the last.
    public func duration(count: Int) -> Double {
        Double(max(1, count - 1)) / photosPerSecond
    }

    /// Choosing a speed lets go of any fixed length.
    public mutating func setSpeed(_ speed: Double) {
        photosPerSecond = Self.clamp(speed, Self.speedRange)
        targetDuration = nil
    }

    public mutating func setFade(_ share: Double) {
        fade = Self.clamp(share, Self.fadeRange)
    }

    /// Choosing a length sets the speed, now and as photos come and go.
    public mutating func setDuration(_ seconds: Double, count: Int) {
        targetDuration = max(0.5, seconds)
        refit(count: count)
    }

    /// Re-derive the speed for a new photo count, if a length is held.
    public mutating func refit(count: Int) {
        guard let targetDuration, count > 1 else { return }
        photosPerSecond = Self.clamp(Double(count - 1) / targetDuration, Self.speedRange)
    }

    private static func clamp(_ x: Double, _ range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, x))
    }
}

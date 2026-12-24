import Accelerate
import Foundation

/// Tunable weights for smooth-path selection (S4). All costs are
/// dimensionless and additive; lower = better. Defaults are set so pose
/// continuity outweighs marginal quality gains — the point of S4 is
/// seamlessness, not prettier stills.
public struct SmoothPathConfig: Sendable, Equatable {
    public init() {}

    // MARK: Local (per-frame) costs

    /// cost = w × (1 − quality), quality being Apple's 0–1 face score.
    public var wQuality: Double = 1.0
    /// Added when eyesState == 1 (closed/squinting). eyesState 0 junk
    /// placeholders never reach the DP (quality ≤ 0 guard).
    public var eyesClosedPenalty: Double = 0.6
    /// Scaled by a graded away-from-camera factor:
    /// gaze 1 → 0, 2 → 0.25, 4 → 0.5, 5 → 0.75, 3/unknown → 1.0
    /// (empirical mapping; 3 is the worst look-away).
    public var gazeAwayPenalty: Double = 0.5
    /// × |log(size / medianSize)|, for photos without a FaceLook (which
    /// measures sharpness and face shape directly).
    public var wSizeDeviation: Double = 0.8

    /// × min(1, |eyeGazeOffset| / 0.25) — penalizes at-camera faces whose
    /// EYES look away (from GazeAnalysis pupil geometry; Apple computes no
    /// eye data for at-camera faces). Only applied for faces present in the
    /// caller-supplied eyeStats map; 0.25 offset saturates.
    public var wEyesOffCamera: Double = 0.4
    /// × max(0, squintOpennessFloor − openness) / squintOpennessFloor —
    /// penalizes SQUINTED eyes (eye aspect ratio from the same
    /// GazeAnalysis.eyeStats landmark pass: lids pulled down toward the
    /// corner axis). Only applied for faces present in the caller-supplied
    /// eyeStats map; fully squinted (openness 0) saturates.
    public var wSquint: Double = 0.35
    /// Openness floor below which eyes count as squinted — calibrated to
    /// ≈ the 10th percentile of the real-crop eyeOpenness distribution
    /// (p10 = 0.092 over 400 cached crops; median 0.137, max 0.219), so
    /// visibly squinted/blinky faces sit beneath it.
    public var squintOpennessFloor: Double = 0.09
    /// × how far a photo's sharpness falls below the person's median (0…1).
    /// Apple's quality score says next to nothing about focus.
    public var wBlur: Double = 1.0
    /// × how far the eyes are closed, from the dense landmarks (0…1).
    public var wEyesClosing: Double = 0.6
    /// × degrees of head turn, and of nod away from the person's usual.
    public var wTurn: Double = 0.02
    public var wNod: Double = 0.015
    /// Added when a photo has no FaceLook or no landmarks, so that not
    /// knowing never beats knowing.
    public var unknownLook: Double = 0.3
    /// Per-frame selection bonus (faceUUID → subtracted from localCost).
    /// The user's month-stack pins: a large bonus (10 ≫ any cost term)
    /// makes the pinned frame win its bin outright — "use THIS image for
    /// this month" — while still paying honest transition costs against
    /// its neighbours. Pure data; no special-casing in the DP.
    public var perFrameBonus: [String: Double] = [:]
    /// Even pacing: slice the full time span into equal-duration slots
    /// instead of calendar months — a linear pass through time. Dense eras
    /// (months of near-daily shots) get the same per-slot share as sparse
    /// ones, killing era overweighting. Empty slots (gaps with no photos)
    /// are skipped — the timeline only advances where photos exist.
    /// Library default false (calendar months); the player opts in.
    public var evenPacing: Bool = false

    /// Apple ZGLASSESTYPE values treated as sunglasses (used by the

    /// player's hard "no sunglasses" filter, not the DP cost).
    public static let defaultSunglassesValues: Set<Int> = [2]

    // MARK: Transition costs (between consecutive chosen frames)

    /// × |Δyaw| in radians.
    public var wYaw: Double = 1.2
    /// × |Δroll| in radians.
    public var wRoll: Double = 0.8
    /// Added per changed field among glassesType / smileType / eyesState.
    /// Semantics of the enum values are unknown; *changes* are what jar.
    public var stateFlipPenalty: Double = 0.2
    /// × distance between light patterns, in stops (FaceLook.light).
    public var wLight: Double = 0.45
    /// × typical feature movement in pixels between the two crops.
    public var wShape: Double = 0.1
    /// × change in smile width (~0.2 from neutral to broad).
    public var wSmile: Double = 2.5
    /// Stand-in light and shape costs when either side is unmeasured: about
    /// what two random photos of a person differ by.
    public var unknownLight: Double = 0.7
    public var unknownShape: Double = 1.2
    /// × how much closer than half a slot two consecutive photos are, so the
    /// path doesn't pair up near-identical shots across a slot boundary.
    public var wCrowding: Double = 1.0
    /// × min(1, cropOverhang) — penalizes frames whose canonical crop window
    /// would hang past the source image edges (CIAffineClamp/mirror-pad
    /// territory: wedgy or reflected content). 0 disables; user-controlled
    /// via the player's "oob" slider.
    public var wOutOfFrame: Double = 0

    // MARK: Structure

    /// Time-bin width in calendar months. The DP emits exactly one frame per
    /// non-empty bin — applying the smooth path supersedes `perMonthKeep`
    /// density sampling (bursts collapse naturally into their bin).
    public var binMonths: Int = 1
    /// Candidates kept per bin after local-cost pruning (Viterbi beam width).
    public var beam: Int = 24
    /// Even pacing: how many photos to aim for. nil = as many slots as there
    /// are candidates.
    public var targetCount: Int?
}

/// S4 smooth-path curation: a Viterbi/DP over time-binned candidate frames
/// that picks the sequence minimising local quality cost + transition
/// (tilt/expression/light continuity) cost. Pure and deterministic — no I/O.
///
/// Intended position in the pipeline: AFTER hard filters and AFTER the
/// materialized/cache-available filter, i.e. the DP chooses among frames the
/// player can actually show. As materialization lands more frames, re-running
/// the DP may swap in a globally smoother path (the live playlist rebind
/// already supports this).
public enum SmoothPath {
    public struct Result: Sendable, Equatable {
        /// Chosen path, chronological oldest → newest (one per non-empty bin).
        public let frames: [Frame]
        /// Total local + transition cost of the chosen path.
        public let totalCost: Double
        /// Number of non-empty time bins (== frames.count).
        public let binCount: Int
        /// Candidates that entered the DP (after the junk guard).
        public let candidateCount: Int
    }

    /// Grade an Apple gaze enum into 0 (at camera) … 1 (fully away),
    /// per the empirical ordering 1 < 2 < 4 < 5 < 3.
    static func gazeGrade(_ gazeType: Int) -> Double {
        switch gazeType {
        case 1: return 0.0
        case 2: return 0.25
        case 4: return 0.5
        case 5: return 0.75
        default: return 1.0   // 3 and unknown/unanalyzed values
        }
    }

    /// Fraction (0…∞, capped ~1 by callers) of the canonical crop window
    /// that would extend past the source image edges, estimated from the
    /// DB-rect geometry (same model as FaceAligner.alignFromDatabaseRect).
    /// 0 = fully in bounds. Vision-aligned frames differ slightly, but this
    /// is close enough for cost ranking.
    public static func cropOverhang(_ frame: Frame) -> Double {
        let W = Double(frame.pixelWidth), H = Double(frame.pixelHeight)
        guard W > 0, H > 0 else { return 1 }
        let s: Double = 512.0, tEye = 0.24 * s   // classic canonical inter-eye
        // DB-rect eye points, top-left space (y-down).
        let cx = frame.centerX * W, cyBL = frame.centerY * H
        let radius = frame.size / 2 * max(W, H)
        let eyeHalf = radius * 0.75, upOff = radius * 0.25
        let th = frame.roll
        let lUp = (cx - eyeHalf * cos(th) - upOff * sin(th),
                   cyBL - eyeHalf * sin(th) + upOff * cos(th))
        let rUp = (cx + eyeHalf * cos(th) - upOff * sin(th),
                   cyBL + eyeHalf * sin(th) + upOff * cos(th))
        let srcL = (lUp.0, H - lUp.1), srcR = (rUp.0, H - rUp.1)
        let d = hypot(srcR.0 - srcL.0, srcR.1 - srcL.1)
        guard d > 1 else { return 1 }
        let k = tEye / d                          // output→source scale
        let theta = -atan2(srcR.1 - srcL.1, srcR.0 - srcL.0)
        let tL = (0.5 * s - tEye / 2, 0.55 * s)   // target left eye, device y
        let ct = cos(theta), st = sin(theta)
        var minX = Double.infinity, maxX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        for (ox, oy) in [(0.0, 0.0), (s, 0.0), (s, s), (0.0, s)] {
            let dx = (ox - tL.0) / k, dy = (oy - tL.1) / k
            let x = srcL.0 + dx * ct - dy * st
            let y = srcL.1 + dx * st + dy * ct
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
        let over = max(0, -minX, maxX - W, -minY, maxY - H)
        return over * k / s                     // as fraction of crop width
    }

    public static func select(
        _ candidates: [Frame],
        looks: [String: FaceLook] = [:],
        eyeStats: [String: GazeAnalysis.EyeStats] = [:],
        config: SmoothPathConfig = SmoothPathConfig(),
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> Result {
        // Junk guard: ZQUALITY ≤ 0 marks unanalyzed placeholders (all
        // metadata zeroed) — reject regardless of other fields.
        let usable = candidates.filter { $0.quality > 0 }.sorted {
            ($0.dateUNIX, $0.faceUUID) < ($1.dateUNIX, $1.faceUUID)
        }
        guard !usable.isEmpty else {
            return Result(frames: [], totalCost: 0, binCount: 0, candidateCount: 0)
        }

        func median(_ values: [Double]) -> Double {
            values.isEmpty ? 0 : values.sorted()[values.count / 2]
        }
        let known = usable.compactMap { looks[$0.faceUUID] }
        let typical = Typical(
            size: median(usable.map(\.size)),
            sharpness: median(known.map(\.sharpness)),
            pitch: median(known.filter { $0.shape != nil }.map(\.pitch)))

        let (binned, slotSeconds) = bins(usable, config: config, calendar: calendar)
        let bins = splittingPins(binned, pinned: config.perFrameBonus)

        // Local cost + per-bin beam pruning (deterministic tie-break).
        var beams: [[Candidate]] = []
        for binFrames in bins {
            let scored = binFrames.map { frame -> Candidate in
                let look = looks[frame.faceUUID]
                return Candidate(frame: frame, look: look, local: localCost(
                    frame, look: look, typical: typical, config: config,
                    anyLooks: !known.isEmpty, eyeStats: eyeStats[frame.faceUUID]))
            }
            beams.append(Array(scored.sorted {
                ($0.local, $0.frame.dateUNIX, $0.frame.faceUUID)
                    < ($1.local, $1.frame.dateUNIX, $1.frame.faceUUID)
            }.prefix(max(1, config.beam))))
        }

        // Viterbi forward pass.
        let n = beams.count
        var dp = beams[0].map(\.local)
        var parent = [[Int]](repeating: [Int](repeating: 0, count: beams[0].count), count: n)
        for b in 1..<n {
            var next = [Double](repeating: .infinity, count: beams[b].count)
            var par = [Int](repeating: 0, count: beams[b].count)
            for i in 0..<beams[b].count {
                var best = Double.infinity
                var bestJ = 0
                for j in 0..<beams[b - 1].count {
                    let c = dp[j] + transition(
                        beams[b - 1][j], beams[b][i],
                        slotSeconds: slotSeconds, config: config)
                    if c < best { best = c; bestJ = j }
                }
                next[i] = beams[b][i].local + best
                par[i] = bestJ
            }
            dp = next
            parent[b] = par
        }

        // Backtrack from the cheapest end state.
        var idx = 0
        for i in 1..<dp.count where dp[i] < dp[idx] { idx = i }
        var path = [Int](repeating: 0, count: n)
        path[n - 1] = idx
        for b in stride(from: n - 1, to: 0, by: -1) {
            path[b - 1] = parent[b][path[b]]
        }

        let frames = (0..<n).map { beams[$0][path[$0]].frame }
        return Result(
            frames: frames,
            totalCost: dp[path[n - 1]],
            binCount: n,
            candidateCount: usable.count)
    }

    /// The timeline for a set of photos, as the player and `export` build it.
    /// `curation` decides how many photos to show; every photo that passes
    /// its quality and pose limits (or is pinned) can be the one shown.
    public static func timeline(
        from frames: [Frame],
        curation: CurationConfig,
        looks: [String: FaceLook] = [:],
        eyeStats: [String: GazeAnalysis.EyeStats] = [:],
        config: SmoothPathConfig = SmoothPathConfig(),
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> Result {
        let sampled = FrameCurator.curate(frames, config: curation, calendar: calendar).frames
            .filter { $0.quality > 0 }
        var config = config
        config.targetCount = bins(sampled, config: config, calendar: calendar).bins.count
        let passing = Set(FrameCurator.hardFiltered(frames, config: curation).map(\.faceUUID))
        return select(
            frames.filter {
                passing.contains($0.faceUUID) || config.perFrameBonus[$0.faceUUID] != nil
            },
            looks: looks, eyeStats: eyeStats, config: config, calendar: calendar)
    }

    // MARK: - Time bins

    /// Non-empty time bins in order, and the nominal length of one.
    /// `frames` must be sorted by date.
    static func bins(
        _ frames: [Frame], config: SmoothPathConfig, calendar: Calendar
    ) -> (bins: [[Frame]], seconds: Double) {
        guard let first = frames.first?.dateUNIX, let last = frames.last?.dateUNIX
        else { return ([], 0) }
        guard config.evenPacing else {
            // Calendar months (bins of `binMonths` via months-since-epoch).
            let grouped = Dictionary(grouping: frames) {
                binKey($0.dateUNIX, months: config.binMonths, calendar: calendar)
            }
            return (grouped.sorted { $0.key < $1.key }.map(\.value),
                    PersonAge.monthSeconds * Double(max(1, config.binMonths)))
        }
        // Even pacing: equal-duration slots spanning first → last. Empty ones
        // emit nothing, so a span with gaps needs more slots than photos:
        // take the finest slicing that still fits the target.
        func width(_ slots: Int) -> Double { max(1, (last - first) / Double(slots)) }
        func slot(_ frame: Frame, _ slots: Int) -> Int {
            min(slots - 1, Int((frame.dateUNIX - first) / width(slots)))
        }
        func occupied(_ slots: Int) -> Int {
            var count = 0, previous = -1
            for frame in frames {
                let s = slot(frame, slots)
                if s != previous { count += 1; previous = s }
            }
            return count
        }
        var slots = max(1, frames.count)
        if let target = config.targetCount, target > 0, target < slots {
            let most = slots
            slots = target
            while slots < most, occupied(slots + 1) <= target { slots += 1 }
        }
        let grouped = Dictionary(grouping: frames) { slot($0, slots) }
        return (grouped.sorted { $0.key < $1.key }.map(\.value), width(slots))
    }

    /// Two pinned photos in one bin each get a bin of their own: both were
    /// asked for. The bin is cut halfway between them.
    private static func splittingPins(
        _ bins: [[Frame]], pinned: [String: Double]
    ) -> [[Frame]] {
        guard !pinned.isEmpty else { return bins }
        return bins.flatMap { bin -> [[Frame]] in
            let pins = bin.filter { pinned[$0.faceUUID] != nil }
            guard pins.count > 1 else { return [bin] }
            var parts = [[Frame]](repeating: [], count: pins.count)
            var part = 0
            for frame in bin {
                if pinned[frame.faceUUID] != nil {
                    part = pins.firstIndex { $0.faceUUID == frame.faceUUID }!
                } else if part + 1 < pins.count,
                          frame.dateUNIX > (pins[part].dateUNIX + pins[part + 1].dateUNIX) / 2 {
                    part += 1
                }
                parts[part].append(frame)
            }
            return parts
        }
    }

    // MARK: - Cost model

    struct Candidate {
        let frame: Frame
        let look: FaceLook?
        let local: Double
    }

    /// The person's medians, which "unusual" is measured against.
    struct Typical { let size, sharpness, pitch: Double }

    static func localCost(
        _ frame: Frame, look: FaceLook?, typical: Typical, config: SmoothPathConfig,
        anyLooks: Bool, eyeStats: GazeAnalysis.EyeStats? = nil
    ) -> Double {
        var cost = config.wQuality * (1.0 - min(1.0, max(0.0, frame.quality)))
        if frame.eyesState == 1 { cost += config.eyesClosedPenalty }
        // Away-face cost: use Apple's measured |ZGAZEANGLE| when present
        // (30° off beats 170° off), else fall back to the type-derived grade.
        let awayGrade: Double
        if let angle = frame.gazeAngle {
            awayGrade = min(1.0, abs(angle) / 180.0)
        } else {
            awayGrade = gazeGrade(frame.gazeType)
        }
        cost += config.gazeAwayPenalty * awayGrade
        // Eyes-off-camera (at-camera faces only — Apple's blind spot).
        if config.wEyesOffCamera > 0, let offset = eyeStats?.offset {
            cost += config.wEyesOffCamera * min(1.0, abs(offset) / 0.25)
        }
        // Squinted eyes (same landmark pass as the offset above).
        if config.wSquint > 0, config.squintOpennessFloor > 0, let openness = eyeStats?.openness {
            cost += config.wSquint * max(0.0, config.squintOpennessFloor - openness)
                / config.squintOpennessFloor
        }
        if let look {
            if typical.sharpness > 0 {
                cost += config.wBlur * min(1, max(0, 1 - look.sharpness / typical.sharpness))
            }
            if look.shape != nil {
                cost += config.wEyesClosing * min(1, max(0, (0.22 - look.eyesOpen) / 0.15))
                cost += config.wTurn * abs(look.yaw) + config.wNod * abs(look.pitch - typical.pitch)
            } else {
                cost += config.unknownLook
            }
        } else {
            if anyLooks { cost += 2 * config.unknownLook }
            if typical.size > 0, frame.size > 0 {
                cost += config.wSizeDeviation * abs(log(frame.size / typical.size))
            }
        }
        if config.wOutOfFrame > 0 {
            cost += config.wOutOfFrame * min(1.0, cropOverhang(frame))
        }
        cost -= config.perFrameBonus[frame.faceUUID, default: 0]
        return cost
    }

    static func transition(
        _ a: Candidate, _ b: Candidate, slotSeconds: Double, config: SmoothPathConfig
    ) -> Double {
        var cost = a.frame.glassesType != b.frame.glassesType ? config.stateFlipPenalty : 0
        if slotSeconds > 0 {
            let gap = (b.frame.dateUNIX - a.frame.dateUNIX) / slotSeconds
            cost += config.wCrowding * max(0, 1 - 2 * gap)
        }
        if let la = a.look, let lb = b.look {
            cost += config.wLight * distance(la.light, lb.light)
        } else {
            cost += config.unknownLight
        }
        if let sa = a.look?.shape, let sb = b.look?.shape {
            // Root-mean-square movement per feature.
            cost += config.wShape * distance(sa, sb) / Double(sa.count / 2).squareRoot()
            cost += config.wSmile * abs(a.look!.smile - b.look!.smile)
        } else {
            // Only Apple's coarse pose and states to go by.
            cost += config.unknownShape
            cost += config.wYaw * abs(b.frame.yaw - a.frame.yaw)
                + config.wRoll * abs(b.frame.roll - a.frame.roll)
            if a.frame.smileType != b.frame.smileType { cost += config.stateFlipPenalty }
            if a.frame.eyesState != b.frame.eyesState { cost += config.stateFlipPenalty }
        }
        return cost
    }

    private static func distance(_ a: [Float], _ b: [Float]) -> Double {
        Double(vDSP.distanceSquared(a, b)).squareRoot()
    }

    /// Month index since year 0, divided by bin width — a stable integer key
    /// that keeps calendar/timezone semantics in the Calendar parameter.
    static func binKey(_ unix: Double, months: Int, calendar: Calendar) -> Int {
        let comps = calendar.dateComponents(
            [.year, .month], from: Date(timeIntervalSince1970: unix))
        let monthIndex = (comps.year ?? 0) * 12 + (comps.month ?? 1) - 1
        return max(1, months) > 1 ? monthIndex / max(1, months) : monthIndex
    }
}

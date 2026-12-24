import Foundation
import CoreGraphics

/// Temporal weighted-mix kernel shared by the player (MetalTimelapseRenderer)
/// and the exporter — parity by construction (the ExporterFadeParityTests
/// pin the relationship).
///
/// The 2026-10-11 "never a single image" design: every displayed
/// moment is a weighted mix of neighboring playlist frames rather than one
/// held frame. A raised-cosine kernel of half-width L (playlist-slot units)
/// is centered on the continuous play position; frames within L slots get
/// weight, up to 3 frames for L ≤ 1.9.
///
/// Fade knob mapping: the player's `fadeFrames` setting is in 60 Hz display
/// frames; L = fadeFrames / displayFramesPerPlaylistFrame (capped 1.9).
/// L = 1.0 (fade 6 at 10 faces/s) ⇒ always ≥2 frames mixed, never solo;
/// L > 1.5 mixes 3 frames.
public enum TemporalBlend {
    /// Weights for continuous position `t` over `count` frames.
    /// Returns only nonzero entries, normalized to sum 1, sorted by weight
    /// descending. `halfWidth` is the kernel support in slot units (≤1.9).
    public static func weights(
        position t: Double, count: Int, halfWidth L: Double
    ) -> [(index: Int, weight: Double)] {
        guard count > 0 else { return [] }
        guard count > 1, L > 0.001 else {
            let idx = min(count - 1, max(0, Int(t.rounded(.down))))
            return [(idx, 1.0)]
        }
        let center = Int(t.rounded(.down))
        var raw: [(index: Int, weight: Double)] = []
        for k in max(0, center - 2)...min(count - 1, center + 2) {
            let d = abs(t - Double(k))
            guard d < L else { continue }
            let w = 0.5 + 0.5 * cos(.pi * d / L)
            if w > 0.001 { raw.append((k, w)) }
        }
        if raw.isEmpty {
            let idx = min(count - 1, max(0, center))
            return [(idx, 1.0)]
        }
        let sum = raw.reduce(0.0) { $0 + $1.weight }
        let norm = raw.map { (index: $0.index, weight: $0.weight / sum) }
            .sorted { $0.weight > $1.weight }
        return norm
    }

    /// Fade-knob → kernel half-width mapping. `fadeFrames` (60 Hz display
    /// frames) maps to the legacy fade length in slots `f = fade·cps/60`
    /// (uncapped, soft-capped 1.8); the kernel half-width is (1+f)/2 so the
    /// TWO-FRAME OVERLAP DURATION (2L−1) equals the legacy fade length —
    /// fade 3 ⇒ L 0.75, fade 6 ⇒ L 0.95 (never solo), fade 12 ⇒ L 1.45
    /// (3-frame zones). Player and exporter MUST use this same mapping.
    public static func halfWidth(
        fadeFrames: Double, contentFPS: Double
    ) -> Double {
        let f = min(1.8, fadeFrames * contentFPS / 60.0)
        return (1.0 + f) / 2.0
    }

    /// Progress of the transition between the two highest-weighted frames
    /// (0 = fully on the dominant frame, 1 = fully on the second) — the
    /// mesh-morph parameter for the dominant pair.
    public static func pairProgress(_ ws: [(index: Int, weight: Double)]) -> Double {
        guard ws.count >= 2 else { return 0 }
        let a = ws[0].weight, b = ws[1].weight
        let sum = a + b
        guard sum > 1e-9 else { return 0 }
        return min(1.0, max(0.0, b / sum))
    }
}

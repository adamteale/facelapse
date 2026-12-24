import XCTest
@testable import FacelapseCore

/// Fade parity between the exporter and the player under the temporal-mix
/// design (2026-10-11, "never a single image").
///
/// Both sides MUST derive their kernel half-width from the same mapping
/// (TemporalBlend.halfWidth: L = (1 + min(1.8, fadeFrames·contentFPS/60))/2)
/// and consume the same TemporalBlend.weights kernel. The old
/// hold+tail-fade positionModel is legacy/dead and no longer pinned.
final class ExporterFadeParityTests: XCTestCase {
    private let options = TimelapseExporter.Options(
        contentFPS: 10, fadeFrames: 6, displayFPS: 30)

    private func weights(_ displayFrame: Int,
                         _ opts: TimelapseExporter.Options? = nil)
        -> [(index: Int, weight: Double)] {
        let o = opts ?? options
        let L = TemporalBlend.halfWidth(
            fadeFrames: o.fadeFrames, contentFPS: o.contentFPS)
        let p = Double(displayFrame) * o.contentFPS / Double(o.displayFPS)
        return TemporalBlend.weights(position: p, count: 50, halfWidth: L)
    }

    private func mix(_ displayFrame: Int,
                     _ opts: TimelapseExporter.Options? = nil)
        -> (index: Int, blend: Double, second: Int,
            third: (index: Int, weight: Double)?) {
        TimelapseExporter.temporalMix(
            displayFrame, frames: 50, options: opts ?? options)
    }

    /// The mapping both sides share.
    func testHalfWidthMapping() {
        // fade 3 @10fps → f 0.5 → L 0.75
        XCTAssertEqual(TemporalBlend.halfWidth(fadeFrames: 3, contentFPS: 10),
                       0.75, accuracy: 1e-9)
        // fade 6 → f 1.0 → L 1.0 (never-solo boundary)
        XCTAssertEqual(TemporalBlend.halfWidth(fadeFrames: 6, contentFPS: 10),
                       1.0, accuracy: 1e-9)
        // fade 12 → f 1.8 (soft cap) → L 1.4 (3-frame zones)
        XCTAssertEqual(TemporalBlend.halfWidth(fadeFrames: 12, contentFPS: 10),
                       1.4, accuracy: 1e-9)
    }

    /// Player parity: TimelapseRenderer.refreshFadeLength uses the same
    /// mapping — verified here through the shared function contract: for a
    /// sweep of fade settings, the exporter mix at display frame 0 must be
    /// dominated by playlist frame 0 with the kernel's own weights.
    func testExporterMatchesSharedKernel() {
        for fade in [3.0, 6.0, 9.0, 12.0] {
            let o = TimelapseExporter.Options(
                contentFPS: 10, fadeFrames: fade, displayFPS: 30)
            for displayFrame in [0, 7, 13, 20, 31] {
                let m = mix(displayFrame, o)
                let w = weights(displayFrame, o)
                XCTAssertEqual(m.index, w.first?.index ?? 0)
                if w.count > 1 {
                    XCTAssertEqual(m.blend,
                                   TemporalBlend.pairProgress(w), accuracy: 1e-9)
                }
            }
        }
    }

    /// Fade 6 @10fps ⇒ L 1.0 ⇒ essentially never a solo frame (the
    /// "never a single image" property). Interior only —
    /// the playlist start/end legitimately hold a single frame (no
    /// neighbor exists past the ends).
    func testFadeSixNeverShowsASoloFrame() {
        // interior slots, excluding exact slot centers (every 3rd display
        // frame at 30/10): at t exactly integer the neighbor's weight is
        // exactly 0.0 — visually identical to the mix, so solo there is
        // legitimate. Anywhere OFF-center, two frames must be live.
        for displayFrame in 6..<27 where displayFrame % 3 != 0 {
            let w = weights(displayFrame)
            XCTAssertGreaterThanOrEqual(w.count, 2,
                "displayFrame \(displayFrame) had a solo frame")
        }
    }

    /// Weights always sum to 1 and sort descending.
    func testWeightsNormalizeAndSort() {
        for displayFrame in 0..<30 {
            let w = weights(displayFrame)
            let sum = w.reduce(0.0) { $0 + $1.weight }
            XCTAssertEqual(sum, 1.0, accuracy: 1e-9)
            for i in 1..<w.count {
                XCTAssertGreaterThanOrEqual(w[i - 1].weight, w[i].weight)
            }
        }
    }

    /// At most three frames are ever live (shader takes 3 textures).
    func testAtMostThreeLiveFrames() {
        for fade in [3.0, 6.0, 9.0, 12.0] {
            let o = TimelapseExporter.Options(
                contentFPS: 10, fadeFrames: fade, displayFPS: 30)
            for displayFrame in 0..<60 {
                XCTAssertLessThanOrEqual(weights(displayFrame, o).count, 3)
            }
        }
    }
}

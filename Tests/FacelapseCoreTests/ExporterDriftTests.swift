import CoreGraphics
import XCTest
@testable import FacelapseCore

/// Pure-math coverage for `TimelapseExporter.cameraRect` — the exporter's
/// camera-drift source rect (same drift constants as the player's shader).
/// The full export path itself has no test-target coverage (AVAssetWriter);
/// these tests pin the geometry: in-bounds sampling, window size, pan
/// bounds, and determinism.
final class ExporterDriftTests: XCTestCase {
    private let size = CGSize(width: 512, height: 512)

    /// Tolerance for pixel math on a 512 px canvas (relative double noise).
    private let eps = 1e-9

    /// The live zoom for a phase, mirroring the documented formula
    /// `zoomBase + 0.02·sin(phase·1.31 + 1)` (player constants).
    private func zoom(_ phase: Double, zoomBase: Double = 1.08) -> Double {
        zoomBase + 0.02 * sin(phase * 1.31 + 1.0)
    }

    private func phases(count: Int = 4096) -> [Double] {
        (0...count).map { Double($0) / Double(count) * 2 * .pi }
    }

    /// The visible window must stay strictly inside the source image at
    /// every phase (sampled inside the crop margin → no seams), for the
    /// shipped zoomBase 1.08 (live zoom ≥ 1.06 > 1.055) and at the 1.055
    /// acceptance threshold.
    func testRectStaysInBoundsAcrossAllPhases() {
        for zoomBase in [1.08, 1.055] {
            for phase in phases() {
                let r = TimelapseExporter.cameraRect(
                    phase: phase, zoomBase: zoomBase, size: size)
                XCTAssertGreaterThanOrEqual(r.minX, -eps, "phase \(phase)")
                XCTAssertGreaterThanOrEqual(r.minY, -eps, "phase \(phase)")
                XCTAssertLessThanOrEqual(r.maxX, size.width + eps, "phase \(phase)")
                XCTAssertLessThanOrEqual(r.maxY, size.height + eps, "phase \(phase)")
            }
        }
    }

    /// The window is a centered `1/zoom` fraction of the source image.
    func testWindowSizeIsSizeOverZoom() {
        for phase in phases(count: 512) {
            let r = TimelapseExporter.cameraRect(phase: phase, size: size)
            let z = zoom(phase)
            XCTAssertEqual(r.width, size.width / z, accuracy: 1e-6, "phase \(phase)")
            XCTAssertEqual(r.height, size.height / z, accuracy: 1e-6, "phase \(phase)")
        }
        // Also holds for a non-square source size.
        let odd = CGSize(width: 1024, height: 768)
        for phase in phases(count: 128) {
            let r = TimelapseExporter.cameraRect(phase: phase, size: odd)
            let z = zoom(phase)
            XCTAssertEqual(r.width, odd.width / z, accuracy: 1e-6)
            XCTAssertEqual(r.height, odd.height / z, accuracy: 1e-6)
        }
    }

    /// Same phase → identical rect (pure function, no Date/random). Also
    /// pins phase-0 properties: panX(0) = 0 keeps the horizontal center
    /// exact, and panY(0) = +0.012 (y-down in the player) appears as the
    /// window center BELOW the image center in CGContext's y-up space.
    func testDeterministic() {
        for phase in [0.0, 0.7, 2.113, 4.5, Double.pi] {
            let a = TimelapseExporter.cameraRect(phase: phase, size: size)
            let b = TimelapseExporter.cameraRect(phase: phase, size: size)
            XCTAssertEqual(a, b)
        }
        let r0 = TimelapseExporter.cameraRect(phase: 0, size: size)
        XCTAssertEqual(r0.midX, size.width / 2, accuracy: eps)
        // Player panY = 0.012·cos(0) = +0.012 → y-up flip → center lower.
        XCTAssertEqual(r0.midY, (0.5 - 0.012) * size.height, accuracy: 1e-6)
        // And the phase-0 zoom is 1.08 + 0.02·sin(1).
        XCTAssertEqual(r0.width, size.width / (1.08 + 0.02 * sin(1.0)), accuracy: 1e-6)
    }

    /// Pan amplitude never exceeds the player's bounds: ±0.018
    /// horizontally, ±0.012 vertically (normalized).
    func testPanBoundsRespected() {
        for phase in phases() {
            let r = TimelapseExporter.cameraRect(phase: phase, size: size)
            XCTAssertLessThanOrEqual(
                abs(r.midX - size.width / 2), 0.018 * size.width + eps,
                "phase \(phase)")
            XCTAssertLessThanOrEqual(
                abs(r.midY - size.height / 2), 0.012 * size.height + eps,
                "phase \(phase)")
        }
    }
}

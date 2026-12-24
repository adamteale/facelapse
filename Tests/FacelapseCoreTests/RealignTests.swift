import XCTest
import CoreGraphics
import ImageIO
@testable import FacelapseCore

/// Guards realignToCanonical: after alignment the eye centers MUST land on
/// the canonical positions. This test failed when the transform mixed
/// pixel-space (y-down) math with a y-up CGContext — the roll correction
/// doubled/inverted and the vertical translation mirrored.
final class RealignTests: XCTestCase {
    func testRealignPlacesEyesOnCanonicalPositions() throws {
        // Real face from the cache (Vision needs a real face; synthetic
        // images have none). Skip-tolerant on fresh machines.
        let cache = CropCache()
        let fm = FileManager.default
        let rawDir = cache.directory.appendingPathComponent("raw", isDirectory: true)
        var picked: (url: URL, points: [CGPoint])?
        for c in (try? fm.contentsOfDirectory(atPath: rawDir.path))?.sorted() ?? [] {
            let d = rawDir.appendingPathComponent(c, isDirectory: true)
            for f in (try? fm.contentsOfDirectory(atPath: d.path))?.sorted() ?? []
            where f.hasSuffix(".jpg") {
                let url = d.appendingPathComponent(f)
                if let pts = cache.cropLandmarks(faceUUID: String(f.dropLast(4))),
                   pts.count == 76 {
                    picked = (url, pts)
                    break
                }
            }
            if picked != nil { break }
        }
        guard let (url, points) = picked else { throw XCTSkip("no cached crops") }
        guard let srcImage = readImage(url.path) else { return XCTFail("unreadable") }

        let canonical = FaceAligner.Canonical()
        let sizeF = CGFloat(canonical.size)
        let targetL = CGPoint(x: canonical.leftEye.x * sizeF,
                              y: canonical.leftEye.y * sizeF)
        let targetR = CGPoint(x: canonical.rightEye.x * sizeF,
                              y: canonical.rightEye.y * sizeF)

        // Eye centers from the source landmarks (same index groups as
        // GazeAnalysis's verified layout).
        func center(_ pts: [CGPoint], _ idx: [Int]) -> CGPoint {
            let p = idx.map { pts[$0] }
            let xs = p.map { $0.x }, ys = p.map { $0.y }
            return CGPoint(x: xs.reduce(0, +) / CGFloat(xs.count),
                           y: ys.reduce(0, +) / CGFloat(ys.count))
        }
        let srcL = center(points, [0, 4, 5, 1, 3, 2])
        let srcR = center(points, [7, 11, 12, 8, 10, 9])

        guard let aligned = FaceAligner.realignToCanonical(image: srcImage) else {
            return XCTFail("realign returned nil")
        }
        guard let outPts = FaceLandmarks.extract(from: aligned),
              outPts.count == points.count else {
            return XCTFail("landmark extraction failed on aligned output")
        }
        let outL = center(outPts, [0, 4, 5, 1, 3, 2])
        let outR = center(outPts, [7, 11, 12, 8, 10, 9])

        print("REALIGN: src eyes L(\(Int(srcL.x)),\(Int(srcL.y))) " +
              "R(\(Int(srcR.x)),\(Int(srcR.y))) → out " +
              "L(\(Int(outL.x)),\(Int(outL.y))) R(\(Int(outR.x)),\(Int(outR.y))) " +
              "target L(\(Int(targetL.x)),\(Int(targetL.y))) R(\(Int(targetR.x)),\(Int(targetR.y)))")
        let tol = sizeF * 0.06
        // Assignment-agnostic: {outL,outR} must hit {targetL,targetR} as a set.
        let straight = hypot(outL.x - targetL.x, outL.y - targetL.y)
            + hypot(outR.x - targetR.x, outR.y - targetR.y)
        let swapped = hypot(outL.x - targetR.x, outL.y - targetR.y)
            + hypot(outR.x - targetL.x, outR.y - targetL.y)
        XCTAssertLessThanOrEqual(min(straight, swapped), tol * 2,
            "eyes must land on the canonical positions (either assignment)")
    }

    private func readImage(_ path: String) -> CGImage? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return img
    }
}

/// Diagnostic + HARD GATE (realign-v2 instrument restored, 2026-10-11):
/// post-realign eye error across the frontal tier, measured with MediaPipe —
/// the SAME instrument that placed the tier (tools/mp_realign.py).
///
/// Instrument lesson: Vision landmarks on neural renders carry constant
/// ~1-inter-eye errors (measured on this tier: +44px down, eyes x-swapped)
/// while MediaPipe reads the same pixels as correctly placed. Measuring
/// with Vision made the CORRECT tier read 124px off everywhere, which is
/// why the original hard gate was softened. The gate returns on the honest
/// instrument: errors are min-assignment SUMS over both eyes; the current
/// tier measures p50 ~9 / p95 ~23 / worst ~25px on a 48-frame sample.
/// Thresholds carry ~2× headroom; the pre-realign-v2 tier (~57px midpoint
/// p50 ≈ 114px+ sums) and any instrument-convention regression fail loud.
extension RealignTests {
    func testDiagnosticFrontalTierEyeError() throws {
        let cache = CropCache()
        let fm = FileManager.default
        let tier = cache.directory.appendingPathComponent("frontal", isDirectory: true)
        var files: [String] = []
        if let e = fm.enumerator(atPath: tier.path) {
            for case let f as String in e where f.hasSuffix(".jpg") {
                files.append(tier.appendingPathComponent(f).path)
            }
        }
        files.sort()
        guard !files.isEmpty else { throw XCTSkip("no frontal tier on disk") }
        guard FrontalRealign.isAvailable else { throw XCTSkip("mediapipe venv unavailable") }

        // Stratified deterministic sample (~40 frames) — robust to tier
        // growth, no full-tier scan in the test suite.
        let step = max(1, files.count / 40)
        let sample = stride(from: 0, to: files.count, by: step).map { files[$0] }
        let listURL = fm.temporaryDirectory
            .appendingPathComponent("facelapse-tier-eyes-\(UUID().uuidString).txt")
        try sample.joined(separator: "\n").write(
            to: listURL, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: listURL) }

        let measureScript = (#filePath as NSString).deletingLastPathComponent
            + "/../../tools/measure_tier_eyes.py"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: FrontalRealign.venvPython)
        proc.arguments = [measureScript, "--list", listURL.path]
        var env = ProcessInfo.processInfo.environment
        env["FACELAPSE_MP_MODEL"] = FrontalRealign.modelPath
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let n = obj["n"] as? Int, n > 0,
              let p50 = obj["p50"] as? Double,
              let p95 = obj["p95"] as? Double,
              let worst = obj["worst"] as? Double
        else {
            let detail = String(data: data.prefix(400), encoding: .utf8) ?? ""
            return XCTFail(
                "mediapipe measure failed (exit \(proc.terminationStatus)): \(detail)")
        }
        print("DIAG: measured \(n)/\(sample.count) | p50 \(String(format: "%.1f", p50))px " +
              "p95 \(String(format: "%.1f", p95))px worst \(String(format: "%.1f", worst))px " +
              "(min-assignment sum, both eyes)")
        // The instrument must actually see faces — a silent all-skipped run
        // must fail, not pass vacuously.
        XCTAssertGreaterThanOrEqual(n * 2, sample.count,
            "mediapipe found faces on too few sampled frames")
        // HARD GATE — the restoration the TODO asked for, on the verified
        // instrument (2× headroom over today's tier).
        XCTAssertLessThanOrEqual(p50, 20,
            "frontal-tier eyes off canonical (p50, mediapipe sum) — realign " +
            "regression or stale tier; re-bake the frontal tier")
        XCTAssertLessThanOrEqual(p95, 40,
            "frontal-tier eye tail too wide (p95, mediapipe sum) — outliers " +
            "adopted past the harvest gate?")
    }

}

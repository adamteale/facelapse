import XCTest
@testable import FacelapseCore

/// TEMP probe: dump Vision landmark labeling consistency across real crops.
/// For each crop: leftEye/rightEye block centroids (indices per GazeAnalysis
/// discovery), whether the labeling is image-consistent (left centroid
/// image-left of right), and contour end-to-end x traversal. Run with:
///   LANDMARK_PROBE_LIST=/tmp/probe-list.txt swift test --filter LandmarkMirrorProbe
final class LandmarkMirrorProbe: XCTestCase {
    func testDumpLabeling() throws {
        // Diagnostic probe, not a CI assertion: requires an explicit probe
        // list (see file header) and skips silently otherwise.
        let listPath = ProcessInfo.processInfo.environment["LANDMARK_PROBE_LIST"] ?? ""
        guard FileManager.default.fileExists(atPath: listPath) else {
            throw XCTSkip("LANDMARK_PROBE_LIST not set — diagnostic probe skipped")
        }
        let paths = ((try? String(contentsOfFile: listPath, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        var mirrored = 0
        for p in paths.prefix(40) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
                  let pts = FaceLandmarks.extract(fromCropData: data), pts.count >= 76
            else {
                print("PROBE \(String(p.suffix(28))) EXTRACT-FAIL")
                continue
            }
            func centroid(_ idx: [Int]) -> CGPoint {
                let s = idx.map { pts[$0] }
                return CGPoint(x: s.map(\.x).reduce(0, +) / Double(s.count),
                               y: s.map(\.y).reduce(0, +) / Double(s.count))
            }
            let le = centroid([0, 4, 5, 1, 3, 2])
            let re = centroid([7, 11, 12, 8, 10, 9])
            let isMirrored = le.x > re.x
            if isMirrored { mirrored += 1 }
            print("PROBE \(String(p.suffix(28))) L=\(String(format: "%.0f", le.x)) R=\(String(format: "%.0f", re.x)) mirrored=\(isMirrored) contour59x=\(String(format: "%.0f", pts[59].x)) contour75x=\(String(format: "%.0f", pts[75].x))")
        }
        print("PROBE SUMMARY: \(mirrored) mirrored of \(paths.prefix(40).count)")
    }
}

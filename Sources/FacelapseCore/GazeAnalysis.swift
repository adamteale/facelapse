import Foundation
import CoreGraphics

/// Eye-gaze geometry from Vision's fixed 76-point landmark layout
/// (`VNFaceLandmarks2D.allPoints`, e.g. the output of
/// `FaceLandmarks.extract(fromCropData:)`, in crop pixel space).
///
/// Sign conventions are ANATOMICAL (the subject's own left/right) and stay
/// well-defined because the aligned-crop pipeline never mirrors content
/// (`FaceAligner` applies only rotation/scale/translation — no reflection).
public enum GazeAnalysis {

    // MARK: - Discovered landmark indices
    //
    // Verification method: ran `FaceLandmarks.extract` on 8 real aligned
    // crops from the local cache, matched every `VNFaceLandmarks2D` region's
    // `pointsInImage` coordinates against the 76 `allPoints` entries, and
    // identified the eye corners as the extreme points of each eye polygon
    // along its principal axis (inner = the corner nearer the face midline).
    // All 8 crops agreed unanimously. Ray-cast point-in-polygon then
    // confirmed each pupil lies strictly inside its own eye polygon (and in
    // no other region). Layout discovered (NOT the dlib-68 ordering):
    // leftEye [0,4,5,1,3,2], rightEye [7,11,12,8,10,9], leftPupil #6,
    // rightPupil #13, brows 14-25, outerLips 26-39, innerLips 40-45,
    // faceContour 59-75. A horizontal-mirror control (crops re-detected
    // after mirroring) showed Vision's left/right eye labels follow the
    // IMAGE side, so "leftEye" is always the image-left eye — i.e. the
    // subject's RIGHT eye in un-mirrored, camera-facing crops.

    /// Subject's RIGHT eye = Vision "leftEye" region (the image-left eye in
    /// un-mirrored, camera-facing crops): pupil center.
    private static let rightEyePupil = 6
    /// Subject's right eye, inner corner (nose side).
    private static let rightEyeInner = 1
    /// Subject's right eye, outer corner (temple side).
    private static let rightEyeOuter = 0

    /// Subject's LEFT eye = Vision "rightEye" region (the image-right eye in
    /// un-mirrored, camera-facing crops): pupil center.
    private static let leftEyePupil = 13
    /// Subject's left eye, inner corner (nose side).
    private static let leftEyeInner = 8
    /// Subject's left eye, outer corner (temple side).
    private static let leftEyeOuter = 7

    /// One past the highest index this analysis reads; inputs must supply at
    /// least this many points.
    private static let requiredPointCount = 14

    /// Horizontal eye-gaze offset for a 76-point Vision landmark set.
    ///
    /// Metric, per eye: the pupil is projected onto the axis running from the
    /// eye's inner corner (nose side) to its outer corner (temple side),
    /// `ratio = (pupil − inner)·(outer − inner) / |outer − inner|²`. The
    /// ratio is dimensionless, scaled by that eye's own corner-to-corner
    /// width: 0 = pupil on the inner corner, 1 = on the outer corner,
    /// ~0.5 = horizontally centered under the eye. The two mirrored ratios
    /// (one per eye) are averaged and the 0.5 centered baseline is
    /// subtracted, yielding the conjugate horizontal gaze displacement in
    /// EYE-WIDTH units:
    ///
    ///   ~0     pupils centered in both eyes — gaze at the camera
    ///   > 0    subject looking to their RIGHT (in an un-mirrored,
    ///          camera-facing crop the pupils slide toward image-left: the
    ///          right eye's pupil rides toward its outer corner while the
    ///          left eye's rides toward its inner corner)
    ///   < 0    subject looking to their LEFT (pupils toward image-right)
    ///
    /// The number is the average per-eye pupil displacement from the eye's
    /// horizontal center as a fraction of that eye's width: ±0.25 means each
    /// pupil has moved a quarter eye-width off center (a strong glance).
    /// When only one pupil moves, the offset is half that pupil's shift.
    /// Head roll cannot bias the value: each ratio projects onto its own
    /// eye's corner axis, which rigid rotation carries along with the pupil,
    /// and the mirrored pair cancels residual pose bias.
    ///
    /// Returns nil when fewer than 14 points are supplied, any required
    /// coordinate is non-finite, or an eye's corners are degenerate
    /// (coincident — zero-length axis). Closed or squinted eyes (near-zero
    /// eye polygon height) still compute as long as the corners remain
    /// distinct.
    public static func horizontalGazeOffset(_ points: [CGPoint]) -> Double? {
        guard points.count >= requiredPointCount else { return nil }
        for i in [rightEyeInner, rightEyeOuter, rightEyePupil,
                  leftEyeInner, leftEyeOuter, leftEyePupil]
        where !points[i].x.isFinite || !points[i].y.isFinite {
            return nil
        }
        guard let right = cornerRatio(
                pupil: points[rightEyePupil],
                cornerA: points[rightEyeInner],
                cornerB: points[rightEyeOuter]),
              let left = cornerRatio(
                pupil: points[leftEyePupil],
                cornerA: points[leftEyeInner],
                cornerB: points[leftEyeOuter])
        else { return nil }
        return (right - left) / 2
    }

    /// True when the eyes' horizontal gaze is within `tolerance` eye-widths
    /// of centered (|horizontalGazeOffset| ≤ tolerance; the 0.08 default is
    /// roughly one twelfth of an eye width). nil when `horizontalGazeOffset`
    /// returns nil (unresolvable geometry).
    public static func isAtCamera(
        _ points: [CGPoint], tolerance: Double = 0.08
    ) -> Bool? {
        guard let offset = horizontalGazeOffset(points) else { return nil }
        return abs(offset) <= tolerance
    }

    /// Projection of `pupil` onto the `cornerA → cornerB` axis, normalized by
    /// the axis length: 0 at cornerA, 1 at cornerB. nil for a degenerate
    /// (zero-length or non-finite) axis.
    private static func cornerRatio(
        pupil: CGPoint, cornerA: CGPoint, cornerB: CGPoint
    ) -> Double? {
        let px = Double(pupil.x), py = Double(pupil.y)
        let aX = Double(cornerA.x), aY = Double(cornerA.y)
        let ax = Double(cornerB.x) - aX, ay = Double(cornerB.y) - aY
        let len2 = ax * ax + ay * ay
        guard len2.isFinite, len2 > 1e-12 else { return nil }
        let t = ((px - aX) * ax + (py - aY) * ay) / len2
        return t.isFinite ? t : nil
    }

    /// Per-frame eye metrics from one landmark pass (no extra Vision cost —
    /// computed alongside horizontalGazeOffset from the same memoized points).
    public struct EyeStats: Codable, Equatable, Sendable {
        /// Horizontal gaze offset in eye-width units (see
        /// horizontalGazeOffset): ~0 centered, ± = subject's left/right.
        public let offset: Double
        /// Eye aspect ratio (aperture height / eye width), averaged over
        /// both eyes. Measured over 400 real cached crops: median ≈ 0.137,
        /// p10 ≈ 0.092, p90 ≈ 0.183, max 0.219 — the squinted/blinky tail
        /// sits at ≲ 0.09 (see SmoothPathConfig.squintOpennessFloor).
        public let openness: Double

        public init(offset: Double, openness: Double) {
            self.offset = offset
            self.openness = openness
        }
    }
}

extension GazeAnalysis {
    /// Eye aspect ratio: mean perpendicular offset of the 4 non-corner eye
    /// polygon points from the corner-to-corner axis, divided by eye width.
    /// Averaged over both eyes. Roll-invariant (per-eye axis projection).
    /// nil when landmarks are missing/degenerate.
    public static func eyeOpenness(_ points: [CGPoint]) -> Double? {
        guard points.count >= 14 else { return nil }
        // Verified layout: right eye corners 0 (outer) / 1 (inner), lids
        // 2,3,4,5; left eye corners 7 (outer) / 8 (inner), lids 9,10,11,12.
        func eyeRatio(outer: Int, inner: Int, lids: [Int]) -> Double? {
            let o = points[outer], i = points[inner]
            let axis = CGPoint(x: i.x - o.x, y: i.y - o.y)
            let w2 = axis.x * axis.x + axis.y * axis.y
            guard w2 > 1e-9 else { return nil }
            var heightSum = 0.0
            for lid in lids {
                let v = CGPoint(x: points[lid].x - o.x, y: points[lid].y - o.y)
                let cross = (v.x * axis.y - v.y * axis.x) / (w2 * w2 * w2 * w2 == 0 ? 1 : w2.squareRoot())
                heightSum += abs(cross)
            }
            let width = w2.squareRoot()
            return (heightSum / Double(lids.count)) / width
        }
        guard let r = eyeRatio(outer: 0, inner: 1, lids: [2, 3, 4, 5]),
              let l = eyeRatio(outer: 7, inner: 8, lids: [9, 10, 11, 12])
        else { return nil }
        return (r + l) / 2
    }

    /// One-pass convenience: both metrics from the same landmark set.
    public static func eyeStats(_ points: [CGPoint]) -> EyeStats? {
        guard let offset = horizontalGazeOffset(points),
              let openness = eyeOpenness(points) else { return nil }
        return EyeStats(offset: offset, openness: openness)
    }
}

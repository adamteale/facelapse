import Foundation
import CoreGraphics
import CoreImage
import Vision

public enum AlignmentError: Error, LocalizedError {
    case noFaceDetected
    case noLandmarks
    case noOverlappingFaceDetection
    case degenerateTransform

    public var errorDescription: String? {
        switch self {
        case .noFaceDetected: return "No face detected in image"
        case .noLandmarks: return "Face detected but landmarks missing"
        case .noOverlappingFaceDetection:
            return "No Vision face overlaps the Photos-DB face rect (phantom detections only)"
        case .degenerateTransform: return "Pupil distance too small for alignment"
        }
    }
}

/// A canonical square crop with the pupil geometry baked in.
public struct AlignedCrop {
    public let image: CGImage
    /// Source-image pixel coords (top-left origin) of the pupils used.
    public let leftPupil: CGPoint
    public let rightPupil: CGPoint
}

/// Maps each frame onto the canonical face position using a similarity
/// transform (uniform scale + rotation + translation) derived from pupil
/// positions.
///
/// Coordinate conventions (all measured against a real library, 2026-10-08):
/// - Photos DB: ZCENTERX/ZCENTERY normalized, origin bottom-left, y up;
///   ZSIZE ≈ face-diameter fraction of the largest image dimension,
///   ZROLL CCW-positive in that space. "As-is" wins for every EXIF
///   orientation (Apple stores upright/display-space coords), so no
///   orientation remapping is needed anywhere.
/// - This module works in top-left (y-down) pixel space; Vision results
///   (bottom-left) are converted once, at the boundary.
public enum FaceAligner {
    /// Canonical geometry: fraction of the output square.
    public struct Canonical {
        public var size: Int = 512
        /// Inter-eye distance as a fraction of the square width.
        /// 0.24 = classic framing; raise (e.g. 0.30) for a tighter crop that
        /// also keeps more crop windows inside the source image. Changing
        /// this invalidates every baked crop — re-materialize after flipping.
        public static var interEye: Double = 0.24
        public var leftEye: CGPoint { CGPoint(x: 0.5 - Self.interEye / 2, y: 0.45) }
        public var rightEye: CGPoint { CGPoint(x: 0.5 + Self.interEye / 2, y: 0.45) }
        public init() {}
    }

    // MARK: - Detection

    /// All faces detected with landmarks, largest first.
    public static func detectFaces(
        image: CGImage
    ) throws -> [VNFaceObservation] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([request])
        guard let results = request.results, !results.isEmpty else {
            throw AlignmentError.noFaceDetected
        }
        return results.sorted(by: {
            boxArea($0.boundingBox) > boxArea($1.boundingBox)
        })
    }

    private static func boxArea(_ r: CGRect) -> Double {
        Double(r.width * r.height)
    }

    /// Choose the face to align: the candidate best overlapping the DB's own
    /// face rect (IoU against a mildly dilated rect). Returns nil when no
    /// candidate really matches — Vision emits confident phantom detections
    /// (observed: full-landmark faces on sweater fabric at confidence 1.0),
    /// so "largest face" is NOT a safe fallback; callers should fall back to
    /// DB-rect alignment instead, which uses Apple's own verified coords.
    public static func selectFace(
        _ faces: [VNFaceObservation], dbRectNorm: CGRect?
    ) -> VNFaceObservation? {
        guard let dbRectNorm else { return faces.first }
        let dilated = dbRectNorm.insetBy(dx: -0.25 * dbRectNorm.width,
                                        dy: -0.25 * dbRectNorm.height)
        let best = faces.max {
            iou($0.boundingBox, dilated) < iou($1.boundingBox, dilated)
        }
        guard let best, iou(best.boundingBox, dilated) >= 0.2 else { return nil }
        return best
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        let interArea = inter.isNull ? 0 : boxArea(inter)
        let unionArea = boxArea(a) + boxArea(b) - interArea
        return unionArea > 0 ? interArea / unionArea : 0
    }

    /// DB face rect in normalized bottom-left space (unrotated for IoU use).
    public static func dbRectNorm(for frame: Frame) -> CGRect {
        let half = frame.size / 2
        return CGRect(x: frame.centerX - half, y: frame.centerY - half,
                      width: frame.size, height: frame.size)
    }

    /// Pupil (and optional mouth) pixel points for the chosen face,
    /// converted to top-left origin.
    public static func pupilGeometry(
        image: CGImage, observation: VNFaceObservation
    ) throws -> (left: CGPoint, right: CGPoint, mouth: CGPoint?) {
        guard let landmarks = observation.landmarks,
              let left = landmarks.leftPupil, let right = landmarks.rightPupil,
              left.pointCount > 0, right.pointCount > 0
        else { throw AlignmentError.noLandmarks }

        let size = CGSize(width: image.width, height: image.height)
        let height = CGFloat(image.height)
        // pointsInImage gives bottom-left-origin pixel coords.
        let leftPx = left.pointsInImage(imageSize: size)
        let rightPx = right.pointsInImage(imageSize: size)
        let centroid: ([CGPoint]) -> CGPoint = { pts in
            CGPoint(x: pts.reduce(0) { $0 + $1.x } / CGFloat(pts.count),
                    y: pts.reduce(0) { $0 + $1.y } / CGFloat(pts.count))
        }
        let l = centroid(leftPx), r = centroid(rightPx)
        var mouth: CGPoint? = nil
        if let lips = landmarks.outerLips, lips.pointCount > 0 {
            let m = centroid(lips.pointsInImage(imageSize: size))
            mouth = CGPoint(x: m.x, y: height - m.y)
        }
        return (left: CGPoint(x: l.x, y: height - l.y),
                right: CGPoint(x: r.x, y: height - r.y),
                mouth: mouth)
    }

    /// Full detection pipeline for one frame's image: detect, select by DB
    /// rect, extract geometry.
    public static func detectForFrame(
        frame: Frame, image: CGImage
    ) throws -> (left: CGPoint, right: CGPoint, mouth: CGPoint?, observation: VNFaceObservation) {
        let faces = try detectFaces(image: image)
        guard let chosen = selectFace(faces, dbRectNorm: dbRectNorm(for: frame)) else {
            throw AlignmentError.noOverlappingFaceDetection
        }
        let geometry = try pupilGeometry(image: image, observation: chosen)
        return (left: geometry.left, right: geometry.right,
                mouth: geometry.mouth, observation: chosen)
    }

    /// Simplest entry: largest face only (no DB guidance).
    public static func detectPupils(
        image: CGImage
    ) throws -> (left: CGPoint, right: CGPoint, mouth: CGPoint?, observation: VNFaceObservation) {
        let faces = try detectFaces(image: image)
        let geometry = try pupilGeometry(image: image, observation: faces[0])
        return (left: geometry.left, right: geometry.right,
                mouth: geometry.mouth, observation: faces[0])
    }

    // MARK: - Alignment math

    /// Similarity transform source→canonical, as (a, b) pair such that
    /// target = a·p + i·b·p + c  (complex multiply with z = a + i·b).
    /// Returns nil when the pupil distance is degenerate.
    public static func similarity(
        sourceLeft: CGPoint, sourceRight: CGPoint, canonical: Canonical
    ) -> (a: CGFloat, b: CGFloat, c: CGPoint)? {
        let size = CGFloat(canonical.size)
        let d = CGPoint(x: sourceRight.x - sourceLeft.x, y: sourceRight.y - sourceLeft.y)
        let dt = CGPoint(
            x: (canonical.rightEye.x - canonical.leftEye.x) * size,
            y: (canonical.rightEye.y - canonical.leftEye.y) * size)
        let d2 = d.x * d.x + d.y * d.y
        guard d2 > 4 else { return nil }  // pupils essentially coincide — degenerate
        let a = (dt.x * d.x + dt.y * d.y) / d2
        let b = (dt.y * d.x - dt.x * d.y) / d2
        // c = T1 - z·P1
        let px = sourceLeft.x, py = sourceLeft.y
        let c = CGPoint(x: canonical.leftEye.x * size - (a * px - b * py),
                        y: canonical.leftEye.y * size - (a * py + b * px))
        return (a, b, c)
    }

    /// Render the aligned canonical crop for a frame (Vision with DB-rect
    /// guidance; falls back internally to largest face, and callers may use
    /// `alignFromDatabaseRect` when Vision fails outright).
    public static func align(
        frame: Frame, image: CGImage, canonical: Canonical = Canonical()
    ) throws -> AlignedCrop {
        let detected = try detectForFrame(frame: frame, image: image)
        let rendered = try drawAlignedCrop(
            image: image,
            sourceLeft: detected.left, sourceRight: detected.right,
            mouth: detected.mouth, canonical: canonical)
        return AlignedCrop(image: rendered, leftPupil: detected.left, rightPupil: detected.right)
    }

    /// Fallback alignment from the Photos DB rect + roll, when Vision is
    /// unavailable. DB bottom-left convention → compute in y-up space, eye
    /// line along rotation of +x by roll, ~top-third eyes, then convert both
    /// pupils to top-left space for the crop renderer.
    public static func alignFromDatabaseRect(
        frame: Frame, image: CGImage, canonical: Canonical = Canonical()
    ) throws -> AlignedCrop {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let center = CGPoint(x: CGFloat(frame.centerX) * width,
                             y: CGFloat(frame.centerY) * height)
        let radius = CGFloat(frame.size) / 2 * max(width, height)
        let theta = CGFloat(frame.roll)
        let eyeHalf = radius * 0.75
        let upOffset = radius * 0.25
        let leftUp = CGPoint(
            x: center.x - eyeHalf * cos(theta) - upOffset * sin(theta),
            y: center.y - eyeHalf * sin(theta) + upOffset * cos(theta))
        let rightUp = CGPoint(
            x: center.x + eyeHalf * cos(theta) - upOffset * sin(theta),
            y: center.y + eyeHalf * sin(theta) + upOffset * cos(theta))
        let left = CGPoint(x: leftUp.x, y: height - leftUp.y)
        let right = CGPoint(x: rightUp.x, y: height - rightUp.y)
        let rendered = try drawAlignedCrop(
            image: image, sourceLeft: left, sourceRight: right, mouth: nil,
            canonical: canonical)
        return AlignedCrop(image: rendered, leftPupil: left, rightPupil: right)
    }

    /// Draw the source image into the canonical square under the similarity
    /// transform. Top-left coordinate space throughout.
    ///
    /// `mouth` (top-left space, optional) disambiguates faces that are upside
    /// down in the source image: an upright face's mouth sits below the pupil
    /// line (larger y-down); above it means the face is rotated 180°. In that
    /// case all source landmarks are rotated by π about the eye-line midpoint
    /// before computing the similarity — which flips the *content* upright
    /// via a π rotation (no mirror reflection involved).
    public static func drawAlignedCrop(
        image: CGImage,
        sourceLeft: CGPoint, sourceRight: CGPoint,
        mouth: CGPoint? = nil,
        canonical: Canonical
    ) throws -> CGImage {
        var left = sourceLeft, right = sourceRight
        if let mouth {
            let mid = CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
            // y-down space: inverted face ⇔ mouth above (smaller y than) pupil line.
            if mid.y - mouth.y > 0 {
                left = CGPoint(x: 2 * mid.x - left.x, y: 2 * mid.y - left.y)
                right = CGPoint(x: 2 * mid.x - right.x, y: 2 * mid.y - right.y)
            }
        }
        // Device space is bottom-left y-up; images drawn plain in (0,0,w,h)
        // render upright in CG bitmap contexts (empirical 2026-10-08). To avoid
        // edge spill, the whole render runs through CoreImage:
        // affine-clamp (edge-extend) → apply similarity → crop canonical square.
        let srcH = CGFloat(image.height)
        let srcLDev = CGPoint(x: left.x, y: srcH - left.y)
        let srcRDev = CGPoint(x: right.x, y: srcH - right.y)
        let sizeF = CGFloat(canonical.size)
        let targetLDev = CGPoint(x: canonical.leftEye.x * sizeF,
                                 y: (1 - canonical.leftEye.y) * sizeF)
        let targetRDev = CGPoint(x: canonical.rightEye.x * sizeF,
                                 y: (1 - canonical.rightEye.y) * sizeF)
        guard let t = similarityPoints(
            sourceLeft: srcLDev, sourceRight: srcRDev,
            targetLeft: targetLDev, targetRight: targetRDev)
        else { throw AlignmentError.degenerateTransform }

        let sim = CGAffineTransform(a: t.a, b: t.b, c: -t.b, d: t.a,
                                    tx: t.c.x, ty: t.c.y)
        let source = mirrorExtended(CIImage(cgImage: image))
        let clamped = source.applyingFilter("CIAffineClamp", parameters: [
            kCIInputTransformKey: sim,
        ])
        let cropped = clamped.cropped(to: CGRect(x: 0, y: 0, width: sizeF, height: sizeF))
        let context = sharedCIContext()
        guard let output = context.createCGImage(cropped, from: cropped.extent)
        else { throw AssetLoadError.failed("CoreImage render failed") }
        return output
    }

    /// Mirror-extend the source with flipped copies (3×3 grid) so crop
    /// windows that hang past the image edges see *reflected content*
    /// instead of CIAffineClamp's flat edge-smear (the "flat colour" wedges
    /// diagnosed 2026-10-08: 64% of one person's frames had OOB crop windows).
    /// CI is lazy — only tiles the final crop actually samples are rendered.
    static func mirrorExtended(_ source: CIImage) -> CIImage {
        let e = source.extent
        let w = e.width, h = e.height
        let flipH = CGAffineTransform(scaleX: -1, y: 1)     // content at (-w, 0)
        let flipV = CGAffineTransform(scaleX: 1, y: -1)     // content at (0, -h)
        let flipHV = CGAffineTransform(scaleX: -1, y: -1)   // content at (-w, -h)
        func tile(_ sx: CGFloat, _ sy: CGFloat, _ tx: CGFloat, _ ty: CGFloat) -> CIImage {
            // flip first, then translate (concatenating applies receiver first)
            source.transformed(by: CGAffineTransform(scaleX: sx, y: sy)
                .concatenating(CGAffineTransform(translationX: tx, y: ty)))
        }
        var acc = source
        // horizontal neighbors
        acc = acc.composited(over: tile(-1, 1, 0, 0))          // left
        acc = acc.composited(over: tile(-1, 1, 2 * w, 0))      // right
        // vertical neighbors
        acc = acc.composited(over: tile(1, -1, 0, 0))          // below
        acc = acc.composited(over: tile(1, -1, 0, 2 * h))      // above
        // diagonal corners
        acc = acc.composited(over: tile(-1, -1, 0, 0))             // bottom-left
        acc = acc.composited(over: tile(-1, -1, 2 * w, 0))         // bottom-right
        acc = acc.composited(over: tile(-1, -1, 0, 2 * h))         // top-left
        acc = acc.composited(over: tile(-1, -1, 2 * w, 2 * h))     // top-right
        return acc
    }

    private static func sharedCIContext() -> CIContext {
        if let context = ciContext { return context }
        let context = CIContext(options: [.cacheIntermediates: false])
        ciContext = context
        return context
    }
    private static var ciContext: CIContext?

    /// Similarity between explicit source and target point pairs (device
    /// space): target = z·source + c with z = (Δtarget / Δsource).
    public static func similarityPoints(
        sourceLeft: CGPoint, sourceRight: CGPoint,
        targetLeft: CGPoint, targetRight: CGPoint
    ) -> (a: CGFloat, b: CGFloat, c: CGPoint)? {
        let d = CGPoint(x: sourceRight.x - sourceLeft.x, y: sourceRight.y - sourceLeft.y)
        let dt = CGPoint(x: targetRight.x - targetLeft.x, y: targetRight.y - targetLeft.y)
        let d2 = d.x * d.x + d.y * d.y
        guard d2 > 4 else { return nil }
        let a = (dt.x * d.x + dt.y * d.y) / d2
        let b = (dt.y * d.x - dt.x * d.y) / d2
        let c = CGPoint(x: targetLeft.x - (a * sourceLeft.x - b * sourceLeft.y),
                        y: targetLeft.y - (a * sourceLeft.y + b * sourceLeft.x))
        return (a, b, c)
    }

    // MARK: - Debug overlay (contact sheet)

    /// Downscaled source image with everything we know drawn on top:
    /// DB face rect (yellow, rotated by roll), Vision bbox (cyan),
    /// pupils (red), mouth (green).
    ///
    /// Rendering plan: NO context flip (empirically correct for these
    /// bitmap contexts — see drawAlignedCrop notes). All annotation sources
    /// are mapped explicitly to bottom-left device coords at draw time:
    /// DB (BL normalized) and Vision bbox (BL normalized) map directly;
    /// pupil/mouth points arrive in top-left space and convert via y·scale.
    public static func debugOverlay(
        frame: Frame, image: CGImage, observation: VNFaceObservation?,
        pupils: (left: CGPoint, right: CGPoint)?,
        mouth: CGPoint? = nil,
        targetWidth: CGFloat = 640
    ) throws -> CGImage {
        let scale = targetWidth / CGFloat(image.width)
        let w = targetWidth
        let h = (CGFloat(image.height) * scale).rounded()
        guard let context = CGContext(
            data: nil,
            width: Int(w), height: Int(h),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw AssetLoadError.failed("Overlay context failed") }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        func line(_ p: CGPoint, _ q: CGPoint, _ color: CGColor, width: CGFloat = 2) {
            context.setStrokeColor(color)
            context.setLineWidth(width)
            context.move(to: p)
            context.addLine(to: q)
            context.strokePath()
        }
        func rectAt(_ rect: CGRect, _ color: CGColor, width: CGFloat = 2) {
            context.setStrokeColor(color)
            context.setLineWidth(width)
            context.stroke(rect)
        }
        func dot(_ p: CGPoint, _ color: CGColor, radius: CGFloat = 4) {
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(
                x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        }

        let yellow = CGColor(red: 1, green: 0.85, blue: 0, alpha: 1)
        let cyan = CGColor(red: 0, green: 0.9, blue: 0.9, alpha: 1)
        let red = CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 1)
        let green = CGColor(red: 0, green: 0.85, blue: 0.2, alpha: 1)

        var topLeftToDevice: (CGPoint) -> CGPoint {
            { p in CGPoint(x: p.x * scale, y: h - p.y * scale) }
        }

        // DB rect: BL normalized → device directly, rotated CCW by roll (y-up).
        let centerX = CGFloat(frame.centerX) * w
        let centerY = CGFloat(frame.centerY) * h
        let halfW = CGFloat(frame.size) / 2 * w
        let halfH = CGFloat(frame.size) / 2 * h
        let roll = CGFloat(frame.roll)
        let corners = [
            CGPoint(x: centerX - halfW, y: centerY - halfH),
            CGPoint(x: centerX + halfW, y: centerY - halfH),
            CGPoint(x: centerX + halfW, y: centerY + halfH),
            CGPoint(x: centerX - halfW, y: centerY + halfH),
        ]
        let rotatedCorners = corners.map { $0.rotated(about: CGPoint(x: centerX, y: centerY), by: roll) }
        let closed = rotatedCorners + [rotatedCorners[0]]
        for (p, q) in zip(closed, closed.dropFirst()) {
            line(p, q, yellow)
        }

        if let observation {
            let b = observation.boundingBox
            rectAt(CGRect(x: b.minX * w, y: b.minY * h,
                          width: b.width * w, height: b.height * h), cyan)
        }

        if let pupils {
            let conv = topLeftToDevice
            dot(conv(pupils.left), red)
            dot(conv(pupils.right), red)
            line(conv(pupils.left), conv(pupils.right), red, width: 1)
        }
        if let mouth {
            dot(topLeftToDevice(mouth), green)
        }

        guard let output = context.makeImage()
        else { throw AssetLoadError.failed("Overlay render failed") }
        return output
    }
}

private extension CGPoint {
    /// Rotate about a pivot; in bottom-left (y-up) space a positive angle is
    /// CCW, matching the DB's ZROLL convention.
    func rotated(about pivot: CGPoint, by angle: CGFloat) -> CGPoint {
        let dx = x - pivot.x, dy = y - pivot.y
        let c = Foundation.cos(angle), s = Foundation.sin(angle)
        return CGPoint(x: pivot.x + dx * c - dy * s,
                       y: pivot.y + dx * s + dy * c)
    }
}
extension FaceAligner {
    /// Rigidly re-align an S3-frontalized crop to the canonical eye line.
    ///
    /// LivePortrait's pasteback preserves its own detected crop box, which
    /// jitters per image and breaks the cross-frame alignment the timelapse
    /// depends on. This applies a similarity transform (rotation + uniform
    /// scale + translation, no distortion) mapping the image's eye centers
    /// onto the canonical positions (0.38/0.62, y 0.45), output at 512².
    /// Deterministic; nil when eyes can't be found.
    public static func realignToCanonical(
        image: CGImage, canonical: Canonical = Canonical()
    ) -> CGImage? {
        guard let points = FaceLandmarks.extract(from: image),
              points.count >= 14 else { return nil }
        // Eye centers: mean of each eye polygon (verified allPoints layout).
        func center(_ idx: [Int]) -> CGPoint {
            let p = idx.map { points[$0] }
            let xs = p.map { $0.x }
            let ys = p.map { $0.y }
            return CGPoint(x: xs.reduce(0, +) / CGFloat(xs.count),
                           y: ys.reduce(0, +) / CGFloat(ys.count))
        }
        var leftEye = center([0, 4, 5, 1, 3, 2])     // "leftEye" region center
        var rightEye = center([7, 11, 12, 8, 10, 9]) // "rightEye" region center
        // Vision's left/right eye regions can swap physical sides on
        // re-rendered faces ( LivePortrait outputs) — normalize by position
        // so the alignment is always the shortest, non-mirrored correction.
        if leftEye.x > rightEye.x { swap(&leftEye, &rightEye) }
        var dx = rightEye.x - leftEye.x
        var dy = rightEye.y - leftEye.y
        guard hypot(dx, dy) > 1 else { return nil }
        let eyeDist = hypot(dx, dy)
        var angle = atan2(dy, dx)                    // pixel space, y-down
        angle = max(-.pi / 4, min(.pi / 4, angle))   // alignment only de-rolls

        let sizeF = CGFloat(canonical.size)
        let targetL = CGPoint(x: canonical.leftEye.x * sizeF,
                              y: canonical.leftEye.y * sizeF)
        let targetR = CGPoint(x: canonical.rightEye.x * sizeF,
                              y: canonical.rightEye.y * sizeF)
        let targetDist = hypot(targetR.x - targetL.x, targetR.y - targetL.y)
        let scale = targetDist / eyeDist
        let mid = CGPoint(x: (leftEye.x + rightEye.x) / 2,
                          y: (leftEye.y + rightEye.y) / 2)
        let targetMid = CGPoint(x: (targetL.x + targetR.x) / 2,
                                y: (targetL.y + targetR.y) / 2)

        // PIXEL-SPACE similarity (y-down), applied through a flipY
        // conjugation so the y-up CGContext matches: flip → translate to
        // target → rotate → scale → translate from source. The previous
        // version skipped the flip: the rotation sign inverted (roll
        // DOUBLED) and the vertical translation mirrored — the "upside
        // down" bug of 2026-10-09.
        guard let ctx = CGContext(data: nil, width: Int(sizeF), height: Int(sizeF),
            bitsPerComponent: 8, bytesPerRow: Int(sizeF) * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: targetMid.x, y: targetMid.y)
        ctx.rotate(by: -angle)
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.translateBy(x: -mid.x, y: -mid.y)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width),
                                   height: CGFloat(image.height)))
        guard let out = ctx.makeImage() else { return nil }

        // VALIDATION GATE: the aligned output's eye centers must land on
        // the canonical positions (±6% of canvas). Broken neural outputs
        // and failed detections never enter the tier — the caller falls
        // back to the raw crop.
        guard let outPts = FaceLandmarks.extract(from: out), outPts.count >= 14
        else { return nil }
        func centerOut(_ idx: [Int]) -> CGPoint {
            let p = idx.map { outPts[$0] }
            let xs = p.map { $0.x }
            let ys = p.map { $0.y }
            return CGPoint(x: xs.reduce(0, +) / CGFloat(xs.count),
                           y: ys.reduce(0, +) / CGFloat(ys.count))
        }
        let oL = centerOut([0, 4, 5, 1, 3, 2])
        let oR = centerOut([7, 11, 12, 8, 10, 9])
        let tol = sizeF * 0.06
        // Assignment-agnostic: Vision's left/right labels can swap sides on
        // re-rendered faces — judge the eye SET against the target SET.
        let straight = hypot(oL.x - targetL.x, oL.y - targetL.y)
            + hypot(oR.x - targetR.x, oR.y - targetR.y)
        let swapped = hypot(oL.x - targetR.x, oL.y - targetR.y)
            + hypot(oR.x - targetL.x, oR.y - targetL.y)
        guard min(straight, swapped) <= tol * 2 else {
            print("REALIGN DEBUG: eyes off-target (\(String(format: "%.0f", min(straight, swapped)))px)")
            return nil
        }
        return out
    }
}

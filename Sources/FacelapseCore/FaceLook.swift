import Accelerate
import CoreGraphics
import Foundation
import ImageIO

/// What a face looks like in its aligned crop: the things that visibly jump
/// between two photos (head tilt, expression, light) plus how sharp it is.
/// Measured from the raw crop and the dense landmark sidecar already on disk;
/// no Vision, no writes.
public struct FaceLook: Sendable, Equatable {
    /// Key feature positions, x then y, in 512-pixel crop space. Eyes are
    /// pinned there, so any difference is tilt, turn, expression or face
    /// shape. nil when the photo has no dense landmarks.
    public var shape: [Float]?
    /// Mouth width over eye span: ~0.5 neutral, ~0.7 a broad smile.
    public var smile: Double = 0
    /// Eye height over eye width: ~0.35 open, below ~0.2 closing.
    public var eyesOpen: Double = 0.35
    /// Head turn and nod in degrees, estimated from the landmarks.
    public var yaw: Double = 0
    public var pitch: Double = 0
    /// Brightness in stops at forehead, left cheek, right cheek, chin, nose.
    public var light: [Float]
    /// Fine detail relative to brightness; comparable within a person.
    public var sharpness: Double

    /// Dense indices that describe the face without its noisy outline:
    /// eye corners, nose bridge, tip and wings, brow ends, face edges, lips.
    static let shapeIndices = [
        33, 133, 362, 263, 168, 6, 4, 2, 98, 327, 10, 152, 234, 454, 127, 356,
        70, 300, 61, 291, 13, 14, 17, 0, 205, 425,
    ]
    /// Centre and half-width of the light samples, 512 space, y down.
    static let lightSpots: [(x: Int, y: Int, half: Int)] = [
        (256, 180, 22), (185, 300, 22), (327, 300, 22), (256, 385, 16), (256, 285, 14),
    ]

    init(shape: [Float]? = nil, light: [Float], sharpness: Double) {
        self.shape = shape
        self.light = light
        self.sharpness = sharpness
    }

    public init?(cropData: Data, dense: [CGPoint]?) {
        guard let source = CGImageSourceCreateWithData(cropData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let (light, sharpness) = Self.measurePixels(image)
        else { return nil }
        self.init(light: light, sharpness: sharpness)
        if let dense, dense.count == DenseLandmarkSidecar.expectedCount { measureShape(dense) }
    }

    private mutating func measureShape(_ p: [CGPoint]) {
        func distance(_ a: Int, _ b: Int) -> Double { hypot(p[a].x - p[b].x, p[a].y - p[b].y) }
        let eyeSpan = distance(33, 263), rightEye = distance(33, 133), leftEye = distance(362, 263)
        let noseLeft = abs(p[1].x - p[234].x), noseRight = abs(p[454].x - p[1].x)
        let eyeLine = (p[33].y + p[263].y) / 2, eyeToChin = p[152].y - eyeLine
        guard eyeSpan > 1, rightEye > 1, leftEye > 1, noseLeft + noseRight > 1, eyeToChin > 1
        else { return }
        shape = Self.shapeIndices.map { Float(p[$0].x) } + Self.shapeIndices.map { Float(p[$0].y) }
        smile = distance(61, 291) / eyeSpan
        eyesOpen = (distance(159, 145) / rightEye + distance(386, 374) / leftEye) / 2
        // Straight-line fits to MediaPipe's own head pose over 7,205 real
        // crops of two people: within ~1.5° (yaw) and ~3.5° (pitch).
        yaw = 31 * (noseLeft - noseRight) / (noseLeft + noseRight)
        pitch = 125 * (p[1].y - eyeLine) / eyeToChin - 41.6
    }

    private static func measurePixels(_ image: CGImage) -> ([Float], Double)? {
        let side = 512
        var gray = [UInt8](repeating: 0, count: side * side)
        guard let context = CGContext(
            data: &gray, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!,
            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var pixels = [Float](repeating: 0, count: side * side)
        vDSP_vfltu8(context.data!.assumingMemoryBound(to: UInt8.self), 1,
                    &pixels, 1, vDSP_Length(side * side))

        let light = lightSpots.map { spot -> Float in
            var sum: Float = 0
            for y in (spot.y - spot.half)..<(spot.y + spot.half) {
                var row: Float = 0
                pixels.withUnsafeBufferPointer {
                    vDSP_sve($0.baseAddress! + y * side + spot.x - spot.half, 1,
                             &row, vDSP_Length(spot.half * 2))
                }
                sum += row
            }
            let mean = sum / Float(4 * spot.half * spot.half) / 255
            return log2(pow(mean, 2.2) + 0.001)
        }

        // Detail left after removing a 5×5 blur, over the middle of the face.
        let (x0, y0, w, h) = (150, 170, 212, 230)
        var face = [Float]()
        face.reserveCapacity(w * h)
        for y in y0..<(y0 + h) { face += pixels[(y * side + x0)..<(y * side + x0 + w)] }
        var blurred = [Float](repeating: 0, count: w * h)
        let kernel = [Float](repeating: 1.0 / 25, count: 25)
        vDSP_f5x5(face, vDSP_Length(h), vDSP_Length(w), kernel, &blurred)
        var energy: Float = 0
        var brightness: Float = 0
        for y in 2..<(h - 2) {   // the convolution zeroes a 2-pixel rim
            let n = vDSP_Length(w - 4), at = y * w + 2
            var e: Float = 0, b: Float = 0
            face.withUnsafeBufferPointer { f in
                blurred.withUnsafeBufferPointer { g in
                    vDSP_distancesq(f.baseAddress! + at, 1, g.baseAddress! + at, 1, &e, n)
                    vDSP_sve(g.baseAddress! + at, 1, &b, n)
                }
            }
            energy += e
            brightness += b
        }
        let count = Float((w - 4) * (h - 4))
        return (light, Double((energy / count).squareRoot() / max(brightness / count, 1)))
    }
}

extension CropCache {
    /// Looks for every frame with a raw crop, measured in parallel.
    public func looks(for frames: [Frame]) -> [String: FaceLook] {
        var out: [String: FaceLook] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: frames.count) { i in
            autoreleasepool {
                let frame = frames[i]
                guard let data = try? Data(contentsOf: rawURL(for: frame)),
                      let look = FaceLook(
                        cropData: data, dense: denseLandmarks(faceUUID: frame.faceUUID))
                else { return }
                lock.withLock { out[frame.faceUUID] = look }
            }
        }
        return out
    }
}

import CoreGraphics
import Foundation
import ImageIO

/// Full-detail crops for exports.
///
/// Every version the player shows is 512 pixels wide (relit ones are those
/// 512 enlarged), while the photo behind it has around 1800 across the same
/// area. For an export the crop is made again from the original at up to
/// `size`, lined up with the 512 one to a fraction of a pixel, and given the
/// colour and light of the version being shown.
extension CropCache {
    /// Covers the largest photo area of the 1080-wide formats (1350).
    public static let sharpSize = 1440

    func sharpURL(for frame: Frame) -> URL {
        cropURL(faceUUID: frame.faceUUID, tier: "sharp")
    }

    func hasSharp(_ frame: Frame) -> Bool {
        func made(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        guard let sharp = made(sharpURL(for: frame)) else { return false }
        return made(rawURL(for: frame)).map { $0 <= sharp } ?? true
    }

    /// Real pixels across the crop in the original, from the library's face
    /// size (the same model as `FaceAligner.alignFromDatabaseRect`).
    static func originalCropWidth(_ frame: Frame) -> Double {
        frame.size * 0.75 / FaceAligner.Canonical.interEye
            * Double(max(frame.pixelWidth, frame.pixelHeight))
    }

    /// Make the sharp crop unless it is there. False when the original has no
    /// more detail, or can't be matched to the crop in use (the photo was
    /// edited or cropped since).
    func ensureSharp(for frame: Frame, allowNetwork: Bool) throws -> Bool {
        if hasSharp(frame) { return true }
        let size = min(Self.sharpSize, Int(Self.originalCropWidth(frame)) / 2 * 2)
        guard size >= 640, let raw = TimelapseExporter.decodedImage(rawURL(for: frame))
        else { return false }
        // The load `ensureCropped` made, so faces are found where it did.
        let image = try imageLoader(frame.assetUUID, decodeSize(for: frame), allowNetwork)
        guard let crop = try SharpCrop.make(frame: frame, image: image, matching: raw, size: size)
        else { return false }
        _ = try writeAtomic(try ImageOutput.jpegData(from: crop, quality: 0.93), to: sharpURL(for: frame))
        return true
    }

    /// Get the originals' detail ready for an export; returns how many photos
    /// have it. The others export as they are.
    @discardableResult
    public func prepareSharp(
        frames all: [Frame], allowNetwork: Bool,
        onProgress: @escaping (Int, Int) -> Void = { _, _ in }
    ) -> Int {
        // Room versions are made from the originals already.
        let frames = all.filter { frame in !(Self.room.map { hasRoom(frame, room: $0) } ?? false) }
        let made = all.count - frames.count
        guard !frames.isEmpty else { return made }
        let lock = NSLock()
        var next = 0, done = 0, ready = 0
        DispatchQueue.concurrentPerform(iterations: min(4, frames.count)) { _ in
            while true {
                lock.lock()
                let index = next
                next += 1
                lock.unlock()
                guard index < frames.count else { return }
                let ok = autoreleasepool {
                    (try? ensureSharp(for: frames[index], allowNetwork: allowNetwork)) ?? false
                }
                lock.lock()
                done += 1
                if ok { ready += 1 }
                let count = done
                lock.unlock()
                onProgress(count, frames.count)
            }
        }
        return ready + made
    }

    /// The photo for an export `width` pixels across: the version the player
    /// shows, with the original's detail when there is any.
    func exportImage(for frame: Frame, width: Int) -> CGImage? {
        let url = playbackURL(for: frame, preferRaw: Self.preferRawTier)
        guard let shown = TimelapseExporter.decodedImage(url) else { return nil }
        if let room = Self.room, url == roomURL(for: frame, room: room) {
            return width < shown.width ? SharpCrop.resized(shown, to: width) ?? shown : shown
        }
        // Straightened versions are another picture; nothing lines up.
        let straightened = ["canonical", "frontal", "even"].contains {
            url.path.hasPrefix(directory.appendingPathComponent($0).path + "/")
        } || (hasFrontal(frame) || hasEven(frame)) && url != rawURL(for: frame) && url != fixedURL(for: frame)
        guard width > 512, !straightened, hasSharp(frame),
              let sharp = TimelapseExporter.decodedImage(sharpURL(for: frame)),
              let raw = TimelapseExporter.decodedImage(rawURL(for: frame)),
              let detailed = SharpCrop.dressed(sharp, as: shown, over: raw, size: min(width, Self.sharpSize))
        else { return SharpCrop.resized(shown, to: min(width, Self.sharpSize)) ?? shown }
        return detailed
    }
}

enum SharpCrop {
    // MARK: - Lining up

    /// The aligned crop at `size`, moved to match `raw` exactly. nil when it
    /// doesn't show the same picture.
    static func make(frame: Frame, image: CGImage, matching raw: CGImage, size: Int) throws -> CGImage? {
        guard let eyes = try eyes(frame: frame, image: image, matching: raw) else { return nil }
        var canonical = FaceAligner.Canonical()
        canonical.size = size
        return try FaceAligner.drawAlignedCrop(
            image: image, sourceLeft: eyes.left, sourceRight: eyes.right, canonical: canonical)
    }

    /// Where in `image` the eyes of `raw` are, to a fraction of a pixel. nil
    /// when the two don't show the same picture.
    static func eyes(
        frame: Frame, image: CGImage, matching raw: CGImage
    ) throws -> (left: CGPoint, right: CGPoint)? {
        let found = try FaceAligner.detectForFrame(frame: frame, image: image)
        var left = found.left, right = found.right
        if let mouth = found.mouth, mouth.y < (left.y + right.y) / 2 {
            // Upside down: `drawAlignedCrop` turns the pupils half round.
            swap(&left, &right)
        }
        var canonical = FaceAligner.Canonical()
        func crop(_ size: Int) throws -> CGImage {
            canonical.size = size
            return try FaceAligner.drawAlignedCrop(
                image: image, sourceLeft: left, sourceRight: right, canonical: canonical)
        }
        guard let target = Grey(raw), let first = Grey(try crop(512)) else { return nil }
        let shift = first.offset(to: target)
        // Where the canonical eyes land in the unshifted crop, taken back
        // to the photo.
        let from = left, across = CGPoint(x: right.x - left.x, y: right.y - left.y)
        func source(_ eye: CGPoint) -> CGPoint {
            let p = shift.apply(x: Double(eye.x), y: Double(eye.y))
            let span = Double(canonical.rightEye.x - canonical.leftEye.x)
            let u = (p.x - Double(canonical.leftEye.x)) / span
            let v = (p.y - Double(canonical.leftEye.y)) / span
            return CGPoint(x: from.x + u * across.x - v * across.y,
                           y: from.y + u * across.y + v * across.x)
        }
        (left, right) = (source(canonical.leftEye), source(canonical.rightEye))
        guard let check = Grey(try crop(512)), check.likeness(to: target) > 0.97 else { return nil }
        return (left, right)
    }

    /// A small, softened greyscale copy, to compare two crops by.
    struct Grey {
        static let n = 256
        var pixels: [Double]

        init?(_ image: CGImage) {
            let n = Self.n
            guard let rgb = SharpCrop.pixels(image, size: n) else { return nil }
            var grey = (0..<n * n).map {
                0.3 * Double(rgb[$0 * 4]) + 0.59 * Double(rgb[$0 * 4 + 1]) + 0.11 * Double(rgb[$0 * 4 + 2])
            }
            SharpCrop.blur(&grey, n, channels: 1, radius: 2)
            // Same average and contrast, so an edit's brightness doesn't count.
            let mean = grey.reduce(0, +) / Double(n * n)
            let spread = (grey.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n * n)).squareRoot()
            pixels = grey.map { ($0 - mean) / max(spread, 1) }
        }

        func at(_ x: Double, _ y: Double) -> Double? {
            let n = Self.n
            guard x >= 0, y >= 0, x < Double(n - 1), y < Double(n - 1) else { return nil }
            let i = Int(x), j = Int(y), u = x - Double(i), v = y - Double(j), k = j * n + i
            return (pixels[k] * (1 - u) + pixels[k + 1] * u) * (1 - v)
                + (pixels[k + n] * (1 - u) + pixels[k + n + 1] * u) * v
        }

        /// 1 = the same picture, 0 = unrelated.
        func likeness(to other: Grey) -> Double {
            zip(pixels, other.pixels).reduce(0) { $0 + $1.0 * $1.1 } / Double(pixels.count)
        }

        /// A small move, turn and scale, in fractions of the crop.
        struct Shift {
            var scale = 1.0, turn = 0.0, x = 0.0, y = 0.0
            func apply(x px: Double, y py: Double) -> (x: Double, y: Double) {
                let u = px - 0.5, v = py - 0.5
                return (scale * u - turn * v + x + 0.5, turn * u + scale * v + y + 0.5)
            }
        }

        /// The shift that makes this one look like `target`: least squares on
        /// the brightness differences, repeated until it settles.
        func offset(to target: Grey) -> Shift {
            let n = Self.n, edge = 12
            var shift = Shift()
            for _ in 0..<30 {
                var ata = [[Double]](repeating: [0, 0, 0, 0], count: 4)
                var atb = [0.0, 0, 0, 0]
                for j in stride(from: edge, to: n - edge, by: 2) {
                    for i in stride(from: edge, to: n - edge, by: 2) {
                        let x = (Double(i) + 0.5) / Double(n), y = (Double(j) + 0.5) / Double(n)
                        let p = shift.apply(x: x, y: y)
                        let px = p.x * Double(n) - 0.5, py = p.y * Double(n) - 0.5
                        guard let here = at(px, py),
                              let l = at(px - 1, py), let r = at(px + 1, py),
                              let u = at(px, py - 1), let d = at(px, py + 1) else { continue }
                        let gx = (r - l) / 2 * Double(n), gy = (d - u) / 2 * Double(n)
                        let error = target.pixels[j * n + i] - here
                        guard abs(error) < 1.5 else { continue }
                        let row = [gx * (x - 0.5) + gy * (y - 0.5),
                                   gy * (x - 0.5) - gx * (y - 0.5), gx, gy]
                        for a in 0..<4 {
                            atb[a] += row[a] * error
                            for b in 0..<4 { ata[a][b] += row[a] * row[b] }
                        }
                    }
                }
                guard let step = Self.solve(ata, atb) else { return shift }
                shift.scale += step[0]; shift.turn += step[1]
                shift.x += step[2]; shift.y += step[3]
                if step.allSatisfy({ abs($0) < 1e-6 }) { break }
            }
            return shift
        }

        private static func solve(_ matrix: [[Double]], _ vector: [Double]) -> [Double]? {
            var a = matrix, b = vector
            let n = b.count
            for i in 0..<n {
                let pivot = (i..<n).max { abs(a[$0][i]) < abs(a[$1][i]) }!
                a.swapAt(i, pivot); b.swapAt(i, pivot)
                guard abs(a[i][i]) > 1e-9 else { return nil }
                for r in (i + 1)..<n {
                    let f = a[r][i] / a[i][i]
                    for c in i..<n { a[r][c] -= f * a[i][c] }
                    b[r] -= f * b[i]
                }
            }
            for i in stride(from: n - 1, through: 0, by: -1) {
                for c in (i + 1)..<n { b[i] -= a[i][c] * b[c] }
                b[i] /= a[i][i]
            }
            return b
        }
    }

    // MARK: - Colour and light

    /// `sharp` in the colours and light of `shown`, which was made from `raw`:
    /// how the two differ, softened, multiplies the sharp pixels.
    static func dressed(_ sharp: CGImage, as shown: CGImage, over raw: CGImage, size: Int) -> CGImage? {
        let n = 512
        guard var a = linear(raw, size: n), var b = linear(shown, size: n),
              var out = pixels(sharp, size: size) else { return nil }
        blur(&a, n, channels: 3, radius: 3)
        blur(&b, n, channels: 3, radius: 3)
        // The floor keeps noise in near-black areas from being amplified.
        let gain = zip(a, b).map { Float(($1 + 0.004) / ($0 + 0.004)) }
        let step = Double(n) / Double(size)
        out.withUnsafeMutableBufferPointer { out in
            let out = UnsafeSendable(out)
            DispatchQueue.concurrentPerform(iterations: size) { y in
                let out = out.value
                let sy = min(max((Double(y) + 0.5) * step - 0.5, 0), Double(n) - 1.001)
                let j = Int(sy), v = Float(sy - Double(j))
                for x in 0..<size {
                    let sx = min(max((Double(x) + 0.5) * step - 0.5, 0), Double(n) - 1.001)
                    let i = Int(sx), u = Float(sx - Double(i)), k = (j * n + i) * 3
                    for c in 0..<3 {
                        let top = gain[k + c] * (1 - u) + gain[k + 3 + c] * u
                        let low = gain[k + n * 3 + c] * (1 - u) + gain[k + n * 3 + 3 + c] * u
                        let p = (y * size + x) * 4 + c
                        let value = toLinear[Int(out[p])] * (top * (1 - v) + low * v)
                        out[p] = toDisplay[Int(min(max(value, 0), 1) * 16383)]
                    }
                }
            }
        }
        return image(out, size: size)
    }

    /// Enlarged or reduced once, well, instead of on every video frame.
    static func resized(_ source: CGImage, to size: Int) -> CGImage? {
        source.width == size && source.height == size
            ? source : pixels(source, size: size).flatMap { image($0, size: size) }
    }

    // MARK: - Pixels

    struct UnsafeSendable: @unchecked Sendable {
        let value: UnsafeMutableBufferPointer<UInt8>
        init(_ value: UnsafeMutableBufferPointer<UInt8>) { self.value = value }
    }

    static let toLinear: [Float] = (0..<256).map {
        let c = Float($0) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    static let toDisplay: [UInt8] = (0..<16384).map {
        let c = Float($0) / 16383
        let v = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
        return UInt8((v * 255).rounded())
    }

    private static func context(_ data: UnsafeMutableRawPointer?, _ size: Int) -> CGContext? {
        CGContext(data: data, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// sRGB, four bytes a pixel, top row first.
    static func pixels(_ image: CGImage, size: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = context(buffer.baseAddress, size) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        return drawn ? bytes : nil
    }

    static func image(_ bytes: [UInt8], size: Int) -> CGImage? {
        var bytes = bytes
        return bytes.withUnsafeMutableBytes { context($0.baseAddress, size)?.makeImage() }
    }

    static func linear(_ image: CGImage, size: Int) -> [Double]? {
        guard let bytes = pixels(image, size: size) else { return nil }
        var out = [Double](repeating: 0, count: size * size * 3)
        for i in 0..<size * size {
            for c in 0..<3 { out[i * 3 + c] = Double(toLinear[Int(bytes[i * 4 + c])]) }
        }
        return out
    }

    /// Two box blurs, close to a bell curve; edges repeat.
    static func blur(_ data: inout [Double], _ n: Int, channels: Int, radius: Int) {
        let width = Double(2 * radius + 1)
        var line = [Double](repeating: 0, count: n)
        data.withUnsafeMutableBufferPointer { data in
            for _ in 0..<2 {
                for (step, jump) in [(channels, n * channels), (n * channels, channels)] {
                    for row in 0..<n {
                        for c in 0..<channels {
                            let start = row * jump + c
                            func value(_ i: Int) -> Double { data[start + min(max(i, 0), n - 1) * step] }
                            var sum = (-radius...radius).reduce(0) { $0 + value($1) }
                            for i in 0..<n {
                                line[i] = sum / width
                                sum += value(i + radius + 1) - value(i - radius)
                            }
                            for i in 0..<n { data[start + i * step] = line[i] }
                        }
                    }
                }
            }
        }
    }
}

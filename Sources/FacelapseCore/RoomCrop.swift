import CoreGraphics
import Foundation
import Vision

/// One photo's person, cut out and put in a room under the room's light.
///
/// Only the light on them is changed, by smooth factors: no part of the
/// person is drawn or made up. A photo that would need that (someone in front
/// of them, a shoulder outside the picture) isn't used at all.
enum RoomCrop {
    /// How the person sits in the picture. Wider than the other crops, to
    /// show their shoulders.
    struct Framing {
        var interEye = 0.15, eyeLine = 0.42
    }

    /// Why a photo can't be used. Saved, so photos aren't tried twice.
    enum Problem: String, Error, Codable {
        case monochrome, overexposed, hardShadows
        case noPerson, someoneInFront, cutOff, unclear
    }

    // MARK: - Light

    /// The light on a face, over a grid laid on its 512-pixel crop, and its
    /// average colour. Linear.
    struct Light: Codable {
        static let grid = 64
        var cells: [Float]
        var mean: SIMD3<Float>
    }

    /// 1 in the middle of the face, 0 from its outline on; crop fractions.
    private static func oval(_ x: Double, _ y: Double) -> Double {
        let u = (x - 0.5) / 0.27, v = (y - 0.55) / 0.36
        return min(max(1.6 - 1.6 * (u * u + v * v), 0), 1)
    }

    private static let faceCells: [Double] = {
        let n = Light.grid
        return (0..<n * n).map { oval((Double($0 % n) + 0.5) / Double(n), (Double($0 / n) + 0.5) / Double(n)) }
    }()

    /// Reads the light off a crop, or says why the photo won't do.
    static func light(of raw: CGImage) -> Result<Light, Problem> {
        let n = Light.grid
        guard var cells = SharpCrop.linear(raw, size: n), let bytes = SharpCrop.pixels(raw, size: 256)
        else { return .failure(.unclear) }
        var bright = 0, colourful = 0.0, count = 0
        for y in 0..<256 {
            for x in 0..<256 where oval((Double(x) + 0.5) / 256, (Double(y) + 0.5) / 256) > 0.5 {
                let p = (y * 256 + x) * 4
                let top = max(bytes[p], bytes[p + 1], bytes[p + 2]), low = min(bytes[p], bytes[p + 1], bytes[p + 2])
                if top >= 250 { bright += 1 }
                colourful += Double(top - low) / Double(max(top, 1))
                count += 1
            }
        }
        if colourful / Double(count) < 0.06 { return .failure(.monochrome) }
        if Double(bright) / Double(count) > 0.12 { return .failure(.overexposed) }

        var weight = faceCells, sum = SIMD3<Double>.zero
        for i in 0..<n * n {
            for c in 0..<3 {
                cells[i * 3 + c] *= weight[i]
                sum[c] += cells[i * 3 + c]
            }
        }
        let mean = sum / weight.reduce(0, +)
        SharpCrop.blur(&cells, n, channels: 3, radius: 3)
        SharpCrop.blur(&weight, n, channels: 1, radius: 3)
        for i in 0..<n * n { for c in 0..<3 { cells[i * 3 + c] /= weight[i] + 1e-3 } }

        let stops = (0..<n * n).filter { faceCells[$0] > 0.45 }.map { log2(cells[$0 * 3 + 1] + 1e-3) }.sorted()
        if stops[stops.count * 95 / 100] - stops[stops.count * 5 / 100] > 3.5 { return .failure(.hardShadows) }
        return .success(Light(cells: cells.map(Float.init), mean: SIMD3(mean)))
    }

    /// The light everyone is brought to: the middle of the person's own
    /// photos, so nobody's skin turns lighter or darker than it is.
    static func typical(_ lights: [Light]) -> Light? {
        guard let first = lights.first else { return nil }
        func middle(_ values: [Float]) -> Float { values.sorted()[values.count / 2] }
        var out = first
        for i in out.cells.indices { out.cells[i] = middle(lights.map { $0.cells[i] }) }
        for c in 0..<3 { out.mean[c] = middle(lights.map { $0.mean[c] }) }
        return out
    }

    /// What to multiply a photo by, over the grid, to bring its light to
    /// `wanted`. `everywhere` applies outside the face.
    private static func change(
        from light: Light, to wanted: Light
    ) -> (cells: [Float], everywhere: SIMD3<Float>) {
        let grey = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let strength = (wanted.mean * grey).sum() / max((light.mean * grey).sum(), 1e-4)
        var all = wanted.mean / (light.mean + 1e-4)
        // Tint only so far: hair and clothes aren't skin.
        for c in 0..<3 { all[c] = strength * min(max(all[c] / strength, 0.8), 1.25) }
        let n = Light.grid
        var reach = faceCells
        SharpCrop.blur(&reach, n, channels: 1, radius: 3)
        var cells = [Float](repeating: 0, count: n * n * 3)
        for i in 0..<n * n {
            let edge = Double(min(i % n, n - 1 - i % n, i / n, n - 1 - i / n)) / 3
            let near = Float(reach[i] * min(edge, 1))
            for c in 0..<3 {
                let local = (wanted.cells[i * 3 + c] + 0.004) / (light.cells[i * 3 + c] + 0.004) / all[c]
                cells[i * 3 + c] = all[c] * (pow(min(max(local, 0.45), 2.2), 0.75) * near + 1 - near)
            }
        }
        return (cells, all)
    }

    // MARK: - Cutting out

    /// Values over an `n` by `n` square, read in between.
    private struct Plane {
        let n: Int, channels: Int
        let values: [Float]

        /// `x` and `y` as fractions of the square; outside, the edge repeats.
        @inline(__always) func at(_ x: Float, _ y: Float, _ c: Int = 0) -> Float {
            let px = min(max(x * Float(n) - 0.5, 0), Float(n) - 1.001)
            let py = min(max(y * Float(n) - 0.5, 0), Float(n) - 1.001)
            let i = Int(px), j = Int(py), u = px - Float(i), v = py - Float(j)
            let k = (j * n + i) * channels + c
            return (values[k] * (1 - u) + values[k + channels] * u) * (1 - v)
                + (values[k + n * channels] * (1 - u) + values[k + n * channels + channels] * u) * v
        }
    }

    private static func read(_ buffer: CVPixelBuffer) -> (width: Int, height: Int, values: [Float])? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        var values = [Float](repeating: 0, count: width * height)
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<height {
                let line = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width { values[y * width + x] = Float(line[x]) / 255 }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<height {
                let line = base.advanced(by: y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<width { values[y * width + x] = line[x] }
            }
        default: return nil
        }
        return (width, height, values)
    }

    /// Resampled to `n` by `n`.
    private static func plane(_ buffer: CVPixelBuffer, _ n: Int) -> [Float]? {
        guard let source = read(buffer) else { return nil }
        let (width, height, values) = source
        if width == n, height == n { return values }
        var out = [Float](repeating: 0, count: n * n)
        for y in 0..<n {
            let sy = min(max((Double(y) + 0.5) * Double(height) / Double(n) - 0.5, 0), Double(height) - 1.001)
            let j = Int(sy) * width, v = Float(sy - sy.rounded(.down))
            for x in 0..<n {
                let sx = min(max((Double(x) + 0.5) * Double(width) / Double(n) - 0.5, 0), Double(width) - 1.001)
                let k = j + Int(sx), u = Float(sx - sx.rounded(.down))
                out[y * n + x] = (values[k] * (1 - u) + values[k + 1] * u) * (1 - v)
                    + (values[k + width] * (1 - u) + values[k + width + 1] * u) * v
            }
        }
        return out
    }

    private static let vision = NSLock()

    /// How much of each pixel is the person whose face is in the middle, or
    /// why they can't be cut out whole. `covered` is 1 where the photo is.
    static func cutOut(
        _ picture: CGImage, covered: [Float], framing: Framing
    ) throws -> [Float] {
        let n = picture.width
        let people = VNGeneratePersonSegmentationRequest()
        people.qualityLevel = .accurate
        people.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let each = VNGeneratePersonInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: picture)
        // One at a time: many at once wait for each other forever.
        try vision.withLock { try handler.perform([people, each]) }
        guard let all = people.results?.first.flatMap({ plane($0.pixelBuffer, n) }),
              let found = each.results?.first
        else { throw Problem.noPerson }
        // Whoever holds most of the face.
        var votes: [Int: Int] = [:]
        let label = found.instanceMask
        if let labels = read(label) {
            for dy in 0..<5 {
                for dx in -2...2 {
                    let x = 0.5 + Double(dx) * 0.2 * framing.interEye
                    let y = framing.eyeLine + Double(dy) * 0.25 * framing.interEye
                    let id = labels.values[
                        Int(y * Double(labels.height)) * labels.width + Int(x * Double(labels.width))] * 255
                    votes[Int(id.rounded()), default: 0] += 1
                }
            }
        }
        guard let who = votes.max(by: { $0.value < $1.value })?.key, who > 0,
              let own = plane(try vision.withLock({
                  try found.generateScaledMaskForImage(forInstances: [who], from: handler)
              }), n)
        else { throw Problem.noPerson }

        var alpha = [Float](repeating: 0, count: n * n)
        for i in 0..<n * n {
            alpha[i] = min(min(max((own[i] - 0.06) / 0.82, 0), 1), min(all[i] * 1.02, 1)) * covered[i]
        }
        try check(alpha, own: own, all: all, covered: covered, n: n, framing: framing)
        return alpha
    }

    /// Judged on a small copy, `m` pixels across.
    static func check(
        _ alpha: [Float], own: [Float], all: [Float], covered: [Float], n: Int, framing: Framing
    ) throws {
        let m = 360
        func small(_ values: [Float]) -> [Double] {
            (0..<m * m).map { Double(values[((($0 / m) * 2 + 1) * n / (2 * m)) * n + (($0 % m) * 2 + 1) * n / (2 * m)]) }
        }
        let a = small(alpha), mine = small(own), anyone = small(all), photo = small(covered)
        // Thresholds were set on crops framed 0.24.
        let scale = framing.interEye / 0.24
        var near = a.map { $0 > 0.5 ? 1.0 : 0 }
        SharpCrop.blur(&near, m, channels: 1, radius: max(1, Int((3.5 * scale).rounded())))
        let chest = Int((framing.eyeLine + 2.2 * framing.interEye) * Double(m))

        var outline = 0, touching = 0, unsure = 0, lost = 0
        for y in 0..<m {
            for x in 0..<m {
                let i = y * m + x
                if near[i] > 0.02, a[i] <= 0.5, y < min(chest, m) {
                    outline += 1
                    if anyone[i] > 0.5, mine[i] < 0.35 { touching += 1 }
                }
                if mine[i] > 0.15, mine[i] < 0.75, y < min(chest, m) { unsure += 1 }
                // The person going on where the photo stops.
                if photo[i] < 0.5 {
                    let beside = [(x - 3, y), (x + 3, y), (x, y - 3), (x, y + 3)]
                    if beside.contains(where: { (px, py) in
                        px >= 0 && py >= 0 && px < m && py < m && a[py * m + px] > 0.5
                    }) { lost += 1 }
                }
            }
        }
        if Double(touching) / Double(max(outline, 1)) > 0.27 { throw Problem.someoneInFront }
        // Three pixels deep, so this is about 3% of the picture's width.
        if lost > 3 * m * 3 / 100 { throw Problem.cutOff }
        // Shoulders, or at least a neck, down to the bottom of the picture.
        let base = (0..<m).filter { a[(m - 3) * m + $0] > 0.5 }.count
        if base < m * 18 / 100 {
            throw photo[(m - 3) * m + m / 2] < 0.5 ? Problem.cutOff : Problem.someoneInFront
        }
        if Double(unsure) / Double(m * m) > 0.06 * scale { throw Problem.unclear }
    }

    // MARK: - Putting it together

    /// `image` turned and scaled so the eyes land where `framing` wants them;
    /// clear where the photo doesn't reach.
    static func framed(
        _ image: CGImage, left: CGPoint, right: CGPoint, framing: Framing, size: Int
    ) -> (picture: CGImage, covered: [Float])? {
        let n = Double(size), height = Double(image.height)
        guard let t = FaceAligner.similarityPoints(
            sourceLeft: CGPoint(x: left.x, y: height - left.y),
            sourceRight: CGPoint(x: right.x, y: height - right.y),
            targetLeft: CGPoint(x: (0.5 - framing.interEye / 2) * n, y: (1 - framing.eyeLine) * n),
            targetRight: CGPoint(x: (0.5 + framing.interEye / 2) * n, y: (1 - framing.eyeLine) * n))
        else { return nil }
        let place = CGAffineTransform(a: t.a, b: t.b, c: -t.b, d: t.a, tx: t.c.x, ty: t.c.y)
        let whole = CGRect(x: 0, y: 0, width: size, height: size)
        guard let colour = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let mask = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = mask.data
        else { return nil }
        colour.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        colour.fill(whole)
        colour.interpolationQuality = .high
        colour.concatenate(place)
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        colour.draw(image, in: area)
        // Two pixels in, clear of the photo's softened border.
        let inset = 2 / Double(hypot(t.a, t.b))
        mask.setFillColor(gray: 0, alpha: 1)
        mask.fill(whole)
        mask.concatenate(place)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fill(area.insetBy(dx: inset, dy: inset))
        guard let picture = colour.makeImage() else { return nil }
        let values = bytes.assumingMemoryBound(to: UInt8.self)
        return (picture, (0..<size * size).map { Float(values[$0]) / 255 })
    }

    /// The person in `picture` moved into `room`.
    static func place(
        _ picture: CGImage, alpha: [Float], in room: Room,
        light: Light, wanted: Light, framing: Framing
    ) -> CGImage? {
        let n = picture.width, m = n / 4
        guard let photo = SharpCrop.pixels(picture, size: n),
              let behind = SharpCrop.pixels(room.square(size: n), size: n),
              let smallPhoto = SharpCrop.linear(picture, size: m),
              let smallRoom = SharpCrop.linear(room.square(size: n), size: m)
        else { return nil }

        // Half-clear hair still has the old background in it. The person's
        // own colour, and the old background's, are averaged from around
        // (Forte's "blur fusion"), and the difference is taken out below.
        var part = [Double](repeating: 0, count: m * m)
        for y in 0..<m {
            for x in 0..<m {
                var sum: Float = 0
                for dy in 0..<4 { for dx in 0..<4 { sum += alpha[(y * 4 + dy) * n + x * 4 + dx] } }
                part[y * m + x] = Double(sum / 16)
            }
        }
        var front = smallPhoto, back = smallPhoto
        for radius in [12, 2] {
            var f = [Double](repeating: 0, count: m * m * 3), b = f, wf = part, wb = part.map { 1 - $0 }
            for i in 0..<m * m {
                for c in 0..<3 {
                    f[i * 3 + c] = front[i * 3 + c] * part[i]
                    b[i * 3 + c] = smallPhoto[i * 3 + c] * (1 - part[i])
                }
            }
            SharpCrop.blur(&f, m, channels: 3, radius: radius); SharpCrop.blur(&wf, m, channels: 1, radius: radius)
            SharpCrop.blur(&b, m, channels: 3, radius: radius); SharpCrop.blur(&wb, m, channels: 1, radius: radius)
            for i in 0..<m * m {
                for c in 0..<3 {
                    let k = i * 3 + c
                    f[k] /= wf[i] + 1e-4
                    back[k] = b[k] / (wb[i] + 1e-4)
                    front[k] = min(max(f[k] + part[i] * (smallPhoto[k] - part[i] * f[k] - (1 - part[i]) * back[k]), 0), 1)
                }
            }
        }
        // A little of the room's light spills over the person's edge.
        var spill = [Double](repeating: 0, count: m * m * 3)
        for i in 0..<m * m { for c in 0..<3 { spill[i * 3 + c] = smallRoom[i * 3 + c] * (1 - part[i]) } }
        SharpCrop.blur(&spill, m, channels: 3, radius: 6)

        let own = Plane(n: m, channels: 3, values: front.map(Float.init))
        let old = Plane(n: m, channels: 3, values: back.map(Float.init))
        let edge = Plane(n: m, channels: 3, values: spill.map(Float.init))
        let change = change(from: light, to: wanted)
        let gain = Plane(n: Light.grid, channels: 3, values: change.cells)
        let zoom = Float(FaceAligner.Canonical.interEye / framing.interEye)
        let lamp = room.light
        let linear = SharpCrop.toLinear, display = SharpCrop.toDisplay

        var out = behind
        out.withUnsafeMutableBufferPointer { buffer in
            let shared = SharpCrop.UnsafeSendable(buffer)
            DispatchQueue.concurrentPerform(iterations: n) { row in
                let out = shared.value
                let y = (Float(row) + 0.5) / Float(n)
                let faceY = 0.45 + (y - Float(framing.eyeLine)) * zoom
                for column in 0..<n {
                    let i = row * n + column, a = alpha[i]
                    guard a > 0.002 else { continue }
                    let x = (Float(column) + 0.5) / Float(n)
                    let faceX = 0.5 + (x - 0.5) * zoom
                    let onFace = faceX > 0 && faceX < 1 && faceY > 0 && faceY < 1
                    let side = lamp.left + (lamp.right - lamp.left) * x
                    for c in 0..<3 {
                        var colour = linear[Int(photo[i * 4 + c])]
                        if a < 0.99 {
                            let f = own.at(x, y, c), b = old.at(x, y, c)
                            colour = min(max(f + a * (colour - a * f - (1 - a) * b), 0), 1)
                        }
                        colour *= (onFace ? gain.at(faceX, faceY, c) : change.everywhere[c]) * side * lamp.tint[c]
                        let result = colour * a + linear[Int(behind[i * 4 + c])] * (1 - a) + edge.at(x, y, c) * 0.1 * a
                        out[i * 4 + c] = display[Int(min(max(result, 0), 1) * 16383)]
                    }
                }
            }
        }
        return SharpCrop.image(out, size: n)
    }

    /// Whether the photo has picture enough around the face for `framing`,
    /// from the library's face size alone, so nothing is downloaded for it.
    static func fits(_ frame: Frame, framing: Framing = Framing()) -> Bool {
        let w = Double(frame.pixelWidth), h = Double(frame.pixelHeight)
        guard w > 0, h > 0, frame.size > 0 else { return false }
        // The same model as `FaceAligner.alignFromDatabaseRect`; y up.
        let radius = frame.size / 2 * max(w, h), width = 1.5 * radius / framing.interEye
        let (s, c) = (sin(frame.roll), cos(frame.roll))
        let eyes = CGPoint(x: frame.centerX * w - radius * 0.25 * s, y: frame.centerY * h + radius * 0.25 * c)
        return [(0.5, 0.99), (0.25, 0.95), (0.75, 0.95)].allSatisfy { x, y in
            let dx = (x - 0.5) * width, dy = (framing.eyeLine - y) * width
            let px = eyes.x + dx * c - dy * s, py = eyes.y + dx * s + dy * c
            return px >= 0 && py >= 0 && px <= w && py <= h
        }
    }
}

// MARK: - Keeping them

extension CropCache {
    /// Shown instead of every other version while set.
    public static var room: Room?

    public func roomURL(for frame: Frame, room: Room) -> URL {
        cropURL(faceUUID: frame.faceUUID, tier: "room-\(room.rawValue)")
    }

    public func hasRoom(_ frame: Frame, room: Room) -> Bool {
        FileManager.default.fileExists(atPath: roomURL(for: frame, room: room).path)
    }

    /// Photos a room can't use, and why, as found so far.
    public struct RoomNotes: Codable, Equatable, Sendable {
        /// Raise it when the checks change: every photo is then tried again.
        static let current = 1
        var version = RoomNotes.current
        public var problems: [String: String] = [:]
        public init() {}

        public func allows(_ frame: Frame) -> Bool {
            problems[frame.faceUUID] == nil && RoomCrop.fits(frame)
        }
    }

    private func roomNotesURL(_ personPK: Int64) -> URL {
        directory.appendingPathComponent("room-notes-\(personPK).json")
    }

    public func roomNotes(personPK: Int64) -> RoomNotes {
        guard let data = try? Data(contentsOf: roomNotesURL(personPK)),
              let notes = try? JSONDecoder().decode(RoomNotes.self, from: data),
              notes.version == RoomNotes.current else { return RoomNotes() }
        return notes
    }

    private func roomLightURL(_ personPK: Int64) -> URL {
        directory.appendingPathComponent("room-light-\(personPK).json")
    }

    /// Whether `roomLight` is settled, so photos can be made before all of
    /// the person's are here.
    public func hasRoomLight(personPK: Int64) -> Bool {
        FileManager.default.fileExists(atPath: roomLightURL(personPK).path)
    }

    /// The person's usual light, from photos across `frames`; worked out once
    /// and kept, so photos made later match the first ones.
    func roomLight(personPK: Int64, frames: [Frame]) -> RoomCrop.Light? {
        let url = roomLightURL(personPK)
        if let data = try? Data(contentsOf: url),
           let light = try? JSONDecoder().decode(RoomCrop.Light.self, from: data),
           light.cells.count == RoomCrop.Light.grid * RoomCrop.Light.grid * 3 { return light }
        let step = max(1, frames.count / 60)
        let lights = stride(from: 0, to: frames.count, by: step).compactMap { i -> RoomCrop.Light? in
            guard let raw = TimelapseExporter.decodedImage(rawURL(for: frames[i])),
                  case .success(let light) = RoomCrop.light(of: raw) else { return nil }
            return light
        }
        guard let light = RoomCrop.typical(lights) else { return nil }
        if let data = try? JSONEncoder().encode(light) { _ = try? writeAtomic(data, to: url) }
        return light
    }

    /// Makes one photo's room version; throws `RoomCrop.Problem` when it can't be.
    func makeRoom(for frame: Frame, room: Room, wanted: RoomCrop.Light, size: Int, allowNetwork: Bool) throws {
        guard let raw = TimelapseExporter.decodedImage(rawURL(for: frame)) else {
            throw AssetLoadError.failed("no crop")
        }
        let light = try RoomCrop.light(of: raw).get()
        let framing = RoomCrop.Framing()
        // Enough of the original for `size` pixels, where it has them.
        let across = frame.size * 0.75 / framing.interEye
        let most = max(frame.pixelWidth, frame.pixelHeight)
        let decode = max(decodeSize(for: frame), min(most, Int(Double(size) / max(across, 0.05))))
        let image = try imageLoader(frame.assetUUID, decode, allowNetwork)
        let eyes: (left: CGPoint, right: CGPoint)
        if let exact = try SharpCrop.eyes(frame: frame, image: image, matching: raw) {
            eyes = exact
        } else {
            let found = try FaceAligner.detectForFrame(frame: frame, image: image)
            eyes = (found.left, found.right)
        }
        guard let (picture, covered) = RoomCrop.framed(
            image, left: eyes.left, right: eyes.right, framing: framing, size: size)
        else { throw RoomCrop.Problem.unclear }
        let alpha = try RoomCrop.cutOut(picture, covered: covered, framing: framing)
        guard let made = RoomCrop.place(
            picture, alpha: alpha, in: room, light: light, wanted: wanted, framing: framing)
        else { throw RoomCrop.Problem.unclear }
        _ = try writeAtomic(try ImageOutput.jpegData(from: made, quality: 0.93), to: roomURL(for: frame, room: room))
    }

    public struct RoomResult: Sendable {
        public init() {}
        public var made = 0
        /// Photos that couldn't be loaded; worth another try some other day.
        public var missing: Set<String> = []
        public var notes = RoomNotes()
    }

    /// Makes the room versions of `frames`, leaving out those that can't be.
    /// Their light is what `everyone`, the person's prepared photos, have in
    /// common. `onProgress` comes from a worker thread.
    public func makeRooms(
        personPK: Int64, frames: [Frame], everyone: [Frame], room: Room,
        size: Int = CropCache.sharpSize, allowNetwork: Bool,
        onProgress: @escaping (Int, Int) -> Void = { _, _ in },
        shouldStop: @escaping () -> Bool = { false }
    ) -> RoomResult {
        var result = RoomResult()
        result.notes = roomNotes(personPK: personPK)
        let todo = frames.filter { !hasRoom($0, room: room) && result.notes.allows($0) }
        guard !todo.isEmpty, let wanted = roomLight(personPK: personPK, frames: everyone) else { return result }
        let lock = NSLock()
        var next = 0, done = 0
        DispatchQueue.concurrentPerform(iterations: min(3, todo.count)) { _ in
            while !shouldStop() {
                lock.lock()
                let index = next
                next += 1
                lock.unlock()
                guard index < todo.count else { return }
                let frame = todo[index]
                var problem: RoomCrop.Problem?, missing = false
                autoreleasepool {
                    do {
                        try makeRoom(for: frame, room: room, wanted: wanted, size: size, allowNetwork: allowNetwork)
                    } catch let found as RoomCrop.Problem {
                        problem = found
                    } catch is AlignmentError {
                        problem = .unclear
                    } catch {
                        missing = true
                    }
                }
                lock.lock()
                done += 1
                if missing { result.missing.insert(frame.faceUUID) }
                else if let problem { result.notes.problems[frame.faceUUID] = problem.rawValue }
                else { result.made += 1 }
                let count = done
                lock.unlock()
                onProgress(count, todo.count)
            }
        }
        if let data = try? JSONEncoder().encode(result.notes) {
            _ = try? writeAtomic(data, to: roomNotesURL(personPK))
        }
        return result
    }
}

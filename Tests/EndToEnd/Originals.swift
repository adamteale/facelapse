import CoreGraphics
import Foundation
import ImageIO

/// The drawn photos the pretend library is made of. Where the eyes are was
/// noted when they were drawn, so what the app should show can be worked out
/// without using any of the app's own code.
struct Original: Decodable {
    let uuid: String, person: String
    /// Unix seconds.
    let date: Double
    /// Pixels from the top left.
    let leftEye: [Double], rightEye: [Double]

    static let size = (width: 800.0, height: 600.0)
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Photos")

    static func all() throws -> [Original] {
        try JSONDecoder().decode(
            [Original].self, from: Data(contentsOf: folder.appendingPathComponent("photos.json")))
    }

    /// As the timeline's strip names it.
    var day: String { label("yyyy-MM-dd") }
    /// As the player labels it.
    var month: String { label("MMMM yyyy") }

    private func label(_ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: Date(timeIntervalSince1970: date))
    }

    /// The photo turned and scaled so the eyes sit where the app puts them.
    func linedUp() throws -> Picture {
        let photo = try Picture.load(Self.folder.appendingPathComponent(uuid + ".jpg"))
        let side = Double(Picture.side)
        let dx = rightEye[0] - leftEye[0], dy = rightEye[1] - leftEye[1]
        let scale = 0.24 * side / hypot(dx, dy)
        // Core Graphics counts y from the bottom.
        let middle = CGPoint(x: (leftEye[0] + rightEye[0]) / 2,
                             y: Self.size.height - (leftEye[1] + rightEye[1]) / 2)
        return Picture { context in
            context.translateBy(x: side * 0.5, y: side * 0.55)
            context.rotate(by: atan2(dy, dx))
            context.scaleBy(x: scale, y: scale)
            context.draw(photo, in: CGRect(
                x: -middle.x, y: -middle.y, width: Self.size.width, height: Self.size.height))
        }
    }
}

extension Picture {
    /// The biggest difference between the two in a box (fractions, y down),
    /// as means over it: 0 to 255.
    func difference(from other: Picture, in box: CGRect) -> Double {
        let mine = mean(box), its = other.mean(box)
        return zip(mine, its).map { abs($0 - $1) }.max()!
    }

    private func mean(_ box: CGRect) -> [Double] {
        let side = Double(Self.side)
        var sum = [0.0, 0, 0], count = 0.0
        for y in Int(box.minY * side)..<Int(box.maxY * side) {
            for x in Int(box.minX * side)..<Int(box.maxX * side) {
                for c in 0..<3 { sum[c] += Double(pixels[(y * Self.side + x) * 4 + c]) }
                count += 1
            }
        }
        return sum.map { $0 / count }
    }
}

/// A small copy of a picture, for comparing.
struct Picture {
    static let side = 160
    fileprivate var pixels: [UInt8]

    init(_ draw: (CGContext) -> Void) {
        let side = Self.side
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.interpolationQuality = .high
            draw(context)
        }
        pixels = bytes
    }

    /// The middle square of `image`.
    init(_ image: CGImage) {
        let side = Double(Self.side), short = Double(min(image.width, image.height))
        let width = Double(image.width) / short * side, height = Double(image.height) / short * side
        self.init {
            $0.draw(image, in: CGRect(
                x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        }
    }

    static func load(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    /// Halfway between two pictures: what a plain fade shows.
    static func fade(_ a: Picture, _ b: Picture) -> Picture {
        var middle = a
        for i in a.pixels.indices {
            middle.pixels[i] = UInt8((Int(a.pixels[i]) + Int(b.pixels[i]) + 1) / 2)
        }
        return middle
    }

    /// Mean difference per colour channel, 0 to 255, leaving out the edges:
    /// they hold the date, and the app fills them in where a photo ends.
    /// `coarse` compares patches instead of pixels, because Apple's face
    /// finder places a drawn eye only roughly.
    func difference(from other: Picture, coarse: Bool = false) -> Double {
        let patch = coarse ? 8 : 1, side = Self.side
        var total = 0.0, count = 0.0
        for y in stride(from: side / 10, to: side * 4 / 5, by: patch) {
            for x in stride(from: side / 10, to: side * 9 / 10, by: patch) {
                for channel in 0..<3 {
                    var gap = 0
                    for row in y..<y + patch {
                        for column in x..<x + patch {
                            let i = (row * side + column) * 4 + channel
                            gap += Int(pixels[i]) - Int(other.pixels[i])
                        }
                    }
                    total += Double(abs(gap)) / Double(patch * patch)
                    count += 1
                }
            }
        }
        return total / count
    }

    /// Mean difference over the eyes, nose and mouth only, pixel by pixel.
    func faceDifference(from other: Picture) -> Double {
        let side = Self.side
        var gaps: [Int] = []
        for y in side * 3 / 8..<side * 3 / 4 {
            for x in side * 9 / 32..<side * 23 / 32 {
                for channel in 0..<3 {
                    let i = (y * side + x) * 4 + channel
                    gaps.append(abs(Int(pixels[i]) - Int(other.pixels[i])))
                }
            }
        }
        return Double(gaps.reduce(0, +)) / Double(gaps.count)
    }
}

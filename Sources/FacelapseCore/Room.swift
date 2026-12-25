import CoreGraphics
import CoreImage
import Foundation

/// The places a person can be shown in, one for the whole timeline. Drawn
/// here, and far out of focus, so they belong to nobody and need no files.
public enum Room: String, CaseIterable, Codable, Sendable {
    case living, library, studio

    public var title: String {
        switch self {
        case .living: return "Living room"
        case .library: return "Library"
        case .studio: return "Studio backdrop"
        }
    }

    /// How its light falls on whoever sits there: strength at the left and
    /// right edge, and its colour.
    var light: (left: Float, right: Float, tint: SIMD3<Float>) {
        switch self {
        case .living: return (1.14, 0.84, SIMD3(1.0, 1.0, 1.0))
        case .library: return (0.88, 1.10, SIMD3(1.03, 1.0, 0.94))
        case .studio: return (1.10, 0.90, SIMD3(1.0, 1.0, 1.0))
        }
    }

    /// Height over width of `picture`. The person's photo is the square at
    /// its bottom; what's above is for tall videos.
    static let aspect = 1.5

    /// The room `width` pixels across, always exactly the same.
    func picture(width: Int) -> CGImage {
        let key = "\(rawValue)-\(width)"
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if let made = Self.made[key] { return made }
        let image = draw(width: width)
        Self.made = Self.made.filter { $0.key.hasPrefix(rawValue) }
        Self.made[key] = image
        return image
    }

    private static let lock = NSLock()
    private static var made: [String: CGImage] = [:]

    private func draw(width: Int) -> CGImage {
        // It is all blur, so the drawing itself can be small.
        let w = 480.0, h = w * Self.aspect
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // 16 bits, or the shading on the wall comes out in stripes.
        let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 16,
                            bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue)!
        // Fractions of the square: (0, 0) its top left, y down, up to -0.5.
        ctx.translateBy(x: 0, y: w)
        ctx.scaleBy(x: w, y: -w)
        func colour(_ hex: Int, _ alpha: Double = 1) -> CGColor {
            CGColor(srgbRed: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                    blue: Double(hex & 255) / 255, alpha: alpha)
        }
        func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ hex: Int) {
            ctx.setFillColor(colour(hex))
            ctx.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        func shade(_ colours: [(Int, Double)], from a: CGPoint, to b: CGPoint) {
            let gradient = CGGradient(
                colorsSpace: space, colors: colours.map { colour($0.0, $0.1) } as CFArray, locations: nil)!
            ctx.drawLinearGradient(gradient, start: a, end: b,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        func glow(_ hex: Int, _ alpha: Double, at p: CGPoint, radius: Double) {
            let gradient = CGGradient(
                colorsSpace: space, colors: [colour(hex, alpha), colour(hex, 0)] as CFArray, locations: nil)!
            ctx.drawRadialGradient(gradient, startCenter: p, startRadius: 0,
                                   endCenter: p, endRadius: radius, options: [])
        }
        var seed: UInt64 = 7
        func chance(_ range: ClosedRange<Double>) -> Double {   // the same every time
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + Double(seed >> 33) / Double(1 << 31) * (range.upperBound - range.lowerBound)
        }
        let blur: Double
        switch self {
        case .living:
            blur = 0.021
            box(-0.1, -0.6, 1.2, 1.7, 0xC2B8AB)                     // wall
            box(-0.1, 0.80, 1.2, 0.4, 0x8A6E55)                     // sideboard
            box(-0.1, 0.795, 1.2, 0.012, 0xA98A6C)
            box(-0.05, -0.32, 0.30, 0.98, 0xF4F6F6)                 // window
            for x in [0.10] { box(x, -0.32, 0.014, 0.98, 0xD8D2C8) }
            for y in [-0.02, 0.30] { box(-0.05, y, 0.30, 0.014, 0xD8D2C8) }
            box(0.25, -0.45, 0.085, 1.25, 0xDDD5C8)                 // curtain
            box(0.275, -0.45, 0.012, 1.25, 0xC6BCAD)
            box(0.725, 0.08, 0.215, 0.27, 0x6F5A47)                 // picture
            box(0.745, 0.10, 0.175, 0.23, 0x8FA3A2)
            ctx.setFillColor(colour(0xB9B28F)); ctx.fillEllipse(in: CGRect(x: 0.77, y: 0.20, width: 0.13, height: 0.11))
            for _ in 0..<60 {                                       // plant
                ctx.saveGState()
                ctx.translateBy(x: 0.86 + chance(-0.09...0.09), y: 0.63 + chance(-0.11...0.10))
                ctx.rotate(by: chance(0...3.14))
                ctx.setFillColor(colour([0x5F7A4C, 0x74905C, 0x4C6540, 0x87A26C][Int(chance(0...3.99))]))
                ctx.fillEllipse(in: CGRect(x: -0.055, y: -0.013, width: 0.11, height: 0.026))
                ctx.restoreGState()
            }
            box(0.80, 0.735, 0.115, 0.075, 0xB58A62)
            shade([(0xFFFFFF, 0.18), (0x3A2E24, 0.34)], from: .zero, to: CGPoint(x: 1, y: 0.1))
        case .library:
            blur = 0.017
            box(-0.1, -0.6, 1.2, 1.7, 0x3E2D22)
            let spines = [0x7A3B2E, 0x2F4A4A, 0x8C6A3F, 0x4A3A52, 0xA58A62, 0x5A2C28, 0x31415A, 0x6C6A48, 0xB09A7A]
            for shelf in 0..<7 {
                let floor = -0.42 + Double(shelf) * 0.235
                var x = -0.02
                while x < 1.02 {
                    let width = chance(0.016...0.036), tall = chance(0.13...0.19)
                    box(x, floor - tall, width, tall, spines[Int(chance(0...8.99))])
                    x += width + (chance(0...1) > 0.93 ? 0.05 : 0.002)
                }
                box(-0.1, floor, 1.2, 0.022, 0x6B4A31)
            }
            for x in [0.335, 0.70] { box(x, -0.6, 0.024, 1.7, 0x6B4A31) }
            shade([(0x120C08, 0.62), (0x120C08, 0.22)], from: .zero, to: CGPoint(x: 1, y: 0))
            glow(0xFFC98A, 0.75, at: CGPoint(x: 0.93, y: 0.30), radius: 0.46)   // lamp
            ctx.setFillColor(colour(0xFFE3B8))
            ctx.fillEllipse(in: CGRect(x: 0.86, y: 0.20, width: 0.15, height: 0.17))
        case .studio:
            blur = 0.02
            box(-0.1, -0.6, 1.2, 1.7, 0x565452)
            glow(0x8D8A86, 0.95, at: CGPoint(x: 0.44, y: 0.42), radius: 0.85)
            shade([(0x000000, 0.22), (0x000000, 0)], from: CGPoint(x: 0, y: 1), to: CGPoint(x: 0, y: 0.55))
        }
        let scale = Double(width) / w
        let picture = CIImage(cgImage: ctx.makeImage()!).clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur * w])
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let full = CGRect(x: 0, y: 0, width: width, height: Int((Double(width) * Self.aspect).rounded()))
        return CIContext().createCGImage(picture, from: full, format: .RGBA8, colorSpace: space)!
    }

    /// The part behind the person, `size` pixels square.
    func square(size: Int) -> CGImage {
        let whole = picture(width: size)
        return whole.cropping(to: CGRect(x: 0, y: whole.height - size, width: size, height: size))!
    }
}

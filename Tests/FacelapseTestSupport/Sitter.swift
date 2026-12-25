import CoreGraphics
import FacelapseCore
import Foundation
import ImageIO

/// Someone to cut out of a photo: Apple's person finder doesn't take the
/// drawn people for people, but it does take the Mona Lisa (public domain).
public enum Sitter {
    /// Of every photo, in pixels.
    public static let width = 660, height = 960
    /// Where her face is in the photo moved by `shift`: fractions, y up.
    public static func face(shift: Int) -> (x: Double, y: Double, size: Double) {
        (Double(347 - shift) / Double(width), 1 - 330 / Double(height), 0.2)
    }

    /// A photo of her: `shift` (0–60) moves the camera, `light` makes it
    /// darker or brighter.
    public static func photo(shift: Int = 0, light: Double = 1) throws -> CGImage {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("MonaLisa.jpg")
        let painting = CGImageSourceCreateImageAtIndex(
            CGImageSourceCreateWithURL(file as CFURL, nil)!, 0, nil)!
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(painting, in: CGRect(
            x: -shift, y: height - painting.height, width: painting.width, height: painting.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let gain = pow(light, 1 / 2.2)
        for i in 0..<width * height * 4 { bytes[i] = UInt8(min(Double(bytes[i]) * gain, 255)) }
        return context.makeImage()!
    }

    public static func jpeg(shift: Int = 0, light: Double = 1) throws -> Data {
        try ImageOutput.jpegData(from: try photo(shift: shift, light: light), quality: 0.92)
    }
}

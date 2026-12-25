import Accelerate
import CoreGraphics
import Foundation

/// The outline of an exported video. Photos are square with the face in the
/// middle, so taller shapes lose the photo's sides, never its top or bottom.
public enum ExportShape: String, CaseIterable, Sendable {
    /// 1:1, the whole photo.
    case square
    /// 4:5, an Instagram post.
    case portrait
    /// 9:16, a story, reel or phone screen. Filling it with the photo would
    /// cut into the cheeks, so it holds the portrait picture and carries the
    /// photo's edges on, blurred, above and below.
    case story

    /// Video size in pixels for a given width; both sides even, as encoders
    /// need.
    public func size(width: Int) -> (width: Int, height: Int) {
        let w = max(2, width - width % 2)
        let height: Int
        switch self {
        case .square: height = w
        case .portrait: height = w * 5 / 4
        case .story: height = w * 16 / 9
        }
        return (w, height - height % 2)
    }

    /// Where the square photo goes: centred, wider than the video for the
    /// tall shapes.
    /// In a room it stands at the bottom, larger: the room goes on above it.
    func photoRect(in canvas: CGRect, room: Bool = false) -> CGRect {
        if room, self == .story {
            let side = (canvas.width * 1.45).rounded()
            return CGRect(x: canvas.midX - side / 2, y: canvas.minY, width: side, height: side)
        }
        let side = self == .square ? canvas.width : min(canvas.height, canvas.width * 1.25)
        return CGRect(x: canvas.midX - side / 2, y: canvas.midY - side / 2,
                      width: side, height: side)
    }

    /// Height kept clear of the date label. Apps cover the bottom of a story
    /// with their own buttons and captions.
    func labelInset(canvas: CGRect) -> CGFloat {
        self == .story ? canvas.height * 0.18 : 0
    }
}

/// Fills the space above and below a story's photo with the photo's outermost
/// strip, stretched and blurred, fading into the picture without a seam. Only
/// a thin strip: mirroring more of it shows a second forehead and chin.
struct ExportBackdrop {
    private let canvas: CGRect, photo: CGRect
    private let mask: CGImage

    /// nil when the photo already covers the video.
    init?(canvas: CGRect, photo: CGRect) {
        guard photo.minY > canvas.minY else { return nil }
        self.canvas = canvas
        self.photo = photo
        let rows = Int(canvas.height)
        let gap = Double(photo.minY - canvas.minY), fade = Double(photo.height) * 0.09
        // White where the backdrop shows. The photo is centred, so the mask
        // reads the same from either end.
        let bytes = (0..<rows).map { row -> UInt8 in
            let inside = Double(min(row, rows - 1 - row)) - gap
            let t = min(max(inside / fade, 0), 1)
            return UInt8(((1 - t * t * (3 - 2 * t)) * 255).rounded())
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let mask = CGImage(
                width: 1, height: rows, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)
        else { return nil }
        self.mask = mask
    }

    /// Call once the photo is drawn: it works from what's in `context`.
    func draw(in context: CGContext) {
        guard let picture = context.makeImage(), let backdrop = blurred(picture) else { return }
        context.saveGState()
        context.clip(to: canvas, mask: mask)
        context.draw(backdrop, in: canvas)
        context.restoreGState()
    }

    /// Worked out at about 108 pixels wide: it is all blur, and this runs for
    /// every video frame.
    private func blurred(_ picture: CGImage) -> CGImage? {
        let scale = 108 / canvas.width
        let width = 108, height = Int((canvas.height * scale).rounded())
        guard let small = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        small.interpolationQuality = .medium
        small.draw(picture, in: full)
        guard let shrunk = small.makeImage() else { return nil }
        small.interpolationQuality = .high
        let sy = CGFloat(height) / canvas.height
        let strip = photo.height * sy * 0.025
        // One row inside the photo, clear of its anti-aliased edge.
        let bottom = ((photo.minY - canvas.minY) * sy).rounded(.up) + 1
        let top = ((photo.maxY - canvas.minY) * sy).rounded(.down) - 1
        for (edge, gap) in [
            (bottom, CGRect(x: 0, y: 0, width: full.width, height: bottom)),
            (top, CGRect(x: 0, y: top, width: full.width, height: full.height - top)),
        ] {
            small.saveGState()
            small.clip(to: gap)
            let stretch = gap.height / strip
            small.translateBy(x: 0, y: edge * (1 + stretch))
            small.scaleBy(x: 1, y: -stretch)
            small.draw(shrunk, in: full)
            small.restoreGState()
        }
        guard let data = small.data,
              let scratch = malloc(width * height * 4) else { return nil }
        defer { free(scratch) }
        var a = vImage_Buffer(data: data, height: vImagePixelCount(height),
                              width: vImagePixelCount(width), rowBytes: width * 4)
        var b = vImage_Buffer(data: scratch, height: vImagePixelCount(height),
                              width: vImagePixelCount(width), rowBytes: width * 4)
        for _ in 0..<2 {   // each pass is a tent; two are close to Gaussian
            vImageTentConvolve_ARGB8888(
                &a, &b, nil, 0, 0, 15, 15, nil, vImage_Flags(kvImageEdgeExtend))
            memcpy(data, scratch, width * height * 4)
        }
        return small.makeImage()
    }
}

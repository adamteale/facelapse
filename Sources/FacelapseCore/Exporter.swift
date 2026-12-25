import CoreText
import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO

/// Writes the timelapse playlist to a .mov: the same cross-fade math as the
/// player (per-frame hold + trailing fade), rendered frame-by-frame through
/// pixel-buffer-bound CGContexts and encoded with AVAssetWriter.
public enum TimelapseExporter {
    public struct Options {
        /// Playlist frames advancing per content-second.
        public var contentFPS: Double = Pacing().photosPerSecond
        /// Fade length in 60 Hz display frames — the SAME unit as the
        /// player's fade slider (`TimelapseRenderer.fadeFrames`, which
        /// renders at 60 fps). The fade occupies the last
        /// `fadeFrames · contentFPS / 60` of each playlist slot (clamped to
        /// 0.9, exactly like the player), independent of the export's
        /// displayFPS — a 30 fps export samples the same timeline.
        /// (This used to be computed against displayFPS, which made a
        /// default 3-frame fade swallow the ENTIRE playlist slot at
        /// contentFPS 10 → exports morphed continuously while playback
        /// held each face and faded briefly.)
        public var fadeFrames: Double = Pacing().fadeFrames
        /// Video frames per second. 60 like the player, so a morph gets the
        /// same number of in-between pictures.
        public var displayFPS: Int = 60
        /// Output width (even values; 512 = native crop scale). `shape`
        /// decides the height.
        public var outputSize: Int = 1024
        public var shape: ExportShape = .square
        public var codec: AVVideoCodecType = .h264
        /// Canonical-lock pose normalization for morph fades (matches the
        /// player's `TimelapseRenderer.canonicalLock` and the `canonical`
        /// parameter of `FaceMorphRender.render`): each pass warps toward
        /// the pair mesh's reference layout and both faces meet at the
        /// canonical pose mid-fade. Default false = the original linear
        /// morph.
        public var canonical: Bool = false
        /// Camera drift: slow zoom (~1.08×, breathing ±0.02) + pan
        /// (≤ ±0.018 normalized), sampled strictly inside the crop margins
        /// (no seams). Same constants as the player's `TimelapseRenderer`
        /// drift, so exports match playback. Deterministic per display
        /// frame — no Date, no randomness.
        public var drift: Bool = false
        /// Burn "March 1987 · Age 4" bottom-left. `birthUNIX` enables the age.
        public var showDateLabel: Bool = false
        public var birthUNIX: Double? = nil

        public init(contentFPS: Double = Pacing().photosPerSecond,
                    fadeFrames: Double = Pacing().fadeFrames,
                    displayFPS: Int = 60, outputSize: Int = 1024,
                    shape: ExportShape = .square,
                    codec: AVVideoCodecType = .h264,
                    canonical: Bool = false,
                    drift: Bool = false,
                    showDateLabel: Bool = false,
                    birthUNIX: Double? = nil) {
            self.contentFPS = contentFPS
            self.fadeFrames = fadeFrames
            self.displayFPS = displayFPS
            self.outputSize = outputSize
            self.shape = shape
            self.codec = codec
            self.canonical = canonical
            self.drift = drift
            self.showDateLabel = showDateLabel
            self.birthUNIX = birthUNIX
        }
    }

    /// Source-image pixel rect visible through the camera-drift window at
    /// `phase` — the exporter-side twin of the player's shader sampling
    /// `uv' = (uv - 0.5) / zoom + pan + 0.5` (crossfade shader in
    /// `MetalTimelapseRenderer`, same transform in `MeshWarpGeometry`).
    /// The visible window is centered at `(0.5 + panX, 0.5 + panY)` in the
    /// player's top-left-origin UV space with size `1/zoom`; the returned
    /// rect is expressed in the y-up image space `CGContext.draw` uses
    /// (image top row at `size.height`), so the vertical pan is flipped.
    /// Zoom ≥ 1.06 and pan ≤ 0.018/0.012 keep the window strictly inside
    /// the image (min in-bounds margin ≈ 0.017 normalized at zoomBase 1.08).
    ///
    /// - Parameters:
    ///   - phase: drift phase in radians.
    ///   - zoomBase: base zoom; live zoom is `zoomBase + 0.02·sin(phase·1.31 + 1)`.
    ///   - size: source image size in pixels.
    static func cameraRect(
        phase: Double, zoomBase: Double = 1.08, size: CGSize
    ) -> CGRect {
        let zoom = zoomBase + 0.02 * sin(phase * 1.31 + 1.0)
        let panX = 0.018 * sin(phase)
        let panY = 0.012 * cos(phase * 0.83)
        let w = size.width / zoom
        let h = size.height / zoom
        let cx = (0.5 + panX) * size.width
        // y-up image space: negate the player's y-down pan component.
        let cy = (0.5 - panY) * size.height
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Position (playlist-frames, fractional) for a display frame.
    /// Temporal weighted mix for a display frame — the shared kernel with
    /// the player (TemporalBlend.halfWidth mapping), replacing the old
    /// hold+tail-fade positionModel. `index` is the DOMINANT frame, `blend`
    /// the dominant-pair progress (morph t), `third` the optional third
    /// frame with its weight (ascending draw order matters: draw `third`,
    /// then `second`, then dominant last).
    static func temporalMix(
        _ displayFrame: Int, frames count: Int, options: Options
    ) -> (index: Int, blend: Double, second: Int,
          third: (index: Int, weight: Double)?) {
        let L = TemporalBlend.halfWidth(
            fadeFrames: options.fadeFrames, contentFPS: options.contentFPS)
        let p = Double(displayFrame) * options.contentFPS / Double(options.displayFPS)
        var ws = TemporalBlend.weights(position: p, count: count, halfWidth: L)
        if p >= Double(count - 1) { ws = [(count - 1, 1.0)] }
        let index = ws.first?.index ?? 0
        let second = ws.count > 1 ? ws[1].index : index
        let blend = TemporalBlend.pairProgress(ws)
        let third = ws.count > 2 ? (index: ws[2].index, weight: ws[2].weight) : nil
        return (index, blend, second, third)
    }

    static func positionModel(
        _ displayFrame: Int, frames count: Int, options: Options
    ) -> (index: Int, blend: Double) {
        // Player parity: the player renders at 60 Hz and computes its fade
        // as `fadeFrames / (60 / contentFPS)` playlist-frame units, clamped
        // to 0.9 (TimelapseRenderer.refreshFadeLength). Same formula here —
        // NOT scaled by displayFPS, or the fade length doubles relative to
        // playback and (at defaults) covers the whole slot.
        let fadeLenUnits = min(
            0.9, options.fadeFrames * options.contentFPS / 60.0)
        let p = Double(displayFrame) * options.contentFPS / Double(options.displayFPS)
        let idx = min(count - 1, Int(p.rounded(.down)))
        let frac = p - Double(idx)
        let blend = p >= Double(count - 1) ? 0 :
            (frac > 1.0 - fadeLenUnits
                ? (frac - (1.0 - fadeLenUnits)) / fadeLenUnits
                : 0.0)
        return (idx, blend)
    }

    /// Like the player: the date (and age) of the photo that dominates the mix.
    static func dateLabel(
        _ displayFrame: Int, frames: [Frame], options: Options
    ) -> String {
        let index = temporalMix(
            displayFrame, frames: frames.count, options: options).index
        let date = frames[index].dateUNIX
        let month = labelFormatter.string(from: Date(timeIntervalSince1970: date))
        guard let birth = options.birthUNIX,
              let age = PersonAge.label(birthday: birth, date: date)
        else { return month }
        return "\(month) · Age \(age)"
    }

    private static let labelFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMMM yyyy"
        return formatter
    }()

    static func decodedImage(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Bits a second. Left to itself the encoder used about 9 million at
    /// 1080 square; this is about 17, which on real timelines (2026-12-24)
    /// takes away close to half of what compression loses. Its quality
    /// setting is no use: at 0.85 a 2-second clip took minutes.
    static func bitRate(width: Int, height: Int, options: Options) -> Int {
        let perPixel = options.codec == .hevc ? 0.15 : 0.25
        // Half the pictures differ more from each other, so not half the bits.
        let pictures = 60 * (Double(options.displayFPS) / 60).squareRoot()
        return Int(Double(width * height) * pictures * perPixel)
    }

    /// Write the .mov. Synchronous; progress = completed display frames.
    public static func export(
        frames: [Frame],
        cache: CropCache,
        options: Options = Options(),
        to url: URL,
        onProgress: @escaping (Int, Int) -> Void = { _, _ in }
    ) throws {
        guard frames.count > 1 else {
            throw AssetLoadError.failed("need at least 2 frames to export")
        }
        let (width, height) = options.shape.size(width: options.outputSize)

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: options.codec.rawValue,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // Say which colours these are, or every app guesses for itself.
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        if options.codec == .h264 || options.codec == .hevc {   // ProRes has no such setting
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: bitRate(width: width, height: height, options: options),
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attrs)

        guard writer.startWriting() else {
            throw AssetLoadError.failed(writer.error?.localizedDescription ?? "writer start failed")
        }
        writer.startSession(atSourceTime: .zero)

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let room = frames.allSatisfy({ frame in
            CropCache.room.map { cache.hasRoom(frame, room: $0) } ?? false
        }) ? CropCache.room : nil
        let photoRect = options.shape.photoRect(in: fullRect, room: room != nil)
        // The photos at the size they are drawn (drift zooms in by up to a
        // tenth). A mix uses up to three neighbours; the rest are let go.
        let photoWidth = Int((photoRect.width * (options.drift ? 1.1 : 1)).rounded(.up))
        var imageCache: [Int: CGImage] = [:]
        func image(for index: Int) -> CGImage? {
            if let hit = imageCache[index] { return hit }
            guard let made = cache.exportImage(for: frames[index], width: photoWidth)
            else { return nil }
            imageCache = imageCache.filter { abs($0.key - index) <= 2 }
            imageCache[index] = made
            return made
        }
        // Morph geometry per playlist pair, or nil where the pair dissolves.
        // The player's rules: points for both photos and a modest head turn.
        struct MorphPair { let before, after: [CGPoint]; let mesh: CanonicalFaceMesh }
        var pairCache: [Int: MorphPair?] = [:]
        func shownURL(_ frame: Frame) -> URL {
            cache.playbackURL(for: frame, preferRaw: CropCache.preferRawTier)
        }
        func morphPair(_ index: Int) -> MorphPair? {
            if let known = pairCache[index] { return known }
            let a = frames[index], b = frames[index + 1]
            var pair: MorphPair?
            if abs(a.yaw - b.yaw) <= MorphMeshData.maxYawGap,
               let ptsA = cache.facePoints(of: shownURL(a)),
               let ptsB = cache.facePoints(of: shownURL(b)) {
                pair = MorphPair(before: ptsA, after: ptsB, mesh: .build(reference: ptsA))
            }
            pairCache[index] = .some(pair)
            return pair
        }

        let displayCount = Int((Double(frames.count - 1)
            * Double(options.displayFPS) / options.contentFPS).rounded(.down))
        let colorspace = CGColorSpace(name: CGColorSpace.sRGB)!
        let backdrop = room == nil ? ExportBackdrop(canvas: fullRect, photo: photoRect) : nil
        let wall = photoRect.maxY < fullRect.maxY ? room?.picture(width: Int(photoRect.width)) : nil

        for displayFrame in 0...displayCount {
            while !input.isReadyForMoreMediaData { usleep(5_000) }

            // Pool buffer per frame.
            var pixelBufferOut: CVPixelBuffer?
            let pool = adaptor.pixelBufferPool
            guard let pool,
                  CVPixelBufferPoolCreatePixelBuffer(
                      kCFAllocatorDefault, pool, &pixelBufferOut) == kCVReturnSuccess,
                  let pixelBuffer = pixelBufferOut
            else { throw AssetLoadError.failed("pixel buffer unavailable") }

            // The photos are drawn in sRGB. Unless told, the encoder takes
            // them for video tones and the movie plays paler than the photos.
            CVBufferSetAttachment(
                pixelBuffer, kCVImageBufferCGColorSpaceKey, colorspace, .shouldPropagate)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                throw AssetLoadError.failed("pixel buffer base unavailable")
            }
            guard let context = CGContext(
                data: base,
                width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorspace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
            else { throw AssetLoadError.failed("buffer context failed") }

            let (index, blend, second, third) = temporalMix(
                displayFrame, frames: frames.count, options: options)
            context.interpolationQuality = .high
            context.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1))
            context.fill(fullRect)
            if let wall {
                context.draw(wall, in: CGRect(
                    x: photoRect.minX, y: photoRect.minY,
                    width: photoRect.width, height: photoRect.width * Room.aspect))
            }
            // The photos are added up from nothing: a grey base would lighten them.
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(photoRect)
            guard let current = image(for: index) else {
                throw AssetLoadError.failed("crop decode failed at frame \(index)")
            }
            // Camera drift: draw a zoomed+panned sub-rect of each source
            // image into the photo's square. The window is sampled strictly
            // inside the crop margin (like the player's shader), so no
            // background fill is needed. The morph overlay image is a full
            // aligned crop too, so the same window applies to it (matching
            // the player's MeshWarpOverlay cameraZoom/cameraPan). Without
            // drift, draw the whole photo.
            func drawCamera(_ img: CGImage) {
                guard options.drift else {
                    context.draw(img, in: photoRect)
                    return
                }
                let phase = Double(displayFrame)
                    / Double(max(1, displayCount)) * 2 * Double.pi
                let src = Self.cameraRect(
                    phase: phase, size: CGSize(width: img.width, height: img.height))
                // Map the source sub-rect onto photoRect via the CTM:
                // image pixel p lands at photoRect.min + (p - src.min)·scale.
                let sx = photoRect.width / src.width
                let sy = photoRect.height / src.height
                context.saveGState()
                context.clip(to: photoRect)
                context.translateBy(
                    x: photoRect.minX - src.minX * sx,
                    y: photoRect.minY - src.minY * sy)
                context.scaleBy(x: sx, y: sy)
                context.draw(img, in: CGRect(
                    x: 0, y: 0,
                    width: CGFloat(img.width), height: CGFloat(img.height)))
                context.restoreGState()
            }
            // Temporal mix: EXACT weighted sum via .plusLighter over the
            // black base — additive blending of each frame at its normalized
            // weight equals the player's tri-blend shader linear sum
            // (Σw = 1, sources opaque ⇒ no clamping). The morph interior
            // (faded out towards its rim) goes on top with normal blending.
            let L = TemporalBlend.halfWidth(
                fadeFrames: options.fadeFrames, contentFPS: options.contentFPS)
            let ws = TemporalBlend.weights(
                position: Double(displayFrame) * options.contentFPS
                    / Double(options.displayFPS),
                count: frames.count, halfWidth: L)
            let w1 = ws.first?.weight ?? 1
            let w2 = ws.count > 1 ? ws[1].weight : 0
            // Dominant-pair morph under the temporal mix. The pair runs in
            // BOTH orders depending on which side of the slot center the
            // position sits (the dominant frame flips at the boundary) —
            // the 2026-10-11 bug gated the morph to forward pairs only, so
            // the second half of every slot exported without the mesh
            // morph the player shows.
            var morphImage: CGImage?
            if blend > 0.003, blend < 0.997, abs(second - index) == 1,
               let other = image(for: second) {
                let first = min(index, second), forward = second > index
                if let pair = morphPair(first) {
                    morphImage = FaceMorphRender.render(
                        before: forward ? current : other,
                        after: forward ? other : current,
                        beforePoints: pair.before, afterPoints: pair.after,
                        mesh: pair.mesh, t: forward ? blend : 1 - blend,
                        pointSpace: FacePoints.space, feathered: true,
                        canonical: options.canonical,
                        // Each side straightened by its own yaw.
                        canonicalAPoints: options.canonical ? FaceLandmarks.poseFrontalized(
                            pair.before, yaw: frames[first].yaw) : nil,
                        canonicalBPoints: options.canonical ? FaceLandmarks.poseFrontalized(
                            pair.after, yaw: frames[first + 1].yaw) : nil)
                }
            }
            context.setBlendMode(.plusLighter)
            if let third, third.weight > 0.003,
               let img3 = image(for: third.index) {
                context.setAlpha(CGFloat(third.weight))
                drawCamera(img3)
                context.setAlpha(1.0)
            }
            if w2 > 0.003, let secondImg = image(for: second) {
                context.setAlpha(CGFloat(w2))
                drawCamera(secondImg)
                context.setAlpha(1.0)
            }
            context.setAlpha(CGFloat(w1))
            drawCamera(current)
            context.setAlpha(1.0)
            context.setBlendMode(.normal)
            if let morphImage {
                // The player's overlay opacity: in over the start of the
                // fade, out over its end.
                context.setAlpha(CGFloat(MorphMeshData.compositeAlpha(t: blend)))
                drawCamera(morphImage)
                context.setAlpha(1.0)
            }

            backdrop?.draw(in: context)

            if options.showDateLabel {
                drawLabel(dateLabel(displayFrame, frames: frames, options: options),
                          in: context,
                          canvas: fullRect.insetBy(
                            dx: 0, dy: options.shape.labelInset(canvas: fullRect)),
                          size: CGFloat(width) * 0.035)
            }

            let time = CMTime(value: CMTimeValue(displayFrame),
                              timescale: CMTimeScale(options.displayFPS))
            if !adaptor.append(pixelBuffer, withPresentationTime: time) {
                throw AssetLoadError.failed(writer.error?.localizedDescription ?? "append failed")
            }
            onProgress(displayFrame + 1, displayCount + 1)
        }

        input.markAsFinished()
        let sema = DispatchSemaphore(value: 0)
        writer.finishWriting { sema.signal() }
        sema.wait()
        if let error = writer.error {
            throw AssetLoadError.failed("finishWriting: \(error.localizedDescription)")
        }
    }

    /// Draw a soft-shadowed label at the bottom-left of the canvas.
    private static func drawLabel(
        _ text: String, in ctx: CGContext, canvas: CGRect, size: CGFloat
    ) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85)
        func draw(_ color: CGColor, dx: CGFloat, dy: CGFloat) {
            let attrs = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: color,
            ] as CFDictionary
            guard let attr = CFAttributedStringCreate(nil, text as CFString, attrs),
                  let line = CTLineCreateWithAttributedString(attr) as CTLine?
            else { return }
            ctx.saveGState()
            ctx.textPosition = CGPoint(
                x: canvas.minX + size * 0.5 + dx,
                y: canvas.minY + size * 0.5 + dy)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
        draw(black, dx: size * 0.008, dy: -size * 0.008)
        draw(white, dx: 0, dy: 0)
    }
}


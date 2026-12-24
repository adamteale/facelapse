import AVFoundation
import FacelapseTestSupport
import XCTest
@testable import FacelapseCore

/// Writes real movies from synthetic crops and reads them back.
final class ExportedMovieTests: XCTestCase {
    private typealias RGB = (r: Double, g: Double, b: Double)
    private let red: RGB = (1, 0, 0), green: RGB = (0, 1, 0), blue: RGB = (0, 0, 1)
    private let white: RGB = (1, 1, 1), black: RGB = (0, 0, 0), grey: RGB = (0.5, 0.5, 0.5)

    private var sandbox: SandboxCache!
    private var switches: ServingSwitches!

    override func setUp() {
        sandbox = SandboxCache("export")
        switches = ServingSwitches()
    }

    override func tearDown() {
        switches.restore()
        sandbox.remove()
    }

    // MARK: - Helpers

    private struct Movie {
        var size = CGSize.zero
        var times: [CMTime] = []
        /// Tightly packed BGRA per frame.
        var pixels: [[UInt8]] = []

        /// Mean colour (0–1) of a small patch; (0, 0) is the top-left corner.
        func colour(_ frame: Int, x: Double = 0.5, y: Double = 0.5) -> RGB {
            let w = Int(size.width), h = Int(size.height), reach = 3
            let cx = min(max(Int(x * Double(w)), reach), w - 1 - reach)
            let cy = min(max(Int(y * Double(h)), reach), h - 1 - reach)
            var sum = (0.0, 0.0, 0.0)
            for py in (cy - reach)...(cy + reach) {
                for px in (cx - reach)...(cx + reach) {
                    let i = (py * w + px) * 4
                    sum.0 += Double(pixels[frame][i + 2])
                    sum.1 += Double(pixels[frame][i + 1])
                    sum.2 += Double(pixels[frame][i])
                }
            }
            let n = Double((2 * reach + 1) * (2 * reach + 1)) * 255
            return (sum.0 / n, sum.1 / n, sum.2 / n)
        }
    }

    private func addFrame(_ uuid: String, _ jpeg: Data, tier: String = "raw") throws -> Frame {
        try sandbox.write(jpeg, faceUUID: uuid, tier: tier)
        return .stub(faceUUID: uuid)
    }

    private func export(
        _ frames: [Frame], _ options: TimelapseExporter.Options,
        onProgress: @escaping (Int, Int) -> Void = { _, _ in }
    ) async throws -> Movie {
        let url = sandbox.root.appendingPathComponent("out/\(UUID().uuidString).mov")
        try TimelapseExporter.export(
            frames: frames, cache: sandbox.cache, options: options, to: url,
            onProgress: onProgress)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        var movie = Movie()
        movie.size = try await track.load(.naturalSize)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            movie.times.append(CMSampleBufferGetPresentationTimeStamp(sample))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
                .assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let width = CVPixelBufferGetWidth(buffer)
            var packed: [UInt8] = []
            for row in 0..<CVPixelBufferGetHeight(buffer) {
                packed += UnsafeBufferPointer(start: base + row * stride, count: width * 4)
            }
            movie.pixels.append(packed)
        }
        XCTAssertEqual(reader.status, .completed)
        return movie
    }

    private func assertColour(
        _ actual: RGB, _ expected: RGB, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        // Wide enough for JPEG + H.264, far from any other colour in use.
        let off = max(abs(actual.r - expected.r), abs(actual.g - expected.g),
                      abs(actual.b - expected.b))
        XCTAssertLessThan(
            off, 0.15, "\(message): got \(actual), expected \(expected)", file: file, line: line)
    }

    // MARK: - Tests

    func testLengthSizeAndOrder() async throws {
        let colours = [red, green, blue, white]
        let frames = try colours.enumerated().map {
            try addFrame("F\($0.offset)", TestCrops.jpeg($0.element))
        }
        var progress: [Int] = []
        let movie = try await export(
            frames, .init(contentFPS: 10, fadeFrames: 3, displayFPS: 60, outputSize: 257)
        ) { done, total in
            progress.append(done)
            XCTAssertEqual(total, 19)
        }
        XCTAssertEqual(movie.size, CGSize(width: 256, height: 256), "odd sizes round down")
        // Three 0.1 s transitions at 60 fps, plus the closing frame.
        XCTAssertEqual(movie.times.count, 19)
        for (i, time) in movie.times.enumerated() {
            XCTAssertEqual(time.seconds, Double(i) / 60, accuracy: 0.001)
        }
        XCTAssertEqual(progress, Array(1...19))
        for (i, colour) in colours.enumerated() {
            assertColour(movie.colour(i * 6), colour, "face \(i)")
        }
        assertColour(movie.colour(3), (0.5, 0.5, 0), "halfway through the first fade")
    }

    /// In-between tones, as a video player shows them: pure colours come out
    /// right even when the movie is saved too pale.
    func testMoviesPlayInThePhotosColours() async throws {
        let skin = (r: 0.85, g: 0.62, b: 0.50), shirt = (r: 0.22, g: 0.55, b: 0.40)
        let frames = try [skin, shirt].enumerated().map {
            try addFrame("T\($0.offset)", TestCrops.jpeg($0.element))
        }
        for codec in [AVVideoCodecType.h264, .hevc] {
            let url = sandbox.root.appendingPathComponent("tones-\(codec.rawValue).mov")
            try TimelapseExporter.export(
                frames: frames, cache: sandbox.cache,
                options: .init(contentFPS: 10, fadeFrames: 3, outputSize: 256, codec: codec), to: url)
            let player = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            player.requestedTimeToleranceBefore = .zero
            player.requestedTimeToleranceAfter = .zero
            for (i, expected) in [skin, shirt].enumerated() {
                let shown = try await player.image(at: CMTime(value: CMTimeValue(i), timescale: 10)).image
                var pixel = [UInt8](repeating: 0, count: 4)
                let context = try XCTUnwrap(CGContext(
                    data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.draw(shown, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                for (got, wanted) in zip(pixel, [expected.r, expected.g, expected.b]) {
                    XCTAssertEqual(Double(got) / 255, wanted, accuracy: 0.03, "\(codec.rawValue) photo \(i): \(pixel)")
                }
            }
        }
    }

    func testExportsWhatThePlayerShows() async throws {
        let frames = try (0..<2).map { i -> Frame in
            _ = try addFrame("F\(i)", TestCrops.jpeg(green), tier: "fixed")
            _ = try addFrame("F\(i)", TestCrops.jpeg(blue), tier: "relit-window")
            return try addFrame("F\(i)", TestCrops.jpeg(red))
        }
        let options = TimelapseExporter.Options(outputSize: 256)
        var movie = try await export(frames, options)
        assertColour(movie.colour(0), blue, "relit")
        CropCache.preferRelitTier = false
        movie = try await export(frames, options)
        assertColour(movie.colour(0), red, "color balance off")
        CropCache.preferRawTier = false
        movie = try await export(frames, options)
        assertColour(movie.colour(0), green, "color balance on")
    }

    /// The same face 80 px further right in the second photo: a black square
    /// plus the points around it.
    private func movingFace(
        tiers: [String] = ["raw", "raw"], yaws: [Double] = [0, 0], points: Bool = true
    ) throws -> [Frame] {
        try [216.0, 296.0].enumerated().map { i, x in
            let uuid = "F\(i)"
            _ = try addFrame(uuid, TestCrops.jpeg(
                white, square: black, squareX: x,
                pixels: tiers[i].hasPrefix("relit") ? 1024 : 512), tier: tiers[i])
            if points {
                try sandbox.writeFacePoints(
                    of: sandbox.cache.cropURL(faceUUID: uuid, tier: tiers[i]), centerX: x)
            }
            return Frame(
                facePK: 0, faceUUID: uuid, assetPK: 0, assetUUID: "",
                dateUNIX: Double(i), centerX: 0, centerY: 0, size: 0,
                roll: 0, yaw: yaws[i], quality: 0,
                glassesType: 0, eyesState: 0, gazeType: 0, smileType: 0,
                orientation: 1, pixelWidth: 0, pixelHeight: 0, gazeAngle: nil)
        }
    }

    /// Display frames 1 and 2 sit either side of the handover. The point
    /// between the two positions is black if the face moves there, white if
    /// the two pictures merely dissolve.
    private func assertBetweenPositions(
        _ frames: [Frame], _ expected: RGB, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let movie = try await export(
            frames, .init(contentFPS: 10, fadeFrames: 12, displayFPS: 30, outputSize: 256))
        for i in [1, 2] {
            assertColour(movie.colour(i), expected, "\(message), display frame \(i)",
                         file: file, line: line)
        }
    }

    /// The morph used to run only while the earlier face dominated, so the
    /// second half of every transition was a plain dissolve.
    func testFacesMorphOnBothSidesOfTheHandover() async throws {
        try await assertBetweenPositions(movingFace(), black, "raw")
    }

    /// Relit crops are 1024 px but landmarks stay in 512-pixel space: the
    /// mesh used to land on the top-left quarter and leave the face alone.
    func testRelitFacesMorph() async throws {
        try await assertBetweenPositions(
            movingFace(tiers: ["relit-window", "relit-window"]), black, "both relit")
    }

    /// A relit photo next to one without a relit file used to skip the morph.
    func testMixedSizesMorph() async throws {
        try await assertBetweenPositions(
            movingFace(tiers: ["relit-window", "raw"]), black, "relit then raw")
        sandbox.remove()
        try await assertBetweenPositions(
            movingFace(tiers: ["raw", "relit-window"]), black, "raw then relit")
    }

    /// Like the player: a big head turn dissolves instead of dragging
    /// features across the face.
    func testBigHeadTurnsDissolve() async throws {
        try await assertBetweenPositions(movingFace(yaws: [-0.25, 0.25]), white, "turned")
    }

    /// The points once kept beside the crops are turned half round: they are
    /// for judging gaze and must never drive a morph.
    func testOldLandmarksDissolve() async throws {
        let frames = try movingFace(points: false)
        for (frame, x) in zip(frames, [216.0, 296.0]) {
            let grid = (0..<36).map { p -> CGPoint in
                let column = Double(p % 6), row = Double(p / 6)
                let jitterX = Double(p * 37 % 7), jitterY = Double(p * 53 % 7)
                return CGPoint(x: x - 150 + column * 60 + jitterX,
                               y: 106 + row * 60 + jitterY)
            }
            sandbox.cache.storeLandmarks(faceUUID: frame.faceUUID, points: grid)
        }
        try await assertBetweenPositions(frames, white, "sparse")
    }

    func testDriftNeverUncoversTheBackground() async throws {
        let frames = try (0..<4).map { try addFrame("F\($0)", TestCrops.jpeg(white)) }
        let movie = try await export(frames, .init(outputSize: 256, drift: true))
        for i in movie.pixels.indices {
            for (x, y) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1)] {
                assertColour(movie.colour(i, x: x, y: y), white, "frame \(i)")
            }
        }
    }

    // MARK: - Shapes

    /// Left alone, the encoder spends half as much; ProRes takes no bitrate.
    func testMoviesAreTaggedAndEveryCodecWorks() async throws {
        let frames = [try addFrame("A", TestCrops.jpeg(red)), try addFrame("B", TestCrops.jpeg(blue))]
        for codec in [AVVideoCodecType.h264, .hevc, .proRes4444] {
            let options = TimelapseExporter.Options(
                contentFPS: 10, displayFPS: 30, outputSize: 256, codec: codec)
            let url = sandbox.root.appendingPathComponent("tag-\(codec.rawValue).mov")
            try TimelapseExporter.export(
                frames: frames, cache: sandbox.cache, options: options, to: url)
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let format = try await XCTUnwrap(tracks.first).load(.formatDescriptions)[0]
            let matrix = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
            XCTAssertEqual(matrix as? String, AVVideoYCbCrMatrix_ITU_R_709_2, codec.rawValue)
        }
    }

    func testShapesHaveTheSizesAppsExpect() {
        for (shape, width, height) in [
            (ExportShape.square, 1080, 1080), (.portrait, 1080, 1350), (.story, 1080, 1920),
        ] {
            let size = shape.size(width: 1080)
            XCTAssertEqual([size.width, size.height], [width, height], "\(shape)")
        }
        for shape in ExportShape.allCases {
            for width in [1, 255, 721, 1024] {
                let size = shape.size(width: width)
                XCTAssertEqual([size.width % 2, size.height % 2], [0, 0], "\(shape) \(width)")
            }
        }
    }

    /// Tall videos show the face larger, not stretched, and cover the frame.
    func testTallShapesKeepTheFaceInProportion() async throws {
        let frames = try (0..<2).map {
            try addFrame("F\($0)", TestCrops.jpeg(red, square: blue, squareHalf: 64))
        }
        for shape in [ExportShape.portrait, .story] {
            for drift in [false, true] {
                let movie = try await export(
                    frames, .init(outputSize: 240, shape: shape, drift: drift))
                let (w, h) = (Double(movie.size.width), Double(movie.size.height))
                XCTAssertEqual(h / w, shape == .story ? 16.0 / 9 : 1.25, accuracy: 0.01)
                let row = (0..<Int(w)).filter { movie.colour(0, x: (Double($0) + 0.5) / w).b > 0.5 }
                let column = (0..<Int(h)).filter { movie.colour(0, y: (Double($0) + 0.5) / h).b > 0.5 }
                XCTAssertEqual(row.count, column.count, accuracy: 3, "\(shape) drift \(drift)")
                // A quarter of a photo that is 1.25 widths across.
                if !drift { XCTAssertEqual(Double(row.count), w * 1.25 / 4, accuracy: 4) }
                for i in movie.pixels.indices {
                    for (x, y) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1), (0.5, 0.02), (0.5, 0.98)] {
                        assertColour(movie.colour(i, x: x, y: y), red, "\(shape) frame \(i)")
                    }
                }
            }
        }
    }

    /// A story's space above and below continues the photo's edge; it must
    /// not repeat the face.
    func testStoryDoesNotMirrorTheFace() async throws {
        // Blue from a quarter of the way down to a quarter from the bottom.
        let frames = try (0..<2).map {
            try addFrame("F\($0)", TestCrops.jpeg(red, square: blue, squareHalf: 200))
        }
        let movie = try await export(frames, .init(outputSize: 240, shape: .story))
        for y in stride(from: 0.02, through: 0.12, by: 0.02) {
            assertColour(movie.colour(0, y: y), red, "above, at \(y)")
            assertColour(movie.colour(0, y: 1 - y), red, "below, at \(1 - y)")
        }
    }

    func testStoryLabelClearsTheAppsButtons() async throws {
        let frames = try (0..<2).map { try addFrame("F\($0)", TestCrops.jpeg(grey)) }
        let plain = try await export(frames, .init(outputSize: 240, shape: .story))
        let labelled = try await export(
            frames, .init(outputSize: 240, shape: .story, showDateLabel: true))
        let (w, h) = (Int(plain.size.width), Int(plain.size.height))
        let rows = (0..<h).filter { row in
            (0..<w).contains { column in
                let i = (row * w + column) * 4
                return abs(Int(plain.pixels[0][i]) - Int(labelled.pixels[0][i])) > 60
            }
        }
        XCTAssertFalse(rows.isEmpty, "no label")
        XCTAssertTrue(rows.allSatisfy { $0 > h * 3 / 4 && $0 < h * 83 / 100 }, "\(rows)")
    }

    func testDateLabelIsDrawnInItsCorner() async throws {
        let frames = try (0..<2).map { try addFrame("F\($0)", TestCrops.jpeg(grey)) }
        let plain = try await export(frames, .init(outputSize: 256))
        let labelled = try await export(frames, .init(outputSize: 256, showDateLabel: true))
        func changedRows(_ columns: Range<Int>) -> [Int] {
            (0..<256).filter { row in
                columns.contains { column in
                    let i = (row * 256 + column) * 4
                    return abs(Int(plain.pixels[0][i]) - Int(labelled.pixels[0][i])) > 60
                }
            }
        }
        let rows = changedRows(0..<128)
        XCTAssertFalse(rows.isEmpty, "no label")
        XCTAssertTrue(rows.allSatisfy { $0 > 235 }, "label outside the bottom edge: \(rows)")
        XCTAssertEqual(changedRows(128..<256), [])
    }

    func testImpossibleExportsThrow() throws {
        let url = sandbox.root.appendingPathComponent("out.mov")
        let one = try addFrame("F0", TestCrops.jpeg(red))
        XCTAssertThrowsError(try TimelapseExporter.export(
            frames: [one], cache: sandbox.cache, to: url))
        XCTAssertThrowsError(try TimelapseExporter.export(
            frames: [one, .stub(faceUUID: "MISSING")], cache: sandbox.cache,
            options: .init(outputSize: 256), to: url))
    }
}

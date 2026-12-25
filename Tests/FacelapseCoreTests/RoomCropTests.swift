import AVFoundation
import FacelapseTestSupport
import XCTest
@testable import FacelapseCore

/// Everyone in the same room: cut out, lit alike, or left out.
final class RoomCropTests: XCTestCase {
    private var sandbox: SandboxCache!
    private var switches: ServingSwitches!
    private let size = 480

    override func setUp() {
        sandbox = SandboxCache("room")
        switches = ServingSwitches()
    }

    override func tearDown() {
        switches.restore()
        sandbox.remove()
    }

    // MARK: - Helpers

    private struct Colour {
        var r = 0.0, g = 0.0, b = 0.0
        func distance(_ o: Colour) -> Double { max(abs(r - o.r), abs(g - o.g), abs(b - o.b)) }
        var lightness: Double { (r + g + b) / 3 }
    }

    /// Mean colour (0–255) of a box, in fractions of the picture, y down.
    private func colour(_ image: CGImage, _ box: CGRect) throws -> Colour {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        try bytes.withUnsafeMutableBytes {
            let context = try XCTUnwrap(CGContext(
                data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var sum = Colour(), n = 0.0
        for y in Int(box.minY * Double(h))..<Int(box.maxY * Double(h)) {
            for x in Int(box.minX * Double(w))..<Int(box.maxX * Double(w)) {
                let i = (y * w + x) * 4
                sum.r += Double(bytes[i]); sum.g += Double(bytes[i + 1]); sum.b += Double(bytes[i + 2])
                n += 1
            }
        }
        return Colour(r: sum.r / n, g: sum.g / n, b: sum.b / n)
    }

    private func sitter(_ uuid: String, shift: Int = 0) -> Frame {
        let face = Sitter.face(shift: shift)
        return Frame(facePK: 1, faceUUID: uuid, assetPK: 1, assetUUID: uuid, dateUNIX: 1e9,
                     centerX: face.x, centerY: face.y, size: face.size, roll: 0, yaw: 0, quality: 0.9,
                     glassesType: 0, eyesState: 2, gazeType: 1, smileType: 0, orientation: 1,
                     pixelWidth: Sitter.width, pixelHeight: Sitter.height, gazeAngle: nil)
    }

    /// Puts prepared crops of `photos` in the cache, and them in the library.
    private func add(_ photos: [String: CGImage]) throws {
        sandbox.cache.imageLoader = { asset, _, _ in
            guard let photo = photos[asset] else { throw AssetLoadError.inCloud(asset) }
            return photo
        }
        for uuid in photos.keys { _ = try sandbox.cache.ensureCropped(for: sitter(uuid)) }
    }

    private func decoded(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    private let topRight = CGRect(x: 0.8, y: 0.05, width: 0.15, height: 0.15)
    private let cheek = CGRect(x: 0.44, y: 0.47, width: 0.05, height: 0.05)

    // MARK: - Whole photos

    func testEveryPhotoGetsTheSameRoomAndLight() throws {
        // The camera moves, and it gets darker and brighter.
        let photos = ["A1": try Sitter.photo(shift: 0, light: 0.5),
                      "B2": try Sitter.photo(shift: 25, light: 0.8),
                      "C3": try Sitter.photo(shift: 50, light: 1.1)]
        try add(photos)
        let frames = photos.keys.sorted().map { sitter($0) }
        let lock = NSLock()
        var progress: [Int] = []
        let result = sandbox.cache.makeRooms(
            personPK: 1, frames: frames, everyone: frames, room: .living, size: size, allowNetwork: false
        ) { done, total in
            XCTAssertEqual(total, 3)
            lock.withLock { progress.append(done) }
        }
        XCTAssertEqual(result.made, 3, "\(result)")
        XCTAssertEqual(progress.sorted(), [1, 2, 3])
        XCTAssertTrue(sandbox.cache.hasRoomLight(personPK: 1))

        CropCache.room = .living
        let room = Room.living.square(size: size)
        let before = try frames.map {
            try colour(XCTUnwrap(TimelapseExporter.decodedImage(sandbox.cache.rawURL(for: $0))),
                       CGRect(x: 0.4, y: 0.53, width: 0.08, height: 0.08)).lightness
        }
        XCTAssertGreaterThan(before[2] - before[0], 30, "the photos themselves differ")
        let shown = try frames.map { try XCTUnwrap(sandbox.cache.exportImage(for: $0, width: 480)) }
        for picture in shown {
            XCTAssertEqual(picture.width, size)
            for corner in [CGRect(x: 0.01, y: 0.05, width: 0.15, height: 0.2), topRight] {
                XCTAssertLessThan(try colour(picture, corner).distance(colour(room, corner)), 3)
            }
            XCTAssertGreaterThan(try colour(picture, cheek).distance(colour(room, cheek)), 20, "she's there")
            XCTAssertLessThan(try colour(picture, cheek).distance(colour(shown[1], cheek)), 12)
        }

        // Nothing left to do.
        XCTAssertEqual(sandbox.cache.makeRooms(
            personPK: 1, frames: frames, everyone: frames, room: .living, size: size, allowNetwork: false).made, 0)
    }

    func testPhotosThatCannotWorkAreRememberedAndMissingOnesAreNot() throws {
        // One is black and white, one shows nobody, one won't load.
        try add(["A1": try Sitter.photo()])
        try sandbox.write(TestCrops.jpeg((0.5, 0.5, 0.5)), faceUUID: "B2", tier: "raw")
        try sandbox.write(TestCrops.jpeg((0.6, 0.4, 0.3)), faceUUID: "C3", tier: "raw")
        let empty = try XCTUnwrap(decoded(TestCrops.jpeg((0.6, 0.4, 0.3), pixels: 900)))
        let loader = sandbox.cache.imageLoader
        sandbox.cache.imageLoader = { asset, size, network in
            asset == "C3" ? empty : try loader(asset, size, network)
        }
        try sandbox.write(Data(contentsOf: sandbox.cache.rawURL(for: sitter("A1"))), faceUUID: "D4", tier: "raw")
        let frames = ["A1", "B2", "C3", "D4"].map { sitter($0) }
        let result = sandbox.cache.makeRooms(
            personPK: 1, frames: frames, everyone: frames, room: .studio, size: size, allowNetwork: false)
        XCTAssertEqual(result.made, 1)
        XCTAssertEqual(result.missing, ["D4"])
        XCTAssertEqual(result.notes.problems, ["B2": "monochrome", "C3": "unclear"])
        XCTAssertEqual(sandbox.cache.roomNotes(personPK: 1), result.notes, "kept for next time")
        XCTAssertEqual(sandbox.cache.roomNotes(personPK: 2), CropCache.RoomNotes())
        XCTAssertTrue(sandbox.cache.hasRoom(frames[0], room: .studio))
        XCTAssertFalse(sandbox.cache.hasRoom(frames[0], room: .living), "one room at a time")
    }

    // MARK: - What can be used

    func testLightThatCannotBeFixedIsRefused() throws {
        func light(_ data: Data) throws -> RoomCrop.Problem? {
            switch RoomCrop.light(of: try XCTUnwrap(decoded(data))) {
            case .success: return nil
            case .failure(let problem): return problem
            }
        }
        XCTAssertNil(try light(TestCrops.jpeg((0.7, 0.5, 0.4))))
        XCTAssertEqual(try light(TestCrops.jpeg((0.5, 0.5, 0.5))), .monochrome)
        XCTAssertEqual(try light(TestCrops.jpeg((1, 0.8, 0.7))), .overexposed)
        // Half the face in the dark.
        XCTAssertEqual(try light(TestCrops.jpeg((0.07, 0.05, 0.04), square: (0.9, 0.7, 0.6),
                                                squareX: 0, squareHalf: 256)), .hardShadows)
    }

    /// Masks drawn by hand: her, everyone, and where the photo is.
    private func problem(
        others: CGRect? = nil, photo: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) -> RoomCrop.Problem? {
        let n = 360, framing = RoomCrop.Framing()
        var alpha = [Float](repeating: 0, count: n * n), all = alpha, covered = alpha
        for y in 0..<n {
            for x in 0..<n {
                let p = CGPoint(x: (Double(x) + 0.5) / Double(n), y: (Double(y) + 0.5) / Double(n))
                let head = hypot((p.x - 0.5) / 0.14, (p.y - 0.44) / 0.2) < 1
                let body = p.y > 0.6 && abs(p.x - 0.5) < 0.1 + (p.y - 0.6)
                let inPhoto = photo.contains(p), hers = (head || body) && inPhoto
                alpha[y * n + x] = hers ? 1 : 0
                all[y * n + x] = hers || (others?.contains(p) ?? false) ? 1 : 0
                covered[y * n + x] = inPhoto ? 1 : 0
            }
        }
        do {
            try RoomCrop.check(alpha, own: alpha, all: all, covered: covered, n: n, framing: framing)
            return nil
        } catch { return error as? RoomCrop.Problem }
    }

    func testPeopleWhoCannotBeCutOutWholeAreRefused() {
        XCTAssertNil(problem())
        XCTAssertNil(problem(others: CGRect(x: 0, y: 0, width: 0.2, height: 1)), "someone further off is fine")
        XCTAssertEqual(problem(others: CGRect(x: 0, y: 0, width: 0.5, height: 1)), .someoneInFront)
        XCTAssertNil(problem(photo: CGRect(x: 0, y: 0.1, width: 1, height: 0.9)), "the edge misses her")
        XCTAssertEqual(problem(photo: CGRect(x: 0.42, y: 0, width: 0.58, height: 1)), .cutOff)
        XCTAssertEqual(problem(photo: CGRect(x: 0, y: 0, width: 1, height: 0.8)), .cutOff)
    }

    func testPhotosWithoutRoomForShouldersAreNotLoaded() {
        func fits(_ x: Double, _ y: Double, size: Double = 0.2) -> Bool {
            RoomCrop.fits(Frame(
                facePK: 1, faceUUID: "A", assetPK: 1, assetUUID: "A", dateUNIX: 0, centerX: x, centerY: y,
                size: size, roll: 0, yaw: 0, quality: 1, glassesType: 0, eyesState: 0, gazeType: 0,
                smileType: 0, orientation: 1, pixelWidth: 4000, pixelHeight: 3000, gazeAngle: nil))
        }
        XCTAssertTrue(fits(0.5, 0.8))
        XCTAssertFalse(fits(0.5, 0.3), "at the bottom of the photo")
        XCTAssertFalse(fits(0.05, 0.8), "at its side")
        XCTAssertFalse(fits(0.5, 0.6, size: 0.6), "too close")
    }

    // MARK: - Showing it

    func testTheRoomWinsOnlyWhereItIsMade() throws {
        let frame = sitter("A1")
        for tier in ["raw", "frontal", "relit-window", "room-library"] {
            try sandbox.write(Data("x".utf8), faceUUID: "A1", tier: tier)
        }
        func served(_ pin: String? = nil) -> String {
            let url = sandbox.cache.playbackURL(for: frame, preferRaw: true, pinTier: pin)
            return url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        }
        XCTAssertEqual(served(), "relit-window")
        CropCache.room = .library
        XCTAssertEqual(served(), "room-library")
        XCTAssertEqual(served("raw"), "raw", "comparisons still see the photo")
        CropCache.room = .studio
        XCTAssertEqual(served(), "relit-window")
    }

    func testStoriesGoOnUpTheWall() throws {
        let room = Room.living, square = room.square(size: 400)
        let frames = try ["A1", "B2"].map { uuid -> Frame in
            try sandbox.write(ImageOutput.jpegData(from: square, quality: 0.95), faceUUID: uuid, tier: "room-living")
            return sitter(uuid)
        }
        CropCache.room = room
        let url = sandbox.root.appendingPathComponent("story.mov")
        try TimelapseExporter.export(
            frames: frames, cache: sandbox.cache,
            options: .init(contentFPS: 10, fadeFrames: 3, outputSize: 360, shape: .story, showDateLabel: false),
            to: url)
        let movie = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let shown = try movie.copyCGImage(at: .zero, actualTime: nil)
        XCTAssertEqual(shown.height, 640)
        // One uninterrupted room: the picture is 522 wide, at the bottom.
        let picture = room.picture(width: 522)
        for y in stride(from: 0.02, to: 0.95, by: 0.06) {
            for x in [0.1, 0.5, 0.85] {
                let box = CGRect(x: x, y: y, width: 0.04, height: 0.03)
                let there = CGRect(x: (x * 360 + 81) / 522, y: (y * 640 + 143) / 783,
                                   width: 0.04 * 360 / 522, height: 0.03 * 640 / 783)
                XCTAssertLessThan(try colour(shown, box).distance(colour(picture, there)), 8, "\(x), \(y)")
            }
        }
    }
}

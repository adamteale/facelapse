import FacelapseCore
import FacelapseTestSupport
import MetalKit
import XCTest
@testable import facelapse_player

/// Draws real frames with the player's renderer into an offscreen view.
final class RendererMorphTests: XCTestCase {
    private var sandbox: SandboxCache!
    private var switches: ServingSwitches!

    override func setUp() {
        sandbox = SandboxCache("renderer")
        switches = ServingSwitches()
    }

    override func tearDown() {
        switches.restore()
        sandbox.remove()
    }

    /// Red channel (0–255) at the point midway between the two positions of a
    /// black square on white, a third of the way from one photo to the next:
    /// dark if the face moves there, white if the pictures merely dissolve.
    private func brightnessBetweenPositions(tiers: [String]) throws -> UInt8 {
        try centreRed(position: 1.0 / 3.0, frames: [216.0, 296.0].enumerated().map { i, x in
            let uuid = "F\(i)-\(tiers.joined(separator: "-"))"
            let crop = try sandbox.write(
                TestCrops.jpeg((1, 1, 1), square: (0, 0, 0), squareX: x,
                               pixels: tiers[i].hasPrefix("relit") ? 1024 : 512),
                faceUUID: uuid, tier: tiers[i])
            try sandbox.writeFacePoints(of: crop, centerX: x)
            return .stub(faceUUID: uuid)
        }, waitForLoads: true)
    }

    /// Red channel in the middle of what the player draws at `position`.
    private func centreRed(position: Double, frames: [Frame], waitForLoads: Bool = false) throws -> UInt8 {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        let renderer = TimelapseRenderer(cache: sandbox.cache)
        renderer.suppressPlayingNotifications = true
        renderer.setPlaying(false)
        renderer.contentFPS = 10
        renderer.fadeFrames = 12
        renderer.setPlaylist(frames)   // loads both textures before returning
        renderer.scrub(to: position)

        let view = MTKView(
            frame: CGRect(x: 0, y: 0, width: 256, height: 256), device: renderer.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 256, height: 256)
        if waitForLoads {   // what the player does on screen: draw, load, draw
            for _ in 0..<20 {
                renderer.draw(in: view)
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }
        let target = try XCTUnwrap(view.currentDrawable).texture
        renderer.draw(in: view)

        // Same device, later queue: poll until the renderer's work landed.
        var pixel: [UInt8] = [0, 0, 0, 0]
        let deadline = Date().addingTimeInterval(3)
        repeat {
            usleep(20_000)
            target.getBytes(&pixel, bytesPerRow: 4,
                            from: MTLRegionMake2D(128, 128, 1, 1), mipmapLevel: 0)
        } while pixel[3] != 255 && Date() < deadline
        XCTAssertEqual(pixel[3], 255, "nothing was drawn")
        return pixel[2]
    }

    /// Jumping to a photo while paused shows that photo, not the last one
    /// that happened to be loaded.
    func testAPausedJumpLoadsThePhotoItLandsOn() throws {
        let frames = try (0..<12).map { i -> Frame in
            let v = i >= 7 ? 0.0 : 1.0   // dark from 7, as its neighbours blend in
            let uuid = "J\(i)"
            try sandbox.write(TestCrops.jpeg((v, v, v)), faceUUID: uuid, tier: "raw")
            return .stub(faceUUID: uuid)
        }
        XCTAssertLessThan(try centreRed(position: 9, frames: frames, waitForLoads: true), 10)
    }

    /// The player shows a photo's own colours, as exports do.
    func testColoursAreThePhotosOwn() throws {
        let frames = try ["G0", "G1"].map { uuid -> Frame in
            try sandbox.write(TestCrops.jpeg((0.5, 0.5, 0.5)), faceUUID: uuid, tier: "raw")
            return .stub(faceUUID: uuid)
        }
        XCTAssertEqual(Double(try centreRed(position: 0, frames: frames)), 128, accuracy: 3)
    }

    func testFacesMorphAtEverySize() throws {
        for tiers in [["raw", "raw"], ["relit-window", "relit-window"],
                      ["relit-window", "raw"], ["raw", "relit-window"]] {
            XCTAssertLessThan(try brightnessBetweenPositions(tiers: tiers), 40, "\(tiers)")
        }
    }
}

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
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no Metal device")
        let frames = try [216.0, 296.0].enumerated().map { i, x -> Frame in
            let uuid = "F\(i)-\(tiers.joined(separator: "-"))"
            try sandbox.write(
                TestCrops.jpeg((1, 1, 1), square: (0, 0, 0), squareX: x,
                               pixels: tiers[i].hasPrefix("relit") ? 1024 : 512),
                faceUUID: uuid, tier: tiers[i])
            try sandbox.writeDenseLandmarks(faceUUID: uuid, centerX: x)
            return .stub(faceUUID: uuid)
        }
        let renderer = TimelapseRenderer(cache: sandbox.cache)
        renderer.suppressPlayingNotifications = true
        renderer.setPlaying(false)
        renderer.contentFPS = 10
        renderer.fadeFrames = 12
        renderer.setPlaylist(frames)   // loads both textures before returning
        renderer.scrub(to: 1.0 / 3.0)

        let view = MTKView(
            frame: CGRect(x: 0, y: 0, width: 256, height: 256), device: renderer.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 256, height: 256)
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

    func testFacesMorphAtEverySize() throws {
        for tiers in [["raw", "raw"], ["relit-window", "relit-window"],
                      ["relit-window", "raw"], ["raw", "relit-window"]] {
            XCTAssertLessThan(try brightnessBetweenPositions(tiers: tiers), 40, "\(tiers)")
        }
    }
}

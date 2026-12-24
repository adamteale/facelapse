import FacelapseTestSupport
import XCTest
@testable import FacelapseCore

/// Which of a face's images the player and the exporter show.
final class PlaybackURLTests: XCTestCase {
    private let frame = Frame.stub(faceUUID: "A1")
    private var sandbox: SandboxCache!
    private var switches: ServingSwitches!

    override func setUp() {
        sandbox = SandboxCache("playback")
        switches = ServingSwitches()
    }

    override func tearDown() {
        switches.restore()
        sandbox.remove()
    }

    private func bake(_ tiers: String...) throws {
        for tier in tiers {
            try sandbox.write(Data("x".utf8), faceUUID: frame.faceUUID, tier: tier)
        }
    }

    /// The tier folder the frame is served from.
    private func served(preferRaw: Bool = false, pin: String? = nil) -> String {
        let url = sandbox.cache.playbackURL(for: frame, preferRaw: preferRaw, pinTier: pin)
        XCTAssertEqual(url.lastPathComponent, "A1.jpg")
        return url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    }

    func testFallsBackOneTierAtATime() throws {
        XCTAssertEqual(served(), "raw", "nothing baked: raw is the last resort")
        for tier in ["raw", "fixed", "frontal", "even", "relit-window"] {
            try bake(tier)
            XCTAssertEqual(served(), tier)
        }
    }

    func testEachSwitchRemovesOnlyItsOwnTier() throws {
        try bake("raw", "fixed", "frontal", "even", "relit-window")
        CropCache.preferRelitTier = false
        XCTAssertEqual(served(), "even")
        CropCache.preferEvenTier = false
        XCTAssertEqual(served(), "frontal")
        CropCache.preferRelitTier = true
        XCTAssertEqual(served(), "relit-window")
    }

    /// even and relit are made from frontal pixels, so they go with it.
    func testPoseNormalizeOffHidesEverythingMadeFromIt() throws {
        try bake("raw", "fixed", "frontal", "even", "relit-window")
        CropCache.preferFrontalTier = false
        XCTAssertEqual(served(), "fixed")
        XCTAssertEqual(served(preferRaw: true), "raw")
    }

    func testPreferRawOnlySkipsTheGradedTier() throws {
        try bake("raw", "fixed")
        XCTAssertEqual(served(preferRaw: true), "raw")
        try bake("frontal")
        XCTAssertEqual(served(preferRaw: true), "frontal")
    }

    /// The canonical toggle was once a silent no-op with pose-normalize off.
    func testCanonicalViewWorksWithPoseNormalizeOff() throws {
        try bake("raw", "fixed", "frontal", "canonical")
        XCTAssertEqual(served(), "frontal", "opt-in view")
        CropCache.preferCanonicalTier = true
        XCTAssertEqual(served(), "canonical")
        CropCache.preferFrontalTier = false
        XCTAssertEqual(served(), "canonical")
    }

    func testCanonicalViewFallsBackWhereItIsNotBaked() throws {
        try bake("raw", "frontal")
        CropCache.preferCanonicalTier = true
        XCTAssertEqual(served(), "frontal")
    }

    func testOnlyTheSelectedRecipeIsServed() throws {
        try bake("raw", "frontal", "relit-window", "relit-shade-512")
        CropCache.relitTarget = "shade"
        XCTAssertEqual(served(), "frontal", "neither another recipe nor the retired 512 rung")
        try bake("relit-shade")
        XCTAssertEqual(served(), "relit-shade")
    }

    func testStrangeRendersFallBackToThePhoto() throws {
        try bake("raw", "fixed", "frontal", "even", "relit-window")
        CropCache.strangenessThreshold = 2
        CropCache.strangenessScores = ["A1": 2.1]
        XCTAssertEqual(served(), "fixed")
        XCTAssertEqual(served(preferRaw: true), "raw")

        CropCache.strangenessScores = ["A1": 2]
        XCTAssertEqual(served(), "relit-window", "at the threshold is still fine")
        CropCache.strangenessScores = ["B2": 99]
        XCTAssertEqual(served(), "relit-window", "another face's score")

        CropCache.strangenessScores = ["A1": 2.1]
        CropCache.strangenessGateOn = false
        XCTAssertEqual(served(), "relit-window")
    }

    func testPinnedTierBeatsTheSwitches() throws {
        try bake("raw", "fixed", "frontal", "relit-window", "relit-shade")
        CropCache.preferFrontalTier = false
        for tier in ["raw", "fixed", "frontal", "relit-shade"] {
            XCTAssertEqual(served(pin: tier), tier)
        }
        XCTAssertEqual(served(pin: "even"), "fixed", "not baked: the normal choice")
    }

    func testPinnedTierStillRespectsTheStrangenessGate() throws {
        try bake("raw", "fixed", "frontal", "even", "relit-window")
        CropCache.strangenessThreshold = 2
        CropCache.strangenessScores = ["A1": 3]
        for tier in ["frontal", "even", "relit-window"] {
            XCTAssertEqual(served(pin: tier), "fixed")
        }
        XCTAssertEqual(served(pin: "raw"), "raw")
    }
}

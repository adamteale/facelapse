import Combine
import FacelapseTestSupport
import XCTest
@testable import FacelapseCore
@testable import facelapse_player

/// The app-layer state machine, on a sandbox cache. Relit launches are
/// recorded, never executed.
final class AppModelTests: XCTestCase {
    private var model: AppModel!
    private var launches: [String] = []
    private var helper: Process?

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-appmodel-\(UUID().uuidString)")
        model = AppModel(cache: CropCache(directory: dir))
        model.relightInstalled = true
        model.straightenInstalled = true
        model.launchRelitBake = { [unowned self] pk, target, wantedOnly in
            launches.append("\(pk) \(target)\(wantedOnly ? " wanted" : "")")
        }
    }

    override func tearDownWithError() throws {
        if let helper, helper.isRunning { kill(helper.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: model.cache.directory)
    }

    // MARK: - Helpers

    /// Frames that pass every curation filter, one per ~6 weeks.
    private func makeFrames(_ count: Int) -> [Frame] {
        (0..<count).map { i in
            Frame(facePK: Int64(i), faceUUID: "A\(i)", assetPK: 0, assetUUID: "",
                  dateUNIX: 1e9 + Double(i) * 4e6, centerX: 0.5, centerY: 0.5,
                  size: 0.3, roll: 0, yaw: 0, quality: 0.9, glassesType: 0,
                  eyesState: 2, gazeType: 1, smileType: 0, orientation: 1,
                  pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
        }
    }

    private func writeCrop(_ data: Data, _ faceUUID: String) throws {
        let url = model.cache.cropURL(faceUUID: faceUUID, tier: "raw")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// The poll acts on every 8th tick.
    private func poll() {
        for _ in 0..<8 { model.refreshRelitBakeProgress() }
    }

    private func writeState(
        pk: Int64, target: String, pid: Int32, wantedOnly: Bool = false
    ) throws {
        let dir = model.cache.directory.appendingPathComponent("relit-\(target)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
            {"pk": \(pk), "target": "\(target)", "total": 65, "done": 3,
             "recipe": "\(AppModel.currentRelitRecipe)", "running": true, "pid": \(pid), "wanted_only": \(wantedOnly)}
            """.utf8).write(to: dir.appendingPathComponent("bake-state-\(pk).json"))
    }

    /// A real process holding the real lock, through the tool's own module.
    private func startFakeBake() throws -> Int32 {
        let tools = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", """
            import sys, time
            sys.path.insert(0, sys.argv[1])
            sys.dont_write_bytecode = True
            import bake_state
            lock = bake_state.acquire_bake_lock(sys.argv[2])
            print("locked" if lock else "refused", flush=True)
            time.sleep(60)
            """, tools, model.cache.directory.path]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        helper = p
        let line = String(data: out.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        guard line.hasPrefix("locked") else { throw XCTSkip("python3 unavailable") }
        return p.processIdentifier
    }

    // MARK: - Eye stats

    func testEyeStatsPassTerminates() throws {
        let frames = makeFrames(3)
        // One crop Vision can't read; two frames with no crop at all.
        let crop = model.cache.rawURL(for: frames[0])
        try FileManager.default.createDirectory(
            at: crop.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a jpeg".utf8).write(to: crop)
        model.bindForTesting(personPK: 1, frames: frames)

        var refreshes = 0
        let watch = model.$playlist.dropFirst().sink { _ in refreshes += 1 }
        defer { watch.cancel() }
        model.refreshPlaylistFromCache()
        spin(1)
        // The call itself plus one when the eye pass finishes.
        XCTAssertLessThanOrEqual(refreshes, 2, "the eye pass keeps restarting itself")
    }

    // MARK: - Choosing a light

    /// Relit photos only play while faces are straightened: picking a light
    /// with that off used to change nothing.
    func testUsingALightMakesItPlay() throws {
        let switches = ServingSwitches()
        defer { switches.restore() }
        let frames = makeFrames(1)
        try writeCrop(Data(), frames[0].faceUUID)
        let relit = model.cache.relitURL(for: frames[0], target: "golden")
        try FileManager.default.createDirectory(
            at: relit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: relit)
        func plays() -> URL { model.cache.playbackURL(for: frames[0], preferRaw: CropCache.preferRawTier) }

        model.poseNormalizeOn = false
        model.relitOn = false
        XCTAssertNil(model.shownLight)
        model.useLight("golden")
        XCTAssertEqual(model.shownLight, "golden")
        XCTAssertEqual(plays(), relit)

        model.poseNormalizeOn = false
        XCTAssertNil(model.shownLight, "relighting is on but can't show")
        model.poseNormalizeOn = true
        model.useLight(nil)
        XCTAssertNil(model.shownLight)
        XCTAssertNotEqual(plays(), relit)
    }

    /// "None" has to be what the player would really show.
    func testLightsAreComparedWithWhatPlaysWithoutThem() throws {
        let switches = ServingSwitches()
        defer { switches.restore() }
        let frames = makeFrames(2)
        for tier in ["raw", "fixed", "relit-shade"] {
            for frame in frames where tier != "relit-shade" || frame.faceUUID == "A1" {
                let url = model.cache.cropURL(faceUUID: frame.faceUUID, tier: tier)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
        }
        let state = model.cache.directory.appendingPathComponent("relit-shade/bake-state-1.json")
        func writeRecipe(_ recipe: String) throws {
            try Data("""
                {"pk": 1, "target": "shade", "total": 2, "done": 1, "running": false,
                 "recipe": "\(recipe)", "recipe_since": 0, "pid": 1}
                """.utf8).write(to: state)
        }
        model.bindForTesting(personPK: 1, frames: frames)
        model.refreshPlaylistFromCache()
        model.useLight(nil)
        try writeRecipe("older")
        XCTAssertEqual(model.lightSamples().map(\.lights), [[], []], "made with an older recipe")
        try writeRecipe(AppModel.currentRelitRecipe)
        for balanced in [true, false] {
            model.colorBalanceOn = balanced
            let samples = model.lightSamples()
            XCTAssertEqual(samples.map(\.lights), [[], ["shade"]])
            for (sample, frame) in zip(samples, model.playlist) {
                XCTAssertEqual(
                    model.cache.cropURL(faceUUID: sample.uuid, tier: sample.plain),
                    model.cache.playbackURL(for: frame, preferRaw: CropCache.preferRawTier))
            }
        }
    }

    // MARK: - Relit bakes

    /// The eye pass can still change the picks, and bakes cover only those.
    func testBakesWaitForTheEyePass() throws {
        let frames = makeFrames(3)
        for frame in frames {
            try writeCrop(Data("not a jpeg".utf8), frame.faceUUID)
        }
        model.bindForTesting(personPK: 1, frames: frames)
        model.refreshPlaylistFromCache()
        model.refreshRelitBadges()
        model.pumpAutoChain()
        XCTAssertEqual(launches, [])
        spin(1)
        XCTAssertEqual(launches, ["1 shade"])
    }

    /// A bake covers the picks it starts with, and those aren't final until
    /// the person's photos are prepared.
    func testBakesWaitForThePhotosToBeReady() throws {
        let frames = makeFrames(3)
        for frame in frames {
            try writeCrop(Data("not a jpeg".utf8), frame.faceUUID)
        }
        let person = Person(id: 1, fullName: "P", displayName: "P", faceCount: 3,
                            keyFacePK: nil, keyFaceUUID: nil)
        model.bindForTesting(
            personPK: 1, frames: frames, job: BatchJob(kind: .materialize, person: person))
        model.refreshPlaylistFromCache()
        model.refreshRelitBadges()
        spin(1)   // past the eye pass, which holds bakes too
        model.pumpAutoChain()
        XCTAssertEqual(launches, [])

        model.bindForTesting(personPK: 1, frames: frames)
        model.refreshPlaylistFromCache()
        model.pumpAutoChain()
        XCTAssertEqual(launches, ["1 shade"])
    }

    /// The wait has to end by itself: preparing the photos starts the bake.
    func testPreparedPhotosStartTheBake() throws {
        let library = try FakePhotosLibrary(
            at: model.cache.directory.appendingPathComponent("Photos.sqlite"))
        defer { library.close() }
        try library.addPerson(1, name: "P")
        let crop = try TestCrops.jpeg((0.5, 0.4, 0.3), square: (0.9, 0.8, 0.7))
        for i in 0..<4 {
            let face = FakePhotosLibrary.Face(
                "F\(i)", person: 1, date: 1_400_000_000 + Double(i) * 4e6)
            try library.add(face)
            try writeCrop(crop, face.uuid)
        }
        model.batches.attach(database: try PhotoLibraryDB(copyAt: library.url))
        var readyAtLaunch: [Bool] = []
        model.launchRelitBake = { [unowned self] _, _, _ in
            readyAtLaunch.append(model.currentJob?.phase == .done)
        }
        let person = Person(id: 1, fullName: "P", displayName: "P", faceCount: 4,
                            keyFacePK: nil, keyFaceUUID: nil)
        let job = model.batches.ensureMaterializeJob(person: person)
        model.bindForTesting(personPK: 1, frames: [], job: job)
        let deadline = Date().addingTimeInterval(15)
        while readyAtLaunch.isEmpty, Date() < deadline { spin(0.05) }
        XCTAssertEqual(readyAtLaunch, [true], job.progressText)
    }

    func testKilledBakeDoesNotLookAlive() throws {
        let pid = try startFakeBake()
        try writeState(pk: 1, target: "window", pid: pid)
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        poll()
        XCTAssertEqual(model.relitBakeProgress?.pk, 1)
        XCTAssertEqual(model.relitBakeOwnerPrefix, "")

        kill(pid, SIGKILL)
        helper?.waitUntilExit()
        // The state file still says running: true.
        XCTAssertFalse(RelitBakeState.livePID(cache: model.cache.directory) != nil)
        poll()
        XCTAssertNil(model.relitBakeProgress)
        XCTAssertFalse(model.relitBakeInFlight)
    }

    func testAnotherPersonsBakeBlocksASecondOne() throws {
        let pid = try startFakeBake()
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        model.refreshRelitBadges()

        // Still loading its model: locked, but no state written yet.
        model.pumpAutoChain()
        model.startRelitBake(target: "window")
        XCTAssertEqual(launches, [])

        try writeState(pk: 2, target: "shade", pid: pid)
        poll()
        XCTAssertEqual(model.relitBakeProgress?.pk, 2)
        XCTAssertEqual(model.relitBakeOwnerPrefix, "pk 2 · ")
        model.pumpAutoChain()
        XCTAssertEqual(launches, [])

        // It ends: the open person's own sweep takes over.
        kill(pid, SIGKILL)
        helper?.waitUntilExit()
        poll()
        XCTAssertEqual(launches, ["1 shade"])
    }

    private func wantedFile() -> RelitBakeState.Wanted? {
        (try? Data(contentsOf: RelitBakeState.Wanted.url(in: model.cache.directory)))
            .flatMap { try? JSONDecoder().decode(RelitBakeState.Wanted.self, from: $0) }
    }

    /// Straightening and relighting are optional extras: without them
    /// nothing starts by itself or is offered.
    func testNothingIsRelitWithoutTheExtras() {
        model.relightInstalled = false
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        model.pumpAutoChain()
        model.wantRelit([.init(uuid: "A1", light: "golden")])
        XCTAssertEqual(launches, [])
        XCTAssertNil(wantedFile())
        XCTAssertFalse(model.canMakeLight)
    }

    /// Photos in the light chooser are relit on the spot, once.
    func testPhotosOnShowStartARunOfTheirOwn() {
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        let photos: [RelitBakeState.Wanted.Photo] = [
            .init(uuid: "A1", light: "golden"), .init(uuid: "A0", light: "window")]
        model.wantRelit(photos)
        XCTAssertEqual(launches, ["1 golden wanted"])
        XCTAssertEqual(wantedFile(), .init(pk: 1, photos: photos, stay: true))

        // It failed: the same photos don't start it over and over.
        model.relitBakeLaunching = false
        model.wantRelit(photos)
        XCTAssertEqual(launches.count, 1)
        model.wantRelit([.init(uuid: "A2", light: "golden")])
        XCTAssertEqual(launches.count, 2)

        model.stopWantingRelit()
        XCTAssertNil(wantedFile())
    }

    func testPhotosOnShowJumpTheQueueOfARunningBake() throws {
        let pid = try startFakeBake()
        try writeState(pk: 1, target: "shade", pid: pid)
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        poll()
        model.wantRelit([.init(uuid: "A1", light: "golden")])
        XCTAssertEqual(launches, [])
        XCTAssertEqual(wantedFile()?.photos.map(\.uuid), ["A1"])
        XCTAssertFalse(model.canMakeLight, "a whole light is being made")
    }

    /// "Make" while only the photos on show are being made: those stop, the
    /// whole light follows, and nothing else is started in between.
    func testMakingALightTakesOverFromThePhotosOnShow() throws {
        let pid = try startFakeBake()
        try writeState(pk: 1, target: "golden", pid: pid, wantedOnly: true)
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        poll()
        model.wantRelit([.init(uuid: "A1", light: "golden"), .init(uuid: "A1", light: "window")])
        XCTAssertTrue(model.canMakeLight)
        model.makeLight("golden")
        XCTAssertEqual(wantedFile(), .init(
            pk: 1, photos: [.init(uuid: "A1", light: "golden")], stay: false))
        XCTAssertEqual(launches, [])

        kill(pid, SIGKILL)
        helper?.waitUntilExit()
        poll()
        XCTAssertEqual(launches, ["1 golden"])
    }

    /// A few photos relit for the chooser don't count as the timeline's bake.
    func testPhotosOnShowDoNotReplaceTheTimelinesBake() throws {
        let pid = try startFakeBake()
        try writeState(pk: 1, target: "shade", pid: pid, wantedOnly: true)
        model.bindForTesting(personPK: 1, frames: makeFrames(3))
        poll()
        kill(pid, SIGKILL)
        helper?.waitUntilExit()
        poll()
        XCTAssertEqual(launches, ["1 shade"])
    }

    func testSameCoverageDoesNotBlockTheNextPerson() {
        for pk in [Int64(1), 2] {
            model.bindForTesting(personPK: pk, frames: makeFrames(3))
            model.refreshRelitBadges()
            model.pumpAutoChain()
            model.relitBakeLaunching = false
        }
        XCTAssertEqual(launches, ["1 shade", "2 shade"])
    }

    /// The other lights are only made when asked for.
    func testOnlyTheLightInUseIsMadeByItself() throws {
        let frames = makeFrames(3)
        let person = Int64(1)
        for f in frames {
            let url = model.cache.relitURL(for: f, target: "shade")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try Data("""
            {"pk": 1, "target": "shade", "total": 3, "done": 3, "running": false,
             "recipe": "\(AppModel.currentRelitRecipe)", "recipe_since": 0, "pid": 1}
            """.utf8).write(to: model.cache.directory
                .appendingPathComponent("relit-shade/bake-state-1.json"))
        model.bindForTesting(personPK: person, frames: frames)
        model.refreshRelitBadges()
        model.pumpAutoChain()
        XCTAssertEqual(launches, [])

        model.relitTarget = "golden"
        model.refreshRelitBadges()
        model.pumpAutoChain()
        XCTAssertEqual(launches, ["1 golden"])
    }

    /// The straightening pass has no looks of its own; taking them from it
    /// changed the picks, and so what had to be relit.
    func testStraighteningKeepsTheTimeline() throws {
        let frames = makeFrames(40)
        for (i, frame) in frames.enumerated() {
            // Every third photo is sharp: without looks the picks differ.
            let crop = i % 3 == 0
                ? try TestCrops.jpeg((0.5, 0.4, 0.3), square: (0.95, 0.9, 0.85))
                : try TestCrops.jpeg((0.5, 0.4, 0.3), square: (0.51, 0.41, 0.31))
            try writeCrop(crop, frame.faceUUID)
        }
        model.bindForTesting(personPK: 1, frames: frames)
        model.filters.perMonthKeep = 1
        model.refreshPlaylistFromCache()
        spin(1)
        let looks = model.looks
        XCTAssertFalse(looks.isEmpty)
        let before = model.playlist.map(\.faceUUID)
        let person = Person(id: 1, fullName: "P", displayName: "P", faceCount: 40,
                            keyFacePK: nil, keyFaceUUID: nil)
        model.batches.pulse(BatchJob(kind: .frontalize, person: person), .rowsChanged)
        spin(0.2)
        XCTAssertEqual(model.looks, looks)
        XCTAssertEqual(model.playlist.map(\.faceUUID), before)
    }

    func testInterruptedRebakeIsNotCountedAsDone() throws {
        let frames = makeFrames(3)
        for f in frames {
            let url = model.cache.relitURL(for: f, target: "shade")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        // Killed after one frame: the other two predate the recipe switch.
        let since = Date().timeIntervalSince1970 - 100
        for f in frames.dropFirst() {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: since - 100)],
                ofItemAtPath: model.cache.relitURL(for: f, target: "shade").path)
        }
        let state = model.cache.directory.appendingPathComponent("relit-shade/bake-state-1.json")
        try Data("""
            {"pk": 1, "target": "shade", "total": 3, "done": 1, "running": true,
             "recipe": "\(AppModel.currentRelitRecipe)", "recipe_since": \(since), "pid": 1}
            """.utf8).write(to: state)

        model.bindForTesting(personPK: 1, frames: frames)
        model.refreshRelitBadges()
        XCTAssertEqual(model.relitRecipeCoverage["shade"]?.hits, 1)
        XCTAssertEqual(model.relitRecipeCoverage["shade"]?.samples, 3)
        XCTAssertEqual(model.relitCoverage?.done, 1)
    }

    // MARK: - Tempo

    private func settingsFile(_ pk: Int64) -> URL {
        model.cache.directory.appendingPathComponent("settings-\(pk).json")
    }

    func testOldSettingsFilesGetTheSlowerPaceAndKeepEverythingElse() throws {
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            PersistedPlayerSettings(
                filters: FilterSettings(maxYawDegrees: 3), showLabels: false,
                colorBalanceOn: false, poseNormalizeOn: true, canonicalView: false,
                contentFPS: 6.4, fadeFrames: 8))) as? [String: Any])
        old["targetDuration"] = 10
        try JSONSerialization.data(withJSONObject: old).write(to: settingsFile(7))
        model.loadSettings(personPK: 7)
        XCTAssertEqual(model.pacing.photosPerSecond, 4)
        XCTAssertEqual(model.pacing.fade, 0.8533, accuracy: 1e-3)
        XCTAssertNil(model.pacing.targetDuration)
        XCTAssertEqual(model.filters.maxYawDegrees, 3)
        XCTAssertFalse(model.showLabels)
    }

    // MARK: - Same room

    /// Stands in for making photos: `refuse` can't be used, `missing` don't load.
    private func fakeRooms(refuse: Set<String> = [], missing: Set<String> = []) -> () -> [[String]] {
        var rounds: [[String]] = []
        let cache = model.cache
        model.roomMaker = { pk, frames, _, room, _, _ in
            var result = CropCache.RoomResult()
            result.notes = cache.roomNotes(personPK: pk)
            var round: [String] = []
            for frame in frames where !cache.hasRoom(frame, room: room) {
                round.append(frame.faceUUID)
                if refuse.contains(frame.faceUUID) {
                    result.notes.problems[frame.faceUUID] = "unclear"
                } else if missing.contains(frame.faceUUID) {
                    result.missing.insert(frame.faceUUID)
                } else {
                    let url = cache.roomURL(for: frame, room: room)
                    try? FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? Data("x".utf8).write(to: url)
                    result.made += 1
                }
            }
            DispatchQueue.main.sync { rounds.append(round) }
            return result
        }
        return { rounds }
    }

    /// High up in the photo, so shoulders fit.
    private func bindForRooms(_ count: Int) throws -> [Frame] {
        let frames = makeFrames(count).map { f in
            Frame(facePK: f.facePK, faceUUID: f.faceUUID, assetPK: 0, assetUUID: "", dateUNIX: f.dateUNIX,
                  centerX: 0.5, centerY: 0.8, size: 0.2, roll: 0, yaw: 0, quality: 0.9, glassesType: 0,
                  eyesState: 2, gazeType: 1, smileType: 0, orientation: 1,
                  pixelWidth: 3000, pixelHeight: 3000, gazeAngle: nil)
        }
        for frame in frames { try writeCrop(TestCrops.jpeg((0.6, 0.4, 0.3)), frame.faceUUID) }
        model.bindForTesting(personPK: 1, frames: frames)
        model.filters.perMonthKeep = 1
        model.refreshPlaylistFromCache()
        spin(0.5)
        return frames
    }

    /// The pickers show only the day, but carry a time that can fall on
    /// either side of a photo taken that day.
    func testFromAndToKeepPhotosTakenOnThoseDays() throws {
        _ = try bindForRooms(20)
        let all = model.playlist
        XCTAssertGreaterThan(all.count, 4)
        let calendar = Calendar(identifier: .gregorian)
        func midnight(_ frame: Frame) -> Date {
            calendar.startOfDay(for: Date(timeIntervalSince1970: frame.dateUNIX))
        }
        var limits = model.filters
        limits.startDate = midnight(all[1]).addingTimeInterval(82_800)
        limits.endDate = midnight(all[3])
        model.filters = limits
        spin(0.5)
        XCTAssertEqual(model.playlist.first?.faceUUID, all[1].faceUUID)
        XCTAssertEqual(model.playlist.last?.faceUUID, all[3].faceUUID)
    }

    func testARoomShowsOnlyItsOwnPhotosAndReplacesTheOnesItCannotUse() throws {
        defer { CropCache.room = nil }
        let frames = try bindForRooms(20)
        let ordinary = model.playlist.map(\.faceUUID)
        XCTAssertGreaterThan(ordinary.count, 4)
        let refused = Set([ordinary[1], ordinary[3]])
        let rounds = fakeRooms(refuse: refused)
        launches = []
        model.room = .library
        XCTAssertEqual(CropCache.room, .library)
        XCTAssertTrue(model.playlist.isEmpty, "nothing is ready, and nothing else is shown")
        spin(0.5)

        let shown = model.playlist
        XCTAssertGreaterThan(shown.count, 1)
        XCTAssertEqual(shown, model.roomPicks)
        XCTAssertTrue(refused.isDisjoint(with: shown.map(\.faceUUID)))
        XCTAssertTrue(shown.allSatisfy { model.cache.hasRoom($0, room: .library) })
        let tried = rounds().flatMap { $0 }
        XCTAssertEqual(tried.count, Set(tried).count, "each photo is tried once")
        XCTAssertEqual(launches, [], "nothing is relit for a room")

        model.room = nil
        XCTAssertNil(CropCache.room)
        XCTAssertEqual(model.playlist.map(\.faceUUID), ordinary)
        XCTAssertEqual(frames.count, 20)
    }

    func testARoomStopsWhenNoOriginalLoads() throws {
        defer { CropCache.room = nil }
        let frames = try bindForRooms(20)
        let rounds = fakeRooms(missing: Set(frames.map(\.faceUUID)))
        model.room = .studio
        spin(0.5)
        XCTAssertTrue(model.roomStuck)
        XCTAssertEqual(rounds().count, 1, "it doesn't work through the whole library")
        model.refreshPlaylistFromCache()
        spin(0.2)
        XCTAssertEqual(rounds().count, 1)

        // Choosing it again tries again.
        _ = fakeRooms()
        model.room = nil
        model.room = .studio
        spin(0.5)
        XCTAssertFalse(model.roomStuck)
        XCTAssertGreaterThan(model.playlist.count, 1)
    }

    func testTheRoomIsRememberedPerPerson() {
        defer { CropCache.room = nil }
        model.bindForTesting(personPK: 7, frames: [])
        model.pacing.setSpeed(2.5)
        model.room = .studio
        model.loadSettings(personPK: 8)
        XCTAssertNil(model.room)
        XCTAssertNil(CropCache.room)
        model.loadSettings(personPK: 7)
        XCTAssertEqual(model.room, .studio)
        XCTAssertEqual(CropCache.room, .studio)
        XCTAssertEqual(model.pacing.photosPerSecond, 2.5, accuracy: 0.01)
    }

    func testTempoIsRememberedPerPerson() {
        model.bindForTesting(personPK: 7, frames: [])
        model.pacing.setSpeed(2.5)
        model.pacing.setFade(0.6)
        let chosen = model.pacing
        model.loadSettings(personPK: 8)
        XCTAssertEqual(model.pacing, Pacing(), "someone new starts at the default")
        model.loadSettings(personPK: 7)
        XCTAssertEqual(model.pacing, chosen)
    }

    func testChosenLengthHoldsWhenTheTimelineChanges() {
        model.playlist = makeFrames(41)
        model.pacing.setDuration(10, count: 41)
        XCTAssertEqual(model.pacing.photosPerSecond, 4)
        model.playlist = makeFrames(21)
        XCTAssertEqual(model.pacing.photosPerSecond, 2)
        model.pacing.setSpeed(3)
        model.playlist = makeFrames(41)
        XCTAssertEqual(model.pacing.photosPerSecond, 3)
    }

    func testRendererTakesTheTempo() {
        var pacing = Pacing()
        pacing.setSpeed(3)
        pacing.setFade(0.5)
        let renderer = TimelapseRenderer(cache: model.cache)
        renderer.adopt(pacing)
        XCTAssertEqual(renderer.contentFPS, 3)
        XCTAssertEqual(renderer.fadeFrames, 10, accuracy: 1e-9)
    }
}

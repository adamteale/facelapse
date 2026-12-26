import AVFoundation
import FacelapseTestSupport
import XCTest

/// Opens the packaged app on a pretend library of drawn people, uses it the
/// way someone would, and checks what it shows and saves. Needs the app:
///
///     scripts/build_app.sh
///     scripts/test_app.sh dist/Facelapse-0.0.0.zip
///
/// Not covered, so check by hand before a release (see CONTRIBUTING.md):
/// macOS's own permission prompts, iCloud downloads and the optional extras.
final class EndToEndTests: XCTestCase {
    private var home: URL!
    private var app: PackagedApp!
    private var originals: [Original] = []
    private var maya: [Original] { originals.filter { $0.person == "Maya" } }
    private var lena: [Original] { originals.filter { $0.person == "Lena" } }

    /// The right photo differs by about 4, or up to 20 for the baby, whose
    /// eyes Apple's face finder misplaces most. In wrong colours it's 38 or more.
    private let same = 25.0

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["FACELAPSE_APP"] != nil else {
            throw XCTSkip("set FACELAPSE_APP to a packaged app to run this")
        }
        originals = try Original.all()
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-e2e-\(UUID().uuidString)")
        try makeLibrary()
        try launch()
    }

    override func tearDown() {
        app?.kill()
        if let home { try? FileManager.default.removeItem(at: home) }
    }

    // MARK: - Tests

    func testPickingWatchingAndExporting() throws {
        try app.wait(for: "list of people") { $0.name == "2 named people" }
        try open("Maya", photos: 24)

        // It plays by itself, and stops when asked.
        let start = try position()
        usleep(700_000)
        XCTAssertGreaterThan(try position(), start)
        try app.press("Pause")
        usleep(500_000)   // the slider catches up four times a second
        let stopped = try position()
        usleep(500_000)
        XCTAssertEqual(try position(), stopped)

        let timeline = try timelineDays()
        XCTAssertGreaterThanOrEqual(timeline.count, 12)
        XCTAssertTrue(Set(timeline).isSubset(of: maya.map(\.day)), "\(timeline)")

        // Jumping while paused shows that photo, in its own colours.
        try app.press("Even out light and colour")
        var played: [String: Picture] = [:]
        for day in [timeline.first!, timeline[timeline.count / 2], timeline.last!, timeline[2]] {
            try jump(to: day)
            played[day] = try assertPlayer(shows: day)
        }

        // Every shape is saved, at its size and length, with the right photos.
        for (choice, file, size) in [
            ("Square, 1080 × 1080", "facelapse-Maya.mov", CGSize(width: 1080, height: 1080)),
            ("Instagram portrait, 1080 × 1350", "facelapse-Maya-portrait.mov", CGSize(width: 1080, height: 1350)),
            ("Story or reel, 1080 × 1920", "facelapse-Maya-story.mov", CGSize(width: 1080, height: 1920)),
        ] {
            let movie = try export(choice, file)
            XCTAssertEqual(movie.size, size, file)
            XCTAssertEqual(movie.seconds, Double(timeline.count - 1) / 4, accuracy: 0.1, file)
            if size.width == size.height {
                for i in [0, timeline.count / 2, timeline.count - 1] {
                    let picture = try movie.picture(at: Double(i) / 4)
                    try assert(picture, is: timeline[i], "\(file), photo \(i)")
                    let gap = picture.difference(from: played[timeline[i]]!, coarse: true)
                    XCTAssertLessThan(gap, 4, "\(file) doesn't look like the player on \(timeline[i])")
                }
            }
        }

        // The other person has only her own photos.
        try app.press("People")
        try open("Lena", photos: 3)
        XCTAssertTrue(Set(try timelineDays()).isSubset(of: lena.map(\.day)))

        XCTAssertEqual(try app.quit(), 0)
    }

    func testFacesMorph() throws {
        try open("Maya", photos: 24)
        try app.press("Even out light and colour")
        let count = try timelineDays().count
        let movie = try export("Square, 1080 × 1080", "facelapse-Maya.mov")
        // Halfway between two photos a fade is one on top of the other. In a
        // morph the features have moved, so the face looks different: by up to
        // 10 on these photos, against 1.5 at most for fades (2026-12-24).
        let moved = try (0..<count - 1).map { i in
            let fade = Picture.fade(try movie.picture(at: Double(i) / 4),
                                    try movie.picture(at: Double(i + 1) / 4))
            return try movie.picture(at: (Double(i) + 0.5) / 4).faceDifference(from: fade)
        }
        XCTAssertGreaterThan(moved.max()!, 5, "photos fade instead of morphing")
    }

    func testChoicesAreKept() throws {
        try open("Maya", photos: 24)
        XCTAssertEqual(try value(of: "Even spacing"), "1")
        try app.press("Even spacing")
        try app.wait(for: "Even spacing off") { $0.name == "Even spacing" && $0.value == "0" }
        XCTAssertEqual(try app.quit(), 0)

        try launch()
        try open("Maya", photos: 24)
        XCTAssertEqual(try value(of: "Even spacing"), "0")
    }

    /// Someone who hasn't allowed Photos is told so, and what to do.
    func testMissingPhotosAccessIsExplained() throws {
        try app.setPhotosAccess("empty")
        try app.press(try app.wait(for: "Maya") { $0.name.contains("Maya, 24 faces") }.name)
        try app.wait(for: "nothing found") { $0.name == "Photos isn't showing Facelapse any photos" }
        try app.setPhotosAccess("refused")
        try app.press("Try again")
        try app.wait(for: "refusal") { $0.name == "Facelapse isn't allowed to see your photos" }
        XCTAssertTrue(try app.controls().contains { $0.name == "Open Photos access…" })

        try app.setPhotosAccess("allowed")
        try app.press("Try again")
        try app.wait(for: "24 photos ready") { $0.name == "24 photos ready" }
        try app.wait(for: "player") { $0.name == "Position" }
        XCTAssertFalse(try app.controls().contains { $0.name == "Try again" })

        // With every photo prepared, access isn't needed.
        try app.setPhotosAccess("refused")
        try app.press("People")
        try open("Maya", photos: 24)
        XCTAssertFalse(try app.controls().contains { $0.name == "Try again" })

        // With some missing, the rest still play, under a warning.
        try app.press("People")
        let crops = home.appendingPathComponent("Library/Application Support/Facelapse/cache/raw")
        for photo in maya.prefix(3) {
            try FileManager.default.removeItem(at: crops.appendingPathComponent(
                "\(photo.uuid.prefix(1))/\(photo.uuid).jpg"))
        }
        try open("Maya", of: 24, photos: 21)
        try app.wait(for: "warning") {
            $0.name == "Facelapse isn't allowed to see your photos, so the rest can't be added."
        }
    }

    /// The same place and light for every photo, in the player and exports.
    func testSameRoom() throws {
        app.kill()
        try? FileManager.default.removeItem(at: home)
        let photos = home.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let library = try FakePhotosLibrary(at: home.appendingPathComponent(
            "Pictures/Photos Library.photoslibrary/database/Photos.sqlite"))
        try library.addPerson(1, name: "Lisa", displayName: "Lisa", faceCount: 8)
        for i in 0..<8 {
            let uuid = "\(i)A5A0000-DEAD-4000-8000-00000000000\(i)", shift = i * 23 % 60
            try Sitter.jpeg(shift: shift, light: 0.5 + Double(i % 4) * 0.2)
                .write(to: photos.appendingPathComponent(uuid + ".jpg"))
            let place = Sitter.face(shift: shift)
            var face = FakePhotosLibrary.Face(uuid, person: 1, date: 1.4e9 + Double(i) * 6e6)
            face.assetUUID = uuid
            (face.centerX, face.centerY, face.size) = place
            // The library says they're bigger: it leaves small photos out.
            (face.width, face.height) = (Sitter.width * 4, Sitter.height * 4)
            try library.add(face)
        }
        library.close()
        try launch(photos: photos)
        try open("Lisa", photos: 8)
        let days = try timelineDays()
        XCTAssertGreaterThan(days.count, 3)
        func pictures() throws -> [Picture] {
            try [days[0], days[1], days[2]].map { day in
                try press(day)
                usleep(600_000)
                let file = home.appendingPathComponent("player.png")
                try app.playerPicture(to: file)
                return Picture(try Picture.load(file))
            }
        }
        let walls = [CGRect(x: 0.02, y: 0.05, width: 0.14, height: 0.2),
                     CGRect(x: 0.84, y: 0.05, width: 0.14, height: 0.2)]
        let face = CGRect(x: 0.44, y: 0.47, width: 0.12, height: 0.06)
        let before = try pictures()

        try app.choose("Library", from: "Room")
        let ready = { (c: PackagedApp.Control) in c.name.hasPrefix("\(days.count) photos. ") }
        try app.wait(for: "the room", ready)
        XCTAssertEqual(try timelineDays(), days, "every one of these photos works")
        let after = try pictures()
        for wall in walls {
            XCTAssertGreaterThan(after[0].difference(from: before[0], in: wall), 15, "still the old place")
            for picture in after {
                XCTAssertLessThan(picture.difference(from: after[0], in: wall), 4, "the wall changes")
            }
        }
        for picture in after {
            XCTAssertLessThan(picture.difference(from: after[0], in: face), 15, "the light changes")
        }

        let square = try export("Square, 1080 × 1080", "facelapse-Lisa.mov")
        let story = try export("Story or reel, 1080 × 1920", "facelapse-Lisa-story.mov")
        XCTAssertEqual(story.size, CGSize(width: 1080, height: 1920))
        for i in 0..<days.count {
            for time in [Double(i), Double(i) + 0.5] where Int(time.rounded(.up)) < days.count {
                let picture = try square.picture(at: time / 4)
                for wall in walls {
                    XCTAssertLessThan(picture.difference(from: after[0], in: wall), 5, "at \(time)")
                }
            }
        }

        // It's still on next time, and goes away when asked.
        XCTAssertEqual(try app.quit(), 0)
        try launch(photos: photos)
        try open("Lisa", photos: 8)
        try app.wait(for: "the room", ready)
        try app.choose("Off", from: "Room")
        try app.wait(for: "ordinary settings") { $0.name == "Straighten faces" }
        XCTAssertEqual(try timelineDays(), days)   // pauses it, too
        for (picture, old) in zip(try pictures(), before) {
            XCTAssertLessThan(picture.difference(from: old, in: walls[0]), 3)
        }
    }

    /// The drawn people have no shoulders in the picture.
    func testARoomNobodyFitsInCanBeLeft() throws {
        try open("Maya", photos: 24)
        try app.choose("Library", from: "Room")
        let sorry = { (c: PackagedApp.Control) in c.name.hasPrefix("Not enough photos show Maya clearly") }
        try app.wait(for: "explanation", sorry)
        try app.press("People")
        try open("Maya", photos: 24)
        try app.wait(for: "explanation", sorry)
        try app.choose("Off", from: "Room")
        XCTAssertGreaterThanOrEqual(try timelineDays().count, 12)
    }

    // MARK: - Steps

    private func launch(photos: URL = Original.folder) throws {
        let path = ProcessInfo.processInfo.environment["FACELAPSE_APP"]!
        app = try PackagedApp(
            executable: URL(fileURLWithPath: path).appendingPathComponent("Contents/MacOS/Facelapse"),
            home: home, photos: photos)
    }

    private func makeLibrary() throws {
        let library = try FakePhotosLibrary(at: home.appendingPathComponent(
            "Pictures/Photos Library.photoslibrary/database/Photos.sqlite"))
        defer { library.close() }
        for (pk, name) in [(Int64(1), "Maya"), (2, "Lena")] {
            let photos = originals.filter { $0.person == name }
            try library.addPerson(pk, name: name, displayName: name, faceCount: photos.count)
            for photo in photos {
                var face = FakePhotosLibrary.Face(photo.uuid, person: pk, date: photo.date)
                face.assetUUID = photo.uuid
                face.centerX = (photo.leftEye[0] + photo.rightEye[0]) / 2 / Original.size.width
                face.centerY = 1 - ((photo.leftEye[1] + photo.rightEye[1]) / 2 + 40) / Original.size.height
                face.size = 0.45
                try library.add(face)
            }
        }
    }

    private func open(_ person: String, of faces: Int? = nil, photos: Int) throws {
        let button = try app.wait(for: person) {
            $0.role == "AXButton" && $0.name.contains("\(person), \(faces ?? photos) faces")
        }
        try app.press(button.name)
        try app.wait(for: "\(photos) photos ready") { $0.name == "\(photos) photos ready" }
        try app.wait(for: "player") { $0.name == "Position" }
    }

    private func daysOnScreen() throws -> [String] {
        try app.controls().map(\.name).filter {
            $0.range(of: #"^\d{4}-\d\d-\d\d$"#, options: .regularExpression) != nil
        }
    }

    /// The days in the strip under the player, in order. Only those near the
    /// photo on show are on screen, so this pauses and walks along it.
    private func timelineDays() throws -> [String] {
        let label = try app.wait(for: "number of photos") { $0.name.contains(" photos · ") }.name
        let count = try XCTUnwrap(Int(label.prefix { $0.isNumber }), label)
        if try app.controls().contains(where: { $0.name == "Pause" }) { try app.press("Pause") }
        var days = Set(try daysOnScreen())
        for towards in [{ (s: [String]) in s.first }, { $0.last }] {
            while days.count < count, let end = towards(try daysOnScreen()) {
                let before = try daysOnScreen()
                try app.press(end)
                let deadline = Date().addingTimeInterval(1)
                while try daysOnScreen() == before && Date() < deadline { usleep(50_000) }
                let now = try daysOnScreen()
                days.formUnion(now)
                if now == before { break }   // the end
            }
        }
        XCTAssertEqual(days.count, count, "the strip and \"\(label)\" disagree")
        return days.sorted()
    }

    private func original(_ day: String) throws -> Original {
        try XCTUnwrap(originals.first { $0.day == day }, day)
    }

    private func value(of name: String) throws -> String {
        try app.wait(for: name, seconds: 5) { $0.name == name && !$0.value.isEmpty }.value
    }

    private func position() throws -> Double {
        try XCTUnwrap(Double(try value(of: "Position")))
    }

    /// Presses that day in the strip, walking along to it if need be.
    private func press(_ day: String) throws {
        let deadline = Date().addingTimeInterval(30)
        while try !daysOnScreen().contains(day) {
            let shown = try daysOnScreen()
            guard Date() < deadline, !shown.isEmpty else {
                throw PackagedApp.Problem(description: "can't reach \(day) in the strip, only \(shown)")
            }
            try app.press(try XCTUnwrap(day < shown[0] ? shown.first : shown.last))
            usleep(300_000)
        }
        try app.press(day)
    }

    private func jump(to day: String) throws {
        try press(day)
        let month = try original(day).month
        try app.wait(for: month, seconds: 10) { $0.name == month }
    }

    @discardableResult
    private func assertPlayer(shows day: String) throws -> Picture {
        // The photo may take a moment to load.
        let file = home.appendingPathComponent("player.png")
        let expected = try original(day).linedUp(), deadline = Date().addingTimeInterval(5)
        var shown: Picture
        repeat {
            try app.playerPicture(to: file)
            shown = Picture(try Picture.load(file))
        } while shown.difference(from: expected, coarse: true) > same && Date() < deadline
        try assert(shown, is: day, "player")
        return shown
    }

    private func assert(_ picture: Picture, is day: String, _ where: String) throws {
        let ranked = try originals
            .map { (day: $0.day, difference: picture.difference(from: try $0.linedUp(), coarse: true)) }
            .sorted { $0.difference < $1.difference }
        XCTAssertEqual(ranked[0].day, day, "\(`where`) shows another photo")
        XCTAssertLessThan(ranked[0].difference, same, "\(`where`) shows \(day) in the wrong colours or place")
    }

    // MARK: - Movies

    private struct Movie {
        let size: CGSize, seconds: Double
        let frames: AVAssetImageGenerator

        func picture(at seconds: Double) throws -> Picture {
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            return Picture(try frames.copyCGImage(at: time, actualTime: nil))
        }
    }

    private func export(_ choice: String, _ file: String) throws -> Movie {
        let url = home.appendingPathComponent("Movies/\(file)")
        try app.choose(choice, from: "Export")
        let deadline = Date().addingTimeInterval(120)
        while try !app.revealed().contains(where: { $0.hasSuffix("/Movies/\(file)") }) {
            guard Date() < deadline else { throw PackagedApp.Problem(description: "\(file) wasn't saved") }
            usleep(200_000)
        }
        try app.wait(for: "Saved to Movies") { $0.name == "Saved to Movies" }
        let asset = AVURLAsset(url: url)
        let track = try XCTUnwrap(asset.tracks(withMediaType: .video).first)
        let frames = AVAssetImageGenerator(asset: asset)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        return Movie(size: track.naturalSize, seconds: asset.duration.seconds, frames: frames)
    }
}

import XCTest
@testable import FacelapseCore

final class RelitBakeStateTests: XCTestCase {
    private func state(recipe: String, since: Double?) throws -> RelitBakeState {
        let sinceField = since.map { ", \"recipe_since\": \($0)" } ?? ""
        return try JSONDecoder().decode(RelitBakeState.self, from: Data("""
            {"pk": 1, "target": "window", "total": 65, "done": 10,
             "recipe": "\(recipe)", "running": true\(sinceField)}
            """.utf8))
    }

    func testFilesOlderThanTheRecipeSwitchAreNotCurrent() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("relit-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let now = Date().timeIntervalSince1970
        XCTAssertFalse(try state(recipe: "new", since: now).isCurrent(file, recipe: "new"),
                       "a missing file is never current")
        try Data("x".utf8).write(to: file)

        XCTAssertTrue(try state(recipe: "new", since: now - 60).isCurrent(file, recipe: "new"))
        XCTAssertFalse(try state(recipe: "new", since: now + 60).isCurrent(file, recipe: "new"),
                       "left over from the previous recipe")
        XCTAssertFalse(try state(recipe: "old", since: now - 60).isCurrent(file, recipe: "new"))
        // State files from before recipe_since existed.
        XCTAssertTrue(try state(recipe: "new", since: nil).isCurrent(file, recipe: "new"))
    }

    func testNoLockFileMeansNothingIsRunning() {
        XCTAssertNil(RelitBakeState.livePID(cache: FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-none-\(UUID().uuidString)")))
    }
}

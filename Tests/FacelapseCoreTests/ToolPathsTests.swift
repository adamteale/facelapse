import XCTest
@testable import FacelapseCore

final class ToolPathsTests: XCTestCase {
    func testWhereTheOptionalToolsLive() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-tools-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let installed = home.path + "/Library/Application Support/Facelapse/tools"
        let checkout = home.path + "/code/facelapse-tools"
        func root(_ env: [String: String] = [:]) -> String {
            ToolPaths.root(environment: env, home: home).path
        }
        XCTAssertEqual(root(), installed)
        try FileManager.default.createDirectory(
            atPath: checkout, withIntermediateDirectories: true)
        XCTAssertEqual(root(), checkout)
        try FileManager.default.createDirectory(
            atPath: installed, withIntermediateDirectories: true)
        XCTAssertEqual(root(), installed)
        XCTAssertEqual(root(["FACELAPSE_TOOLS": "/elsewhere"]), "/elsewhere")
    }

    func testScriptsAreFoundInTheSourceTree() {
        for name in ["relight_tier.py", "run_frontalize.py", "mp_realign.py", "tool_paths.py"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: ToolPaths.script(name)), name)
        }
    }
}

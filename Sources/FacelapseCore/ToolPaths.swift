import Foundation

/// Where the optional Python helpers live. The app works without them;
/// straightening and relighting need them (`tools/setup.sh` installs them).
/// `tools/tool_paths.py` follows the same rules; change them together.
public enum ToolPaths {
    /// Models and Python environments. `FACELAPSE_TOOLS` wins, then the
    /// place setup.sh installs to, then a folder next to a source checkout.
    public static func root(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let set = environment["FACELAPSE_TOOLS"], !set.isEmpty {
            return URL(fileURLWithPath: NSString(string: set).expandingTildeInPath)
        }
        let installed = home.appendingPathComponent(
            "Library/Application Support/Facelapse/tools", isDirectory: true)
        let checkout = home.appendingPathComponent("code/facelapse-tools", isDirectory: true)
        let fm = FileManager.default
        return !fm.fileExists(atPath: installed.path) && fm.fileExists(atPath: checkout.path)
            ? checkout : installed
    }

    /// A script from this repo's `tools` folder: the app carries a copy, and
    /// a build run from the source tree uses the tree's own.
    public static func script(_ name: String) -> String {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("tools/\(name)")
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools/\(name)").path
    }

    public static var livePortrait: String { path("liveportrait") }
    public static var livePortraitPython: String { path("liveportrait/.venv/bin/python") }
    public static var relightPython: String { path("lbm-venv/bin/python") }
    public static var mediapipePython: String { path("mediapipe-venv/bin/python") }
    public static var faceModel: String { path("models/face_landmarker.task") }

    /// Straightening turned faces is installed.
    public static var canStraighten: Bool {
        exist(livePortraitPython, script("run_frontalize.py"))
    }
    /// Relighting is installed.
    public static var canRelight: Bool {
        exist(relightPython, path("LBM/ckpts/relighting"), faceModel, script("relight_tier.py"))
    }

    private static func path(_ relative: String) -> String {
        root().appendingPathComponent(relative).path
    }

    private static func exist(_ paths: String...) -> Bool {
        paths.allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }
}

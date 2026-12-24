import Foundation

/// MediaPipe-instrumented rigid realign of S3 frontal renders onto the
/// canonical eye line (realign-v2, 2026-10-10).
///
/// Why: the LivePortrait pasteback preserves the source framing but pose
/// retargeting physically moves the face inside the crop (measured on
/// one person's photos: eye-midpoint off canonical p50 ~57px, tails ~160px). Vision landmarks on neural renders
/// carry constant ~1-inter-eye errors and the old Vision-based realign
/// baked misalignment into the tier; MediaPipe measures renders as
/// precisely as real photos (eye-line roll p50 0.30°, 0 side swaps).
/// The python pass (`tools/mp_realign.py`, dedicated venv) gates each
/// measurement for plausibility, then warps the crop in place with a
/// 2-point similarity (rotation + uniform scale + translation — no
/// distortion). Measured post-warp residuals: 0.4–2.6px.
///
/// Setup: tools/setup.sh. See ToolPaths for where things live.
/// Overrides: FACELAPSE_MP_PYTHON, FACELAPSE_MP_SCRIPT, FACELAPSE_MP_MODEL.
/// When unavailable, callers fall back to their legacy paths unchanged.
public enum FrontalRealign {
    public struct Result: Codable, Equatable {
        public let file: String
        public let uuid: String
        /// "ok" (warped), "already" (measured aligned — adopt), "fail".
        public let status: String
        public let reason: String?
        public let off_px: Double?
        public let roll_deg: Double?
        public let scale: Double?

        /// ok/already → adopt into the frontal tier; anything else → raw
        /// fallback (the staged render is not trusted framing-wise).
        public var adoptable: Bool { status == "ok" || status == "already" }
    }

    public struct Report: Codable, Equatable {
        public let n: Int
        public let ok: Int
        public let already: Int
        public let fail: Int
        public let results: [Result]

        public func result(forUUID uuid: String) -> Result? {
            results.first { uuid.hasPrefix($0.uuid) }
        }

        public var summary: String {
            "mediapipe realign: \(ok) warped, \(already) already aligned, \(fail) rejected (of \(n))"
        }
    }

    public static var venvPython: String {
        if let p = ProcessInfo.processInfo.environment["FACELAPSE_MP_PYTHON"] {
            return p
        }
        return ToolPaths.mediapipePython
    }

    public static var modelPath: String {
        if let p = ProcessInfo.processInfo.environment["FACELAPSE_MP_MODEL"] {
            return p
        }
        return ToolPaths.faceModel
    }

    /// The pass itself; FACELAPSE_MP_SCRIPT overrides.
    public static var scriptPath: String {
        if let p = ProcessInfo.processInfo.environment["FACELAPSE_MP_SCRIPT"] {
            return p
        }
        return ToolPaths.script("mp_realign.py")
    }

    public static var isAvailable: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: venvPython)
            && fm.fileExists(atPath: scriptPath)
            && fm.fileExists(atPath: modelPath)
    }

    /// Blocking: run the realign pass over every *.jpg in `dir` (staging).
    /// Returns nil when the process failed to launch or emitted garbage.
    public static func realignStaging(at dir: String) -> Report? {
        run(args: [dir])
    }

    /// Blocking: realign an explicit path list. With `denseRoot`, runs in
    /// dense-only mode: no warping — each detected face gets a 468-pt
    /// MediaPipe sidecar `<uuid>.dense.json` under `<denseRoot>/<shard>/`.
    public static func realignFiles(_ paths: [String], denseRoot: String? = nil) -> Report? {
        guard !paths.isEmpty else {
            return Report(n: 0, ok: 0, already: 0, fail: 0, results: [])
        }
        let listURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("facelapse-realign-\(UUID().uuidString).txt")
        let list = paths.joined(separator: "\n")
        do { try list.write(to: listURL, atomically: true, encoding: .utf8) }
        catch { return nil }
        defer { try? FileManager.default.removeItem(at: listURL) }
        var args = ["--list", listURL.path]
        if let denseRoot {
            args += ["--dense-root", denseRoot, "--dense-only"]
        }
        return run(args: args)
    }

    // MARK: - Process plumbing

    private static func run(args: [String]) -> Report? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: venvPython)
        p.arguments = [scriptPath] + args + ["--model", modelPath]
        // MERGED environment + PYTHONUNBUFFERED=1 — the LivePortrait driver
        // lesson: a stripped env breaks python subtrees, and piped python
        // buffers stdout into silent "stuck" runs.
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["FACELAPSE_TOOLS"] = ToolPaths.root().path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()  // mediapipe chatty stderr → discard
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let report = try? JSONDecoder().decode(Report.self, from: data)
        else { return nil }
        return report
    }
}

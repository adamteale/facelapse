import Foundation
import XCTest

/// The packaged app running on a pretend library, worked through Driver.m.
/// Its home is a temporary folder, so nothing of the user's is read or written.
final class PackagedApp {
    struct Control: Decodable {
        let role, name, value: String
    }
    struct Problem: Error, CustomStringConvertible { let description: String }

    private struct Answer: Decodable {
        var problem: String?
        var items: [Control]?
        var revealed: [String]?
    }

    private let process = Process()
    private let requests = Pipe(), answers = Pipe()
    private var unread = Data()

    init(executable: URL, home: URL, photos: URL) throws {
        let fm = FileManager.default
        for folder in ["Library", "Movies", "tmp"] {
            try fm.createDirectory(
                at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        process.executableURL = executable
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": home.path,
            "CFFIXED_USER_HOME": home.path,
            "TMPDIR": home.appendingPathComponent("tmp").path,
            "FACELAPSE_TOOLS": home.appendingPathComponent("no extras").path,
            "FACELAPSE_E2E_PHOTOS": photos.path,
            "DYLD_INSERT_LIBRARIES": try Self.driver(in: home).path,
        ]
        process.standardInput = requests
        process.standardOutput = answers
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private static func driver(in folder: URL) throws -> URL {
        let library = folder.appendingPathComponent("driver.dylib")
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("Driver.m")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = ["clang", "-dynamiclib", "-fobjc-arc", "-o", library.path, source.path]
            + ["AppKit", "Metal", "MetalKit", "Photos"].flatMap { ["-framework", $0] }
        try clang.run()
        clang.waitUntilExit()
        guard clang.terminationStatus == 0 else { throw Problem(description: "Driver.m doesn't compile") }
        return library
    }

    /// Asks the app to quit the way the menu does, and returns its exit code.
    func quit() throws -> Int32 {
        try ask(["do": "quit"])
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        guard !process.isRunning else {
            kill()
            throw Problem(description: "the app didn't quit")
        }
        return process.terminationStatus
    }

    func kill() {
        if process.isRunning { process.terminate() }
    }

    // MARK: - Using it

    func controls() throws -> [Control] { try ask(["do": "list"]).items ?? [] }

    /// Files the app has offered to show in the Finder.
    func revealed() throws -> [String] { try ask(["do": "list"]).revealed ?? [] }

    func press(_ name: String) throws { try ask(["do": "press", "name": name]) }

    func choose(_ item: String, from menu: String) throws {
        try ask(["do": "menu", "name": menu, "item": item])
    }

    /// What macOS lets the app see: "allowed", "refused", or "empty" when
    /// it's allowed but Photos finds nothing.
    func setPhotosAccess(_ access: String) throws { try ask(["do": "access", "name": access]) }

    func playerPicture(to url: URL) throws { try ask(["do": "picture", "path": url.path]) }

    /// Waits for a control that `matches`, or fails saying what was on screen.
    @discardableResult
    func wait(
        for what: String, seconds: Double = 30, _ matches: (Control) -> Bool
    ) throws -> Control {
        let deadline = Date().addingTimeInterval(seconds)
        var seen: [Control] = []
        repeat {
            seen = try controls()
            if let found = seen.first(where: matches) { return found }
            usleep(100_000)
        } while Date() < deadline
        throw Problem(description: "no \(what) after \(Int(seconds)) s. On screen: "
            + seen.map(\.name).joined(separator: " | "))
    }

    @discardableResult
    private func ask(_ request: [String: String]) throws -> Answer {
        guard process.isRunning else {
            throw Problem(description: "the app stopped (\(process.terminationStatus))")
        }
        requests.fileHandleForWriting.write(
            try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
        let prefix = Data("driver: ".utf8)
        while true {
            while let end = unread.firstIndex(of: 0x0A) {
                let line = unread[unread.startIndex..<end]
                unread = Data(unread[(end + 1)...])
                guard line.starts(with: prefix) else { continue }   // the app's own output
                let answer = try JSONDecoder().decode(
                    Answer.self, from: Data(line.dropFirst(prefix.count)))
                if let problem = answer.problem { throw Problem(description: problem) }
                return answer
            }
            guard hasMore(within: 60) else {
                let doing = whatItIsDoing()
                Darwin.kill(process.processIdentifier, SIGKILL)
                throw Problem(description: "no answer to \(request) after 60 s. The app was here:\n\(doing)")
            }
            let more = answers.fileHandleForReading.availableData
            guard !more.isEmpty else {
                process.waitUntilExit()
                throw Problem(description: "the app crashed (\(process.terminationStatus))")
            }
            unread.append(more)
        }
    }

    /// Whether the app says something, or ends, in that time.
    private func hasMore(within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            var output = pollfd(
                fd: answers.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let left = deadline.timeIntervalSinceNow
            let found = poll(&output, 1, Int32(max(0, left) * 1000))
            if found > 0 { return true }
            if left <= 0 { return false }
        }
    }

    /// Where the app's main thread is stuck, for when it stops answering.
    private func whatItIsDoing() -> String {
        let sample = Process(), output = Pipe()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = ["\(process.processIdentifier)", "1", "-mayDie"]
        sample.standardOutput = output
        sample.standardError = FileHandle.nullDevice
        guard (try? sample.run()) != nil else { return "unknown" }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let graph = text.range(of: "Call graph:") else { return "unknown" }
        return text[graph.upperBound...].split(separator: "\n").prefix(150).joined(separator: "\n")
    }
}

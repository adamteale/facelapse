import Foundation

/// Diagnostics, off unless `FACELAPSE_DEBUG` is set: the lines name people
/// from the library. Writes unbuffered (append+close per line) to
/// /tmp/facelapse-select-debug.log AND stderr, so evidence survives any
/// stdout redirection/buffering.
enum SelectDebug {
    private static let lock = NSLock()
    private static var formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static let isOn = ProcessInfo.processInfo.environment["FACELAPSE_DEBUG"] != nil

    static func log(_ message: @autoclosure () -> String) {
        guard isOn else { return }
        let line = "\(formatter.string(from: Date())) SELECT-DEBUG \(message())\n"
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(Data(line.utf8))
        let url = URL(fileURLWithPath: "/tmp/facelapse-select-debug.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            try? h.seekToEnd()
            try? h.write(contentsOf: Data(line.utf8))
        }
    }
}

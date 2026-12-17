import Foundation

/// The live log: one line per action in ~/Library/Logs/ComputahLive/live.log, capped in size.
extension LiveCompanionController {
    /// Appends one line per action to ~/Library/Logs/ComputahLive/live.log (timings and outcomes, never typed text).
    nonisolated static func log(_ line: String) {
        // Tests never write to the user's log.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !Bundle.main.bundlePath.hasSuffix(".xctest"), NSClassFromString("XCTestCase") == nil else { return }
        let url = ProcessInfo.processInfo.environment["COMPUTAH_LIVE_LOG"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ComputahLive/live.log")
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        appendLogLine("\(stamp.string(from: Date())) \(line)\n", to: url)
    }

    nonisolated private static let logLock = NSLock()

    /// live.log stays under this size; the previous file is kept once as live.log.1.
    nonisolated static let logCapBytes = 5 * 1024 * 1024

    /// Appends a line, first moving a full log aside as `<name>.1` (replacing the older backup).
    nonisolated static func appendLogLine(_ line: String, to url: URL, capBytes: Int = logCapBytes) {
        logLock.lock()
        defer { logLock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size + line.utf8.count > capBytes {
            let backup = url.appendingPathExtension("1")
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: url, to: backup)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

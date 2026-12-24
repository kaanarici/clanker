import Foundation

/// One opaque identifier per spoken instruction, independent of provider, app and account IDs.
struct VoiceReviewCount {
    let id = UUID()
    var policy = 0
    var tool = 0

    var summary: String { "voice request=\(id) policy=\(policy) tool=\(tool)" }
}

/// The live log: one line per action in ~/Library/Logs/ComputahLive/live.log, capped in size.
extension LiveCompanionController {
    func startVoiceReviewCount(spoken: Bool) {
        finishVoiceReviewCount()
        guard spoken else { return }
        let count = VoiceReviewCount()
        voiceReviewCount = count
        Self.log("voice request=\(count.id) submitted")
    }

    func finishVoiceReviewCount() {
        guard let count = voiceReviewCount else { return }
        voiceReviewCount = nil
        Self.log(count.summary)
    }

    nonisolated private static let appBundleIdentifiers: Set<String> = [
        "io.github.kaanarici.computah-live",
    ]
    nonisolated private static let appExecutableNames: Set<String> = [
        "Clanker",
        "clanker",
    ]

    /// Returns the log destination for the current process, or `nil` for tests, probes, and helper scripts.
    /// Only the real app writes to `~/Library/Logs/ComputahLive/live.log`; probes may opt into a temp path
    /// via `COMPUTAH_LIVE_LOG`.
    nonisolated static func resolveLogURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundlePath: String = Bundle.main.bundlePath,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        executableName: String? = Bundle.main.executableURL?.lastPathComponent,
        processName: String = ProcessInfo.processInfo.processName,
        hasXCTestClass: Bool = (NSClassFromString("XCTestCase") != nil),
        fallbackHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        if environment["XCTestConfigurationFilePath"] != nil
            || bundlePath.hasSuffix(".xctest")
            || hasXCTestClass {
            return nil
        }
        if let override = environment["COMPUTAH_LIVE_LOG"] {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "/dev/null" { return nil }
            return URL(fileURLWithPath: trimmed)
        }
        let isRealApp = bundleIdentifier.map(appBundleIdentifiers.contains) == true
            || executableName.map(appExecutableNames.contains) == true
            || appExecutableNames.contains(processName)
        guard isRealApp else { return nil }
        let home: URL
        if let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envHome.isEmpty {
            home = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            home = fallbackHomeDirectory
        }
        return home.appendingPathComponent("Library/Logs/ComputahLive/live.log")
    }

    /// Sees every line before it is written (tests check that none carries a key or anyone's words).
    nonisolated(unsafe) static var logWatch: (@Sendable (String) -> Void)?

    /// Appends one line per action to ~/Library/Logs/ComputahLive/live.log (timings and outcomes, never typed text).
    nonisolated public static func log(_ line: String) {
        logWatch?(line)
        guard let url = resolveLogURL() else { return }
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

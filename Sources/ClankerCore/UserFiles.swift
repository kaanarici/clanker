import Foundation

/// Where the app keeps what belongs to the person: settings, notes, spending and keys.
/// A test process can't reach the real folder at all, and developer probes write to a scratch one.
public enum UserFiles {
    /// Settings, notes and spending.
    nonisolated(unsafe) public private(set) static var folder = keys

    /// Saved API keys. Probes read the real ones; tests never do.
    public static let keys: URL = {
        if NSClassFromString("XCTestCase") != nil { return scratch }
        let home = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (home.isEmpty ? FileManager.default.homeDirectoryForCurrentUser : URL(fileURLWithPath: home, isDirectory: true))
            .appendingPathComponent("Library/Application Support/ComputahLive", isDirectory: true)
    }()

    public static func useScratch() { folder = scratch }

    private static let scratch: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clanker-scratch-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }()
}

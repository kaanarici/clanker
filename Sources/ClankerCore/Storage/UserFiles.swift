import Darwin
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

    /// Atomically writes `data` to `url` with 0600 permissions inside a 0700 parent folder.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        restrict(dir, mode: 0o700)

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var closed = false
        defer {
            if !closed { _ = close(fd) }
            if fm.fileExists(atPath: tmpURL.path) { try? fm.removeItem(at: tmpURL) }
        }
        try data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = write(fd, base.advanced(by: written), buf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        guard close(fd) == 0 else {
            closed = true
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        closed = true
        guard rename(tmpURL.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        restrict(url, mode: 0o600)
    }

    static func restrict(_ url: URL, mode: Int) {
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        if perms & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }

    private static let scratch: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clanker-scratch-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }()
}

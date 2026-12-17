import Darwin
import Foundation

/// Stores provider API keys in private 0600 files inside a 0700 folder so ad-hoc signed rebuilds
/// and developer probes never trigger repeated macOS Keychain ACL prompts.
struct ProviderKeyVault {
    let directory: URL

    func load(_ provider: ModelProviderKind) throws -> String? {
        guard provider != .offlineRehearsal else { return nil }
        return APIKeyStore.load(from: APIKeyStore.fileURL(for: provider, directory: directory))
    }

    func save(_ value: String?, for provider: ModelProviderKind) throws {
        guard provider != .offlineRehearsal else { return }
        let file = APIKeyStore.fileURL(for: provider, directory: directory)
        guard let value else {
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            return
        }
        try APIKeyStore.writePrivateFile(value, to: file)
        guard APIKeyStore.load(from: file) == value else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    static var defaultVault: ProviderKeyVault {
        ProviderKeyVault(directory: APIKeyStore.directoryURL)
    }
}

public enum APIKeyStore {
    public static var directoryURL: URL {
        let home: URL
        if let envHome = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envHome.isEmpty {
            home = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        return home.appendingPathComponent("Library/Application Support/ComputahLive", isDirectory: true)
    }

    public static func fileURL(for provider: ModelProviderKind, directory: URL? = nil) -> URL {
        let base = directory ?? directoryURL
        switch provider {
        case .openAIResponses, .offlineRehearsal:
            return base.appendingPathComponent("openai-api-key")
        case .anthropic:
            return base.appendingPathComponent("anthropic-api-key")
        case .gemini:
            return base.appendingPathComponent("gemini-api-key")
        case .openRouter:
            return base.appendingPathComponent("openrouter-api-key")
        case .customCompatible:
            return base.appendingPathComponent("compatible-api-key")
        }
    }

    /// The saved key at `url`. A file others could read is narrowed back to 0600 first.
    static func load(from url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        restrict(url, mode: 0o600)
        guard let key = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Atomically writes `value` to `url` with 0600 permissions inside a 0700 parent folder.
    static func writePrivateFile(_ value: String, to url: URL) throws {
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
        let bytes = Array(value.utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { buf in
                write(fd, buf.baseAddress!.advanced(by: written), bytes.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            written += n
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

    public static func load(for provider: ModelProviderKind = .openAIResponses) -> String? {
        try? ProviderKeyVault.defaultVault.load(provider)
    }

    @discardableResult public static func save(_ key: String, for provider: ModelProviderKind) -> Bool {
        guard provider != .offlineRehearsal else { return false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try ProviderKeyVault.defaultVault.save(trimmed.isEmpty ? nil : trimmed, for: provider)
            return true
        } catch { return false }
    }

    /// Posted in-process after a key or provider connection changes.
    /// `object` is the key string (empty for keyless local servers); `userInfo` optionally carries
    /// `"provider"` (`ModelProviderKind.rawValue`), `"modelID"`, and `"endpointURL"`.
    public static let didChange = Notification.Name("ComputahLive.apiKeyDidChange")

    private static func restrict(_ url: URL, mode: Int) {
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        if perms & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }
}

/// Removes API keys, bearer/custom authorization headers, and credential query parameters from strings
/// before they are shown in banners or written to diagnostics.
public enum SecretScrubber {
    private static let patterns: [String] = [
        // Authorization / API key headers (including unknown auth schemes)
        #"(?i)(authorization\s*[:=]\s*[^\s,;\"']+\s+)[^\s,;\"']+"#,
        #"(?i)(x-api-key\s*[:=]\s*)[^\s,;\"']+"#,
        #"(?i)(x-goog-api-key\s*[:=]\s*)[^\s,;\"']+"#,
        #"(?i)(bearer\s+)[^\s,;\"']+"#,
        // Query parameters carrying keys or tokens
        #"(?i)([?&](?:api_?key|key|token|access_token)=)[^&\s\"']+"#,
        // Common provider key shapes (OpenAI, Anthropic, OpenRouter, Gemini)
        #"\bsk-[A-Za-z0-9._-]{10,}\b"#,
        #"\bAIza[0-9A-Za-z_-]{16,}\b"#,
        // Basic auth in URLs (https://user:pass@host)
        #"(https?://[^/\s:@]+:)[^/\s@]+@"#
    ]

    public static func scrub(_ text: String, knownSecrets: [String] = []) -> String {
        var out = text
        for secret in knownSecrets where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: "[redacted]")
        }
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(out.startIndex..., in: out)
            if regex.numberOfCaptureGroups >= 1 {
                if pattern.hasSuffix("@") {
                    out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "$1[redacted]@")
                } else {
                    out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "$1[redacted]")
                }
            } else {
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[redacted]")
            }
        }
        return out
    }
}

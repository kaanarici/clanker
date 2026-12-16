import Foundation

/// Keeps provider API keys in files only this user can read (0600, in a 0700 folder), so the app starts
/// live without launch arguments and without Keychain prompts after every rebuild.
public enum APIKeyStore {
    public static var directoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ComputahLive")
    }

    public static var fileURL: URL {
        fileURL(for: .openAIResponses)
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

    /// The saved OpenAI key (or any key at `url`). A file others could read is narrowed back to 0600 first.
    public static func load(from url: URL = fileURL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        restrict(url)
        guard let key = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func load(for provider: ModelProviderKind, directory: URL? = nil) -> String? {
        guard provider != .offlineRehearsal else { return nil }
        return load(from: fileURL(for: provider, directory: directory))
    }

    /// Posted in-process after a key or provider connection changes.
    /// `object` is the key string (empty for keyless local servers); `userInfo` optionally carries
    /// `"provider"` (`ModelProviderKind.rawValue`), `"modelID"`, and `"endpointURL"`.
    public static let didChange = Notification.Name("ComputahLive.apiKeyDidChange")

    public static func save(_ key: String, to url: URL = fileURL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: url.path, contents: Data(key.utf8),
                                       attributes: [.posixPermissions: 0o600])
        restrict(url)
    }

    public static func save(_ key: String, for provider: ModelProviderKind, directory: URL? = nil) {
        guard provider != .offlineRehearsal else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = fileURL(for: provider, directory: directory)
        if trimmed.isEmpty {
            delete(for: provider, directory: directory)
        } else {
            save(trimmed, to: url)
        }
    }

    public static func delete(for provider: ModelProviderKind, directory: URL? = nil) {
        guard provider != .offlineRehearsal else { return }
        try? FileManager.default.removeItem(at: fileURL(for: provider, directory: directory))
    }

    private static func restrict(_ url: URL) {
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        if perms & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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

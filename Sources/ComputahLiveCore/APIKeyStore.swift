import Foundation
import Security

/// The app uses the login Keychain. Offline tests inject isolated storage.
struct ProviderKeyVault {
    let directory: URL
    let read: (String) throws -> String?
    let write: (String, String?) throws -> Void

    func load(_ provider: ModelProviderKind) throws -> String? {
        guard provider != .offlineRehearsal else { return nil }
        let file = APIKeyStore.fileURL(for: provider, directory: directory)
        if let current = try read(provider.rawValue) {
            // Retry cleanup after interrupted migration. Never erase a conflicting legacy copy.
            if APIKeyStore.load(from: file) == current { try FileManager.default.removeItem(at: file) }
            return current
        }
        guard let old = APIKeyStore.load(from: file) else { return nil }
        try save(old, for: provider)
        return old
    }

    func save(_ value: String?, for provider: ModelProviderKind) throws {
        guard provider != .offlineRehearsal else { return }
        let file = APIKeyStore.fileURL(for: provider, directory: directory)
        let exists = FileManager.default.fileExists(atPath: file.path)
        // Deleting in this order prevents an old file from restoring a removed key.
        if exists && value == nil { try FileManager.default.removeItem(at: file) }
        try write(provider.rawValue, value)
        guard try read(provider.rawValue) == value else { throw CocoaError(.fileWriteUnknown) }
        if exists && value != nil { try FileManager.default.removeItem(at: file) }
    }

    static let login = ProviderKeyVault(directory: APIKeyStore.directoryURL, read: { account in
        var request = query(account)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let bytes = result as? Data, let key = String(data: bytes, encoding: .utf8), !key.isEmpty
        else { throw CocoaError(.fileReadCorruptFile) }
        return key
    }, write: { account, value in
        let request = query(account)
        guard let value else {
            let status = SecItemDelete(request as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let data = [kSecValueData: Data(value.utf8)]
        let status = SecItemUpdate(request as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(request.merging(data) { _, new in new } as CFDictionary, nil))
        } else {
            try check(status)
        }
    })

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "ComputahLive.provider", kSecAttrAccount: account]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

public enum APIKeyStore {
    public static var directoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ComputahLive")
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
    static func load(from url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        restrict(url)
        guard let key = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func load(for provider: ModelProviderKind = .openAIResponses) -> String? {
        try? ProviderKeyVault.login.load(provider)
    }

    @discardableResult public static func save(_ key: String, for provider: ModelProviderKind) -> Bool {
        guard provider != .offlineRehearsal else { return false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try ProviderKeyVault.login.save(trimmed.isEmpty ? nil : trimmed, for: provider)
            return true
        } catch { return false }
    }

    /// Posted in-process after a key or provider connection changes.
    /// `object` is the key string (empty for keyless local servers); `userInfo` optionally carries
    /// `"provider"` (`ModelProviderKind.rawValue`), `"modelID"`, and `"endpointURL"`.
    public static let didChange = Notification.Name("ComputahLive.apiKeyDidChange")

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

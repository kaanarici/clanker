import Foundation

/// Keeps the OpenAI API key in a file only this user can read (0600, in a 0700 folder), so the app starts
/// live without launch arguments and without Keychain prompts after every rebuild.
public enum APIKeyStore {
    public static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ComputahLive/openai-api-key")
    }

    /// The saved key. A file others could read is narrowed back to 0600 first.
    public static func load(from url: URL = fileURL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        restrict(url)
        guard let key = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Posted in-process after a new key is saved; `object` is the key. The app applies it live.
    public static let didChange = Notification.Name("ComputahLive.apiKeyDidChange")

    public static func save(_ key: String, to url: URL = fileURL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: url.path, contents: Data(key.utf8),
                                       attributes: [.posixPermissions: 0o600])
        restrict(url)
    }

    private static func restrict(_ url: URL) {
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        if perms & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

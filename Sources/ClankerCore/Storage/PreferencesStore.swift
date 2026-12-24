import Foundation

/// Saves `CompanionPreferences` as JSON next to spend.json and reads it back at launch.
/// Fields missing from an older file keep their defaults; fields this version doesn't know are ignored.
public enum PreferencesStore {
    public static var fileURL: URL { UserFiles.folder.appendingPathComponent("preferences.json") }

    public static func load(from url: URL = fileURL) -> CompanionPreferences? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defaults = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(CompanionPreferences())) as? [String: Any]
        else { return nil }
        let merged = overlay(saved, on: defaults)
        // A value this version doesn't know costs only itself, never the settings beside it.
        let readable = { merged.reduce(into: defaults) { good, setting in
            let next = good.merging([setting.key: setting.value]) { $1 }
            if decode(next) != nil { good = next }
        } }
        guard var prefs = decode(merged) ?? decode(readable()) else { return nil }
        prefs.migrateVoiceBackend()
        // Read-only is a per-launch choice (--read-only), never carried over.
        prefs.readOnlyGuidanceOnly = false
        prefs.excludedApplicationIDs = []
        return prefs
    }

    private static func decode(_ settings: [String: Any]) -> CompanionPreferences? {
        try? JSONDecoder().decode(CompanionPreferences.self, from: JSONSerialization.data(withJSONObject: settings))
    }

    public static func save(_ prefs: CompanionPreferences, to url: URL = fileURL) {
        var saved = prefs
        saved.sharedApplicationID = nil
        saved.excludedApplicationIDs = []
        saved.readOnlyGuidanceOnly = false
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
    }

    /// `saved` laid over `defaults`, key by key and into nested objects; keys `defaults` lacks are dropped.
    static func overlay(_ saved: [String: Any], on defaults: [String: Any]) -> [String: Any] {
        var out = defaults
        for (key, base) in defaults {
            guard let value = saved[key] else { continue }
            if let nestedBase = base as? [String: Any], let nested = value as? [String: Any] {
                out[key] = overlay(nested, on: nestedBase)
            } else if jsonKind(value) == jsonKind(base) {
                out[key] = value
            }
        }
        return out
    }

    private static func jsonKind(_ v: Any) -> Int {
        switch v {
        case is String: return 0
        case is NSNumber: return 1
        case is [Any]: return 2
        case is [String: Any]: return 3
        default: return 4
        }
    }
}

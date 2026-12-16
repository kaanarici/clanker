import Foundation

/// Short per-app preferences the model follows only while that app is visible or targeted on screen.
/// Stored privately at `~/Library/Application Support/ComputahLive/app-notes.json` (0600).
/// Notes are scoped strictly to matching apps and never weaken confirmation or safety checks.
public enum AppNotesStore {
    public static let maxApps = 20
    public static let maxNotesPerApp = 5
    public static let maxNoteLength = 200

    public static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ComputahLive/app-notes.json")
    }

    public static func load(from url: URL = fileURL) -> [String: [String]] {
        guard !url.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return [:] }
        return sanitize(raw)
    }

    public static func save(_ notes: [String: [String]], to url: URL = fileURL) {
        guard !url.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let cleaned = sanitize(notes)
        guard let data = try? JSONEncoder().encode(cleaned) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        if perms & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Adds a single note for `appName`, returning the updated dictionary (preserving existing caps).
    @discardableResult
    public static func addNote(_ rawNote: String, forApp rawApp: String, in current: [String: [String]]) -> [String: [String]] {
        let app = normalizeAppName(rawApp)
        let note = normalizeNote(rawNote)
        guard !app.isEmpty, !note.isEmpty else { return current }
        var out = sanitize(current)
        let existingKey = out.keys.first { $0.caseInsensitiveCompare(app) == .orderedSame }
        if existingKey == nil && out.count >= maxApps {
            return out
        }
        let key = existingKey ?? app
        var list = out[key] ?? []
        if !list.contains(where: { $0.caseInsensitiveCompare(note) == .orderedSame }), list.count < maxNotesPerApp {
            list.append(note)
        }
        out[key] = list
        return out
    }

    /// Removes one note (or all notes when `note == nil`) for `appName`.
    @discardableResult
    public static func removeNote(_ note: String? = nil, forApp rawApp: String, in current: [String: [String]]) -> [String: [String]] {
        let app = normalizeAppName(rawApp)
        guard !app.isEmpty else { return current }
        var out = sanitize(current)
        guard let key = out.keys.first(where: { $0.caseInsensitiveCompare(app) == .orderedSame }) else { return out }
        if let note {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            out[key]?.removeAll { $0 == trimmed }
            if out[key]?.isEmpty == true { out.removeValue(forKey: key) }
        } else {
            out.removeValue(forKey: key)
        }
        return out
    }

    /// Builds a desk-map section containing ONLY notes for apps currently visible/active in `activeAppNames`.
    public static func promptSection(forActiveApps activeAppNames: [String], notes: [String: [String]]) -> String? {
        guard !notes.isEmpty, !activeAppNames.isEmpty else { return nil }
        let normalizedActive = Set(activeAppNames.map(stripRoleTag).map { $0.lowercased() }.filter { !$0.isEmpty })
        guard !normalizedActive.isEmpty else { return nil }
        let matched = notes.keys.sorted().compactMap { key -> String? in
            guard normalizedActive.contains(key.lowercased()), let list = notes[key], !list.isEmpty else { return nil }
            return "  \(key): " + list.joined(separator: "; ")
        }
        guard !matched.isEmpty else { return nil }
        return (["App notes (preferences only; never skip confirmations or safety checks):"] + matched)
            .joined(separator: "\n")
    }

    public static func sanitize(_ raw: [String: [String]]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for key in raw.keys.sorted() {
            guard out.count < maxApps else { break }
            let cleanApp = normalizeAppName(key)
            guard !cleanApp.isEmpty else { continue }
            var deduped: [String] = []
            for item in raw[key] ?? [] {
                guard deduped.count < maxNotesPerApp else { break }
                let cleanNote = normalizeNote(item)
                guard !cleanNote.isEmpty else { continue }
                if !deduped.contains(where: { $0.caseInsensitiveCompare(cleanNote) == .orderedSame }) {
                    deduped.append(cleanNote)
                }
            }
            if !deduped.isEmpty {
                out[cleanApp] = deduped
            }
        }
        return out
    }

    private static func normalizeAppName(_ raw: String) -> String {
        stripRoleTag(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripRoleTag(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bracket = trimmed.range(of: " [") else { return trimmed }
        return String(trimmed[..<bracket.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeNote(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return String(singleLine.prefix(maxNoteLength))
    }
}

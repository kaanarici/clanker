import AppKit
import Foundation

/// Which app a name means: “the browser”, “chrome”, “Aside”.
extension AppLaunch {
    /// High-level category for a macOS app so the agent recognizes custom browsers (Aside, Dia, Arc,
    /// Helium, etc.), editors, terminals, chat, mail, music, and notes without guessing Safari.
    public enum AppRole: String, Equatable, Sendable {
        case browser
        case editor
        case terminal
        case chat
        case mail
        case music
        case notes
    }

    private static let linkRouterBundleTokens = ["openin", "choosy", "velja", "finicky", "browserosaurus", "bumpr"]

    /// Pure classifier from bundle metadata so unit tests can verify every app type deterministically.
    public static func classifyAppRole(
        bundleID: String?,
        name: String?,
        category: String?,
        urlSchemes: [String]
    ) -> AppRole? {
        let bid = (bundleID ?? "").lowercased()
        let nm = (name ?? "").lowercased()
        let cat = (category ?? "").lowercased()
        let schemes = Set(urlSchemes.map { $0.lowercased() })

        if linkRouterBundleTokens.contains(where: { bid.contains($0) || nm.contains($0) }) {
            return nil
        }
        let terminalTokens = ["terminal", "iterm", "ghostty", "warp", "kitty", "alacritty", "wezterm", "hyper", "rio"]
        if terminalTokens.contains(where: { bid.contains($0) || nm == $0 }) {
            return .terminal
        }
        let editorTokens = ["xcode", "vscode", "visual studio code", "cursor", "zed", "t3code", "jetbrains", "sublime", "nova", "windsurf", "antigravity", "emacs", "neovim", "macvim"]
        if cat.contains("developer-tools") || editorTokens.contains(where: { bid.contains($0) || nm.contains($0) }) {
            return .editor
        }
        let browserTokens = ["browser", "safari", "chrome", "chromium", "firefox", "arc", "dia", "helium", "brave", "zen", "orion", "vivaldi", "msedge", "edge", "opera", "sigmaos", "kagi", "waterfox", "floorp"]
        let handlesWeb = schemes.contains("https") || schemes.contains("http")
        if handlesWeb || browserTokens.contains(where: { bid.contains($0) || nm.contains($0) }) {
            return .browser
        }
        let mailTokens = ["apple.mail", "spark", "superhuman", "mimestream", "airmail", "thunderbird", "canarymail", "fastmail", "hey.com"]
        if schemes.contains("mailto") || mailTokens.contains(where: { bid.contains($0) || nm == "mail" }) {
            return .mail
        }
        let chatTokens = ["mobilesms", "messages", "slack", "discord", "telegram", "whatsapp", "signal", "teams", "zoom", "chatgpt", "beeper", "texts"]
        if chatTokens.contains(where: { bid.contains($0) || nm == $0 || nm.contains("chatgpt") }) {
            return .chat
        }
        let musicTokens = ["spotify", "apple.music", "tidal", "soundcloud", "vlc", "iina", "pocketcasts", "podcasts"]
        if cat.contains("music") || musicTokens.contains(where: { bid.contains($0) || nm == $0 }) {
            return .music
        }
        let notesTokens = ["apple.notes", "obsidian", "notion", "craft", "bear", "logseq", "roam", "ulysses", "iawriter", "typora"]
        if notesTokens.contains(where: { bid.contains($0) || nm == "notes" || nm == $0 }) {
            return .notes
        }
        return nil
    }

    /// Bundle identifier of macOS's default HTTP(S) browser, skipping URL-router helpers like OpenIn.
    public static func defaultBrowserBundleID() -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!),
              let bundle = Bundle(url: url),
              let bid = bundle.bundleIdentifier else { return nil }
        let lower = bid.lowercased()
        if linkRouterBundleTokens.contains(where: { lower.contains($0) }) { return nil }
        return bid
    }

    /// Classifies a running `NSRunningApplication` using its bundle metadata.
    public static func role(for app: NSRunningApplication) -> AppRole? {
        let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary }
        let category = info?["LSApplicationCategoryType"] as? String
        let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        return classifyAppRole(
            bundleID: app.bundleIdentifier,
            name: app.localizedName,
            category: category,
            urlSchemes: schemes
        )
    }

    /// Formats a running app name with its role tag for the desk map (e.g. `Aside [browser]`).
    public static func annotatedAppName(for app: NSRunningApplication, defaultBrowserID: String?) -> String? {
        guard let name = app.localizedName, !name.isEmpty else { return nil }
        guard let role = role(for: app) else { return name }
        if role == .browser, let defaultBrowserID, app.bundleIdentifier == defaultBrowserID {
            return "\(name) [default browser]"
        }
        return "\(name) [\(role.rawValue)]"
    }

    /// Maps generic user/model app nouns ("browser", "my browser", "terminal", "music") to a role.
    public static func roleQuery(from raw: String) -> AppRole? {
        let q = raw.lowercased()
            .replacingOccurrences(of: "my ", with: "")
            .replacingOccurrences(of: "the ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch q {
        case "browser", "web browser", "web", "internet": return .browser
        case "terminal", "shell", "console": return .terminal
        case "editor", "code editor", "ide": return .editor
        case "mail", "email", "inbox": return .mail
        case "music", "player", "music player": return .music
        case "notes", "note app": return .notes
        case "chat", "messenger": return .chat
        default: return nil
        }
    }

    /// Lightweight snapshot of a running or installed app used for deterministic name/alias/role resolution.
    struct AppCandidate: Equatable, Sendable {
        let pid: UInt32?
        let localizedName: String
        let bundleDisplayName: String?
        let bundleName: String?
        let bundleFilename: String?
        let bundleIdentifier: String?
        let bundleURL: URL?
        let role: AppRole?
        let isDefaultBrowser: Bool

        var searchableNames: [String] {
            var seen = Set<String>()
            var out: [String] = []
            for raw in [localizedName, bundleDisplayName, bundleName, bundleFilename] {
                guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
                let lower = value.lowercased()
                if seen.insert(lower).inserted { out.append(lower) }
            }
            return out
        }

        var displayLabel: String {
            let trimmed = localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return bundleDisplayName ?? bundleName ?? bundleFilename ?? bundleIdentifier ?? "Unknown"
        }
    }
}

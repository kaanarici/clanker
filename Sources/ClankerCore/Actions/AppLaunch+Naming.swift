import AppKit
import Foundation

/// Which app a name means: “the browser”, “chrome”, “Aside”.
extension AppLaunch {
    /// What an app is for, so the agent knows any browser, editor or terminal and does not guess Safari.
    enum AppRole: String, Sendable {
        case browser, editor, terminal, chat, mail, music, notes
    }

    /// Apps that only pass a link on to a browser.
    private static let linkRouters = ["openin", "choosy", "velja", "finicky", "browserosaurus", "bumpr"]

    static func classifyAppRole(bundleID: String?, name: String?, category: String?, urlSchemes: [String]) -> AppRole? {
        let id = (bundleID ?? "").lowercased(), name = (name ?? "").lowercased(), category = (category ?? "").lowercased()
        let schemes = Set(urlSchemes.map { $0.lowercased() })
        func idHas(_ words: [String]) -> Bool { words.contains { id.contains($0) } }
        func isCalled(_ words: [String]) -> Bool { idHas(words) || words.contains(name) }
        func mentions(_ words: [String]) -> Bool { idHas(words) || words.contains { name.contains($0) } }

        if mentions(linkRouters) { return nil }
        if isCalled(["terminal", "iterm", "ghostty", "warp", "kitty", "alacritty", "wezterm", "hyper", "rio"]) { return .terminal }
        if category.contains("developer-tools") || mentions(["xcode", "vscode", "visual studio code", "cursor", "zed", "t3code", "jetbrains", "sublime", "nova", "windsurf", "antigravity", "emacs", "neovim", "macvim"]) { return .editor }
        if !schemes.isDisjoint(with: ["http", "https"]) || mentions(["browser", "safari", "chrome", "chromium", "firefox", "arc", "dia", "helium", "brave", "zen", "orion", "vivaldi", "msedge", "edge", "opera", "sigmaos", "kagi", "waterfox", "floorp"]) { return .browser }
        if schemes.contains("mailto") || name == "mail" || idHas(["apple.mail", "spark", "superhuman", "mimestream", "airmail", "thunderbird", "canarymail", "fastmail", "hey.com"]) { return .mail }
        if name.contains("chatgpt") || isCalled(["mobilesms", "messages", "slack", "discord", "telegram", "whatsapp", "signal", "teams", "zoom", "chatgpt", "beeper", "texts"]) { return .chat }
        if category.contains("music") || isCalled(["spotify", "apple.music", "tidal", "soundcloud", "vlc", "iina", "pocketcasts", "podcasts"]) { return .music }
        if name == "notes" || isCalled(["apple.notes", "obsidian", "notion", "craft", "bear", "logseq", "roam", "ulysses", "iawriter", "typora"]) { return .notes }
        return nil
    }

    private static let cacheLock = NSLock()
    private static var bundleRoleCache: [URL: AppRole?] = [:]
    private static var cachedDefaultBrowser: (bundleID: String?, atNS: UInt64)?
    private static let defaultBrowserTTLNS: UInt64 = 10_000_000_000

    /// Bundle identifier of macOS's default browser, unless that is a link router.
    static func defaultBrowserBundleID() -> String? {
        let now = LiveClock.monotonicNanoseconds()
        if let cached = cacheLock.withLock({ cachedDefaultBrowser }),
           now >= cached.atNS, now - cached.atNS < defaultBrowserTTLNS {
            return cached.bundleID
        }
        let url = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        let id = url.flatMap(Bundle.init(url:))?.bundleIdentifier
        let resolved = id.flatMap { linkRouters.contains(where: $0.lowercased().contains) ? nil : $0 }
        cacheLock.withLock { cachedDefaultBrowser = (resolved, now) }
        return resolved
    }

    private static func role(bundleID: String?, name: String?, info: [String: Any]?) -> AppRole? {
        let types = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        return classifyAppRole(bundleID: bundleID, name: name, category: info?["LSApplicationCategoryType"] as? String,
                               urlSchemes: types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
    }

    private static func cachedRole(for bundleURL: URL?, bundleID: String?, name: String?) -> AppRole? {
        if let key = bundleURL?.standardizedFileURL {
            if let hit = cacheLock.withLock({ bundleRoleCache[key] }) { return hit }
            let info = Bundle(url: key)?.infoDictionary
            let computed = role(bundleID: bundleID, name: name, info: info)
            cacheLock.withLock {
                if bundleRoleCache.count > 256 { bundleRoleCache.removeAll() }
                bundleRoleCache[key] = computed
            }
            return computed
        }
        return role(bundleID: bundleID, name: name, info: nil)
    }

    /// A running app's name with what it is for, as the desk map says it: `Aside [browser]`.
    static func annotatedAppName(for app: NSRunningApplication, defaultBrowserID: String?) -> String? {
        guard let name = app.localizedName, !name.isEmpty else { return nil }
        guard let role = cachedRole(for: app.bundleURL, bundleID: app.bundleIdentifier, name: name) else { return name }
        let isDefault = role == .browser && defaultBrowserID != nil && app.bundleIdentifier == defaultBrowserID
        return "\(name) [\(isDefault ? "default browser" : role.rawValue)]"
    }

    /// The role a general word like “my browser” asks for.
    static func roleQuery(from raw: String) -> AppRole? {
        let word = raw.lowercased().replacingOccurrences(of: "my ", with: "").replacingOccurrences(of: "the ", with: "")
        switch word.trimmingCharacters(in: .whitespacesAndNewlines) {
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

    /// An app that runs or is installed, by every name it has.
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
            [localizedName, bundleDisplayName, bundleName, bundleFilename].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        }

        var displayLabel: String {
            let trimmed = localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return bundleDisplayName ?? bundleName ?? bundleFilename ?? bundleIdentifier ?? "Unknown"
        }
    }

    enum AppResolution: Equatable, Sendable {
        case running(AppCandidate)
        case installed(AppCandidate)
        case ambiguous([String])
        case notFound
    }

    /// The whole name or bundle id comes first, so an installed “Mail” beats a running “Mailbox”. Then what the app is
    /// for, then how a name begins, then a word in it. `installed` is only read when no running app has the whole name.
    static func resolveApp(query raw: String, running: [AppCandidate], installed: @autoclosure () -> [AppCandidate]) -> AppResolution {
        let query = normalizeAppQuery(raw)
        guard !query.isEmpty else { return .notFound }
        func words(_ s: String) -> [Substring] { s.split { !$0.isLetter && !$0.isNumber } }
        let asked = words(query)

        func whole(_ app: AppCandidate) -> Bool { app.searchableNames.contains(query) || app.bundleIdentifier?.lowercased() == query }
        func beginning(_ app: AppCandidate) -> Bool { app.searchableNames.contains { $0.hasPrefix(query) } }
        func word(_ app: AppCandidate) -> Bool {
            query.count >= 3 && !asked.isEmpty && app.searchableNames.contains { words($0).contains(asked) }
        }
        func only(_ apps: [AppCandidate], _ found: (AppCandidate) -> AppResolution, _ matches: (AppCandidate) -> Bool) -> AppResolution? {
            var seen = Set<String>()
            let hits = apps.filter(matches).filter { seen.insert(($0.bundleIdentifier ?? $0.displayLabel).lowercased()).inserted }
            return hits.count > 1 ? .ambiguous(hits.map(\.displayLabel).sorted()) : hits.first.map(found)
        }
        func forRole(_ role: AppRole, _ apps: [AppCandidate]) -> AppCandidate? {
            let hits = apps.filter { $0.role == role }
            guard role == .browser else { return hits.first }
            return hits.first(where: \.isDefaultBrowser) ?? hits.first { $0.bundleIdentifier?.lowercased() != "com.apple.safari" } ?? hits.first
        }

        if let hit = only(running, AppResolution.running, whole) { return hit }
        let installed = installed()
        if let hit = only(installed, AppResolution.installed, whole) { return hit }
        if let role = roleQuery(from: query) {
            if let hit = forRole(role, running) { return .running(hit) }
            if let hit = forRole(role, installed) { return .installed(hit) }
        }
        return only(running, AppResolution.running, beginning) ?? only(running, AppResolution.running, word)
            ?? only(installed, AppResolution.installed, beginning) ?? only(installed, AppResolution.installed, word) ?? .notFound
    }

    private static func normalizeAppQuery(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ".!?".contains(last) { s.removeLast() }
        if s.hasSuffix(".app") { s.removeLast(4) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension AppLaunch.AppCandidate {
    init(app: NSRunningApplication, defaultBrowserID: String?) {
        self.init(bundleURL: app.bundleURL, bundleIdentifier: app.bundleIdentifier, localizedName: app.localizedName,
                  pid: app.pid, defaultBrowserID: defaultBrowserID)
    }

    init(bundleURL: URL?, bundleIdentifier: String?, localizedName: String?, pid: UInt32?, defaultBrowserID: String?) {
        self.init(bundleURL.flatMap(Bundle.init(url:)), url: bundleURL, id: bundleIdentifier, name: localizedName, pid: pid,
                  defaultBrowserID: defaultBrowserID)
    }

    init(bundle: Bundle, url: URL, defaultBrowserID: String?) {
        self.init(bundle, url: url, id: bundle.bundleIdentifier, name: nil, pid: nil, defaultBrowserID: defaultBrowserID)
    }

    private init(_ bundle: Bundle?, url: URL?, id: String?, name: String?, pid: UInt32?, defaultBrowserID: String?) {
        func text(_ key: String) -> String? { bundle?.localizedInfoDictionary?[key] as? String ?? bundle?.infoDictionary?[key] as? String }
        let display = text("CFBundleDisplayName"), short = text("CFBundleName"), file = url?.deletingPathExtension().lastPathComponent
        let name = name ?? display ?? short ?? file
        self.init(pid: pid, localizedName: name ?? "", bundleDisplayName: display, bundleName: short, bundleFilename: file,
                  bundleIdentifier: id, bundleURL: url, role: AppLaunch.role(bundleID: id, name: name, info: bundle?.infoDictionary),
                  isDefaultBrowser: id != nil && id == defaultBrowserID)
    }
}

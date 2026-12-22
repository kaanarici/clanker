import AppKit
import ApplicationServices
import Foundation

/// Launch-time setup shared by the app and the developer probes: the API key, flags, and the live controller.
public enum AppLaunch {
    /// Key from --api-key-file (saved to the private key file), then OPENAI_API_KEY, then the private key file.
    public static func resolveAPIKey(_ args: [String]) -> String? {
        resolveAPIKey(args, for: .openAIResponses)
    }

    /// Key for `provider`: --api-key-file (OpenAI only), then provider env var, then the private key file.
    public static func resolveAPIKey(_ args: [String], for provider: ModelProviderKind) -> String? {
        if provider == .openAIResponses, let i = args.firstIndex(of: "--api-key-file"), i + 1 < args.count,
           let fileKey = try? String(contentsOfFile: args[i + 1], encoding: .utf8) {
            let key = fileKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, APIKeyStore.save(key, for: provider) else { return nil }
            return key
        }
        let env = ProcessInfo.processInfo.environment
        if let envName = provider.envVarName, let value = env[envName]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        if provider == .gemini, let value = env["GOOGLE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        return APIKeyStore.load(for: provider)
    }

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

    /// Picks the best running app for a generic role query (preferring the default browser or a
    /// third-party browser like Aside/Arc/Chrome over fallback Safari when both are running).
    public static func pickRunningApp(
        for role: AppRole,
        from apps: [NSRunningApplication],
        defaultBrowserID: String?
    ) -> NSRunningApplication? {
        let matching = apps.filter { self.role(for: $0) == role }
        guard !matching.isEmpty else { return nil }
        if role == .browser {
            if let defID = defaultBrowserID, let def = matching.first(where: { $0.bundleIdentifier == defID }) {
                return def
            }
            if let nonSafari = matching.first(where: { $0.bundleIdentifier?.lowercased() != "com.apple.safari" }) {
                return nonSafari
            }
        }
        return matching.first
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

    enum AppResolution: Equatable, Sendable {
        case running(AppCandidate)
        case installed(AppCandidate)
        case ambiguous([String])
        case notFound
    }

    enum LaunchFailure: Equatable, Sendable {
        case notFound
        case ambiguous([String])
        case launchFailed(String)
    }

    @MainActor private static var recentLaunchFailure: (query: String, failure: LaunchFailure, atNS: UInt64)?

    @MainActor static func consumeRecentLaunchFailure(for rawQuery: String) -> LaunchFailure? {
        let key = normalizeAppQuery(rawQuery)
        defer { recentLaunchFailure = nil }
        guard let recent = recentLaunchFailure,
              recent.query == key,
              LiveClock.elapsedMilliseconds(since: recent.atNS) < 5_000 else {
            return nil
        }
        return recent.failure
    }

    static func normalizeAppQuery(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ".!?".contains(last) { s.removeLast() }
        if s.hasSuffix(".app") { s.removeLast(4) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves a user/model app query across localized names, bundle display/short names, filenames,
    /// bundle IDs, generic roles, prefixes, and unique word tokens.
    static func resolveApp(
        query raw: String,
        running: [AppCandidate],
        installed: [AppCandidate]
    ) -> AppResolution {
        let query = normalizeAppQuery(raw)
        guard !query.isEmpty else { return .notFound }

        func uniqueOrAmbiguous(_ list: [AppCandidate], isRunning: Bool) -> AppResolution? {
            guard !list.isEmpty else { return nil }
            var dedup: [AppCandidate] = []
            var seenKeys = Set<String>()
            for c in list {
                let key = (c.bundleIdentifier?.lowercased() ?? c.displayLabel.lowercased())
                if seenKeys.insert(key).inserted { dedup.append(c) }
            }
            if dedup.count == 1 {
                return isRunning ? .running(dedup[0]) : .installed(dedup[0])
            }
            return .ambiguous(dedup.map(\.displayLabel).sorted())
        }

        func exactMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            pool.filter { c in
                c.searchableNames.contains(query) || c.bundleIdentifier?.lowercased() == query
            }
        }

        func prefixMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            pool.filter { c in c.searchableNames.contains { $0.hasPrefix(query) } }
        }

        func wordMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            guard query.count >= 3 else { return [] }
            let queryTokens = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard !queryTokens.isEmpty else { return [] }
            return pool.filter { c in
                c.searchableNames.contains { candidateName in
                    let tokens = candidateName.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
                    guard tokens.count >= queryTokens.count else { return false }
                    if queryTokens.count == 1 {
                        return tokens.contains(queryTokens[0])
                    }
                    for start in 0...(tokens.count - queryTokens.count) {
                        if Array(tokens[start..<(start + queryTokens.count)]) == queryTokens {
                            return true
                        }
                    }
                    return false
                }
            }
        }

        func pickRole(_ role: AppRole, in pool: [AppCandidate]) -> AppCandidate? {
            let matching = pool.filter { $0.role == role }
            guard !matching.isEmpty else { return nil }
            if role == .browser {
                if let def = matching.first(where: \.isDefaultBrowser) { return def }
                if let nonSafari = matching.first(where: { $0.bundleIdentifier?.lowercased() != "com.apple.safari" }) {
                    return nonSafari
                }
            }
            return matching.first
        }

        // 1. Exact match on running apps.
        if let res = uniqueOrAmbiguous(exactMatches(in: running), isRunning: true) { return res }
        // 2. Exact match on installed apps (beats fuzzy prefix matches on unrelated running apps).
        if let res = uniqueOrAmbiguous(exactMatches(in: installed), isRunning: false) { return res }
        // 3. Generic role query ("my browser", "terminal", etc.) — running first, then installed.
        if let role = roleQuery(from: query) {
            if let hit = pickRole(role, in: running) { return .running(hit) }
            if let hit = pickRole(role, in: installed) { return .installed(hit) }
        }
        // 4. Prefix then word-token match on running apps.
        if let res = uniqueOrAmbiguous(prefixMatches(in: running), isRunning: true) { return res }
        if let res = uniqueOrAmbiguous(wordMatches(in: running), isRunning: true) { return res }
        // 5. Prefix then word-token match on installed apps.
        if let res = uniqueOrAmbiguous(prefixMatches(in: installed), isRunning: false) { return res }
        if let res = uniqueOrAmbiguous(wordMatches(in: installed), isRunning: false) { return res }
        return .notFound
    }

    /// Standard visible window predicate: excludes off-Space/minimized/hidden AppKit backing windows
    /// (e.g. 500×500 `onScreen == false`), transparent strips, and <=90 pt full-screen toolbars.
    static func isStandardOnScreenWindow(
        layer: Int,
        onScreen: Bool,
        alpha: Double,
        width: Double,
        height: Double
    ) -> Bool {
        layer == 0 && onScreen && alpha > 0.01 && width > 90 && height > 90
    }

    /// Pure decision for whether an already-running app needs LaunchServices reopen (`openApplication`)
    /// to switch Spaces, leave/enter full-screen, unminimize, or create a fresh window.
    static func needsBundleReopen(
        hasOnScreenStandardWindow: Bool,
        isActiveAndRaised: Bool
    ) -> Bool {
        !hasOnScreenStandardWindow || !isActiveAndRaised
    }

    /// The running app matching `name` (name, localized/bundle display name, alias, bundle id, or
    /// generic role like "browser"), or the installed one, launched and brought forward.
    @MainActor public static func openOrFindApp(named raw: String) async -> UInt32? {
        let query = normalizeAppQuery(raw)
        recentLaunchFailure = nil
        guard !query.isEmpty else {
            recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
            return nil
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let defaultBrowserID = defaultBrowserBundleID()
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ownPID
        }
        let runningCandidates = regularApps.map { candidate(for: $0, defaultBrowserID: defaultBrowserID) }

        // Fast path: an unambiguous exact match on a running app avoids scanning installed bundles.
        let exactRunning = runningCandidates.filter { c in
            c.searchableNames.contains(query) || c.bundleIdentifier?.lowercased() == query
        }
        var resolution: AppResolution
        let distinctExactRunning = Set(exactRunning.map { $0.bundleIdentifier?.lowercased() ?? $0.displayLabel.lowercased() })
        if distinctExactRunning.count == 1, let only = exactRunning.first {
            resolution = .running(only)
        } else {
            let installedCandidates = installedAppCandidates(defaultBrowserID: defaultBrowserID, rawBundleIDHint: raw)
            resolution = resolveApp(query: raw, running: runningCandidates, installed: installedCandidates)
        }

        switch resolution {
        case .running(let hit):
            guard let pid = hit.pid,
                  let app = regularApps.first(where: { UInt32($0.processIdentifier) == pid && !$0.isTerminated }) else {
                recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
                return nil
            }
            await activateAndSurface(app)
            return UInt32(app.processIdentifier)

        case .installed(let hit):
            guard let url = hit.bundleURL else {
                recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
                return nil
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                let launched = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                return UInt32(launched.processIdentifier)
            } catch {
                recentLaunchFailure = (query, .launchFailed(error.localizedDescription), LiveClock.monotonicNanoseconds())
                return nil
            }

        case .ambiguous(let names):
            recentLaunchFailure = (query, .ambiguous(names), LiveClock.monotonicNanoseconds())
            return nil

        case .notFound:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                if let launched = try? await NSWorkspace.shared.openApplication(at: url, configuration: config) {
                    return UInt32(launched.processIdentifier)
                }
            }
            recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
            return nil
        }
    }

    private static func candidate(for app: NSRunningApplication, defaultBrowserID: String?) -> AppCandidate {
        let bundle = app.bundleURL.flatMap(Bundle.init(url:))
        let info = bundle?.infoDictionary
        let localizedInfo = bundle?.localizedInfoDictionary
        let displayName = (localizedInfo?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleDisplayName"] as? String)
        let bundleName = (localizedInfo?["CFBundleName"] as? String)
            ?? (info?["CFBundleName"] as? String)
        let filename = app.bundleURL?.deletingPathExtension().lastPathComponent
        let bid = app.bundleIdentifier
        let category = info?["LSApplicationCategoryType"] as? String
        let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let appRole = classifyAppRole(
            bundleID: bid,
            name: app.localizedName ?? displayName ?? bundleName ?? filename,
            category: category,
            urlSchemes: schemes
        )
        return AppCandidate(
            pid: UInt32(app.processIdentifier),
            localizedName: app.localizedName ?? displayName ?? bundleName ?? filename ?? "",
            bundleDisplayName: displayName,
            bundleName: bundleName,
            bundleFilename: filename,
            bundleIdentifier: bid,
            bundleURL: app.bundleURL,
            role: appRole,
            isDefaultBrowser: bid != nil && bid == defaultBrowserID
        )
    }

    private static func installedAppCandidates(defaultBrowserID: String?, rawBundleIDHint: String) -> [AppCandidate] {
        let fm = FileManager.default
        let dirs = [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]
        var urls: [URL] = []
        var seenPaths = Set<String>()
        func addURL(_ url: URL) {
            let path = url.standardizedFileURL.path
            if seenPaths.insert(path).inserted { urls.append(url) }
        }
        if let direct = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawBundleIDHint) {
            addURL(direct)
        }
        if let defaultBrowserID, let defURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: defaultBrowserID) {
            addURL(defURL)
        }
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                addURL(URL(fileURLWithPath: dir).appendingPathComponent(item))
            }
        }
        return urls.compactMap { url -> AppCandidate? in
            guard let bundle = Bundle(url: url), bundle.executableURL != nil else { return nil }
            let info = bundle.infoDictionary
            let localizedInfo = bundle.localizedInfoDictionary
            let filename = url.deletingPathExtension().lastPathComponent
            let displayName = (localizedInfo?["CFBundleDisplayName"] as? String)
                ?? (info?["CFBundleDisplayName"] as? String)
            let bundleName = (localizedInfo?["CFBundleName"] as? String)
                ?? (info?["CFBundleName"] as? String)
            let bid = bundle.bundleIdentifier
            let category = info?["LSApplicationCategoryType"] as? String
            let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
            let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
            let appRole = classifyAppRole(
                bundleID: bid,
                name: displayName ?? bundleName ?? filename,
                category: category,
                urlSchemes: schemes
            )
            return AppCandidate(
                pid: nil,
                localizedName: displayName ?? bundleName ?? filename,
                bundleDisplayName: displayName,
                bundleName: bundleName,
                bundleFilename: filename,
                bundleIdentifier: bid,
                bundleURL: url,
                role: appRole,
                isDefaultBrowser: bid != nil && bid == defaultBrowserID
            )
        }
    }

    @MainActor private static func activateAndSurface(_ app: NSRunningApplication) async {
        let pid = UInt32(app.processIdentifier)
        if app.isHidden { app.unhide() }

        func isFrontNow() -> Bool {
            app.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }

        let hadOnScreenWindow = hasOnScreenStandardWindow(pid: pid)
        if hadOnScreenWindow {
            // Fast in-process raise via Accessibility + AppKit activation for same-Space windows.
            raiseAppViaAccessibility(pid: pid)
            let activated = app.activate()
            for attempt in 0..<8 {
                if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) {
                    return
                }
                if attempt == 2 {
                    raiseAppViaAccessibility(pid: pid)
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            let isActiveAndRaised = (activated || isFrontNow()) && isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid)
            if let bundleURL = app.bundleURL,
               needsBundleReopen(hasOnScreenStandardWindow: true, isActiveAndRaised: isActiveAndRaised) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
                if hasOnScreenStandardWindow(pid: pid) {
                    raiseAppViaAccessibility(pid: pid)
                    for _ in 0..<12 {
                        if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) { break }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
            return
        }

        // Off-Space, full-screen, minimized, or windowless: deminiaturize first, then ask LaunchServices
        // to reopen without poisoning frontmost state via app.activate() beforehand.
        unminimizeFirstStandardWindow(pid: pid)
        if let bundleURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
        } else {
            _ = app.activate()
        }

        for _ in 0..<16 {
            if hasOnScreenStandardWindow(pid: pid) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        // App is in front (or activated) but its window stayed off screen (e.g. AppleSpacesSwitchOnActivate=0
        // or macOS dropped the Space swoosh). Actively surface it via its Window menu, then Dock icon.
        if !hasOnScreenStandardWindow(pid: pid) {
            if !isFrontNow() {
                _ = app.activate()
                try? await Task.sleep(for: .milliseconds(50))
            }
            if surfaceOffSpaceWindowViaWindowMenu(pid: pid, preferredTitle: nil) {
                for _ in 0..<24 {
                    if hasOnScreenStandardWindow(pid: pid) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            if !hasOnScreenStandardWindow(pid: pid), pressDockIcon(forPID: pid) {
                for _ in 0..<28 {
                    if hasOnScreenStandardWindow(pid: pid) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }

        if hasOnScreenStandardWindow(pid: pid) {
            raiseAppViaAccessibility(pid: pid)
            for _ in 0..<12 {
                if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Pure selection of which item in an app's `Window` menu represents an off-Space window.
    /// Prefers an exact or truncated ("…") match against `preferredTitles`, falling back to the
    /// first enabled window entry after the last separator (where macOS lists open windows).
    static func pickWindowMenuItemIndex(
        titles: [String],
        preferredTitles: [String],
        enabledFlags: [Bool]
    ) -> Int? {
        let count = min(titles.count, enabledFlags.count)
        let normalizedPrefs = preferredTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let skipNames: Set<String> = [
            "bring all to front", "arrange in front", "minimize", "minimize all", "zoom",
            "fill", "center", "move & resize", "tile window to left of screen", "tile window to right of screen"
        ]

        func matchesPreferred(_ rawTitle: String) -> Bool {
            let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !t.isEmpty, !skipNames.contains(t) else { return false }
            for pref in normalizedPrefs {
                if t == pref || pref.contains(t) || t.contains(pref) { return true }
                // Handle macOS/browser middle or trailing ellipsis truncation ("Prefix…Suffix" or "Prefix…")
                if t.contains("…") {
                    let parts = t.split(separator: "…", omittingEmptySubsequences: true).map(String.init)
                    if !parts.isEmpty && parts.allSatisfy({ pref.contains($0) }) { return true }
                }
            }
            return false
        }

        for i in 0..<count where enabledFlags[i] {
            if matchesPreferred(titles[i]) { return i }
        }
        if let lastSep = (0..<count).last(where: { titles[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            for i in (lastSep + 1)..<count where enabledFlags[i] {
                let t = titles[i].trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !skipNames.contains(t.lowercased()) {
                    return i
                }
            }
        }
        return nil
    }

    /// Surfaces an off-Space or full-screen window of `pid` even when `AppleSpacesSwitchOnActivate == 0`
    /// or macOS left the app frontmost without switching Spaces. Tries the app's `Window` menu first
    /// (targeting `preferredTitle` if given), then falls back to pressing its Dock icon.
    @MainActor static func surfaceOffSpaceWindow(pid: UInt32, preferredTitle: String? = nil) -> Bool {
        if surfaceOffSpaceWindowViaWindowMenu(pid: pid, preferredTitle: preferredTitle) {
            return true
        }
        return pressDockIcon(forPID: pid)
    }

    private static func axCopyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref
    }

    private static func offSpaceStandardWindowTitles(pid: UInt32) -> [String] {
        let onList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let onIDs = Set(onList.compactMap { $0[kCGWindowNumber as String] as? Int })
        let allList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return allList.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int).map({ UInt32($0) == pid }) == true,
                  let num = w[kCGWindowNumber as String] as? Int, !onIDs.contains(num),
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  (b["Width"] ?? 0) > 90, (b["Height"] ?? 0) > 90,
                  let name = w[kCGWindowName as String] as? String, !name.isEmpty else { return nil }
            return name
        }
    }

    @MainActor static func surfaceOffSpaceWindowViaWindowMenu(pid: UInt32, preferredTitle: String?) -> Bool {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.35)
        guard let menuBarRef = axCopyAttr(appAX, kAXMenuBarAttribute),
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID(),
              let barItems = axCopyAttr(menuBarRef as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] else {
            return false
        }
        var preferred: [String] = []
        if let t = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            preferred.append(t)
        }
        preferred.append(contentsOf: offSpaceStandardWindowTitles(pid: pid))

        // Prefer the "Window" menu, falling back to the menu right before "Help" (handles localized UI).
        var orderedMenus: [AXUIElement] = []
        if let winMenu = barItems.first(where: { (axCopyAttr($0, kAXTitleAttribute) as? String ?? "").lowercased() == "window" }) {
            orderedMenus.append(winMenu)
        }
        if barItems.count >= 2 {
            let secondLast = barItems[barItems.count - 2]
            if !orderedMenus.contains(where: { CFEqual($0, secondLast) }) {
                orderedMenus.append(secondLast)
            }
        }
        for barItem in orderedMenus {
            guard let submenus = axCopyAttr(barItem, kAXChildrenAttribute) as? [AXUIElement],
                  let menu = submenus.first,
                  let items = axCopyAttr(menu, kAXChildrenAttribute) as? [AXUIElement], !items.isEmpty else {
                continue
            }
            let titles = items.map { (axCopyAttr($0, kAXTitleAttribute) as? String) ?? "" }
            let enabledFlags = items.map { (axCopyAttr($0, kAXEnabledAttribute) as? NSNumber)?.boolValue ?? true }
            if let idx = pickWindowMenuItemIndex(titles: titles, preferredTitles: preferred, enabledFlags: enabledFlags) {
                if AXUIElementPerformAction(items[idx], kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    @MainActor static func pressDockIcon(forPID pid: UInt32) -> Bool {
        guard let targetApp = NSRunningApplication(processIdentifier: pid_t(pid)),
              let dock = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) else {
            return false
        }
        let targetURL = targetApp.bundleURL?.standardizedFileURL
        let targetName = targetApp.localizedName ?? ""
        let dockAX = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockAX, 0.35)
        guard let lists = axCopyAttr(dockAX, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        for list in lists {
            guard let items = axCopyAttr(list, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for item in items {
                if let targetURL, let urlRef = axCopyAttr(item, kAXURLAttribute) as? URL,
                   urlRef.standardizedFileURL == targetURL {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
                if !targetName.isEmpty, let title = axCopyAttr(item, kAXTitleAttribute) as? String,
                   title.caseInsensitiveCompare(targetName) == .orderedSame {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    /// Sets AXFrontmost on the application and AXRaise on its focused/main/first standard window.
    private static func raiseAppViaAccessibility(pid: UInt32) {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        _ = AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

        var targetWindow: AXUIElement?
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, attr as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                let win = ref as! AXUIElement
                if !axWindowIsMinimized(win) && axWindowIsStandardSize(win) {
                    targetWindow = win
                    break
                }
            }
        }
        if targetWindow == nil {
            var listRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &listRef) == .success,
               let windows = listRef as? [AXUIElement] {
                targetWindow = windows.first { !axWindowIsMinimized($0) && axWindowIsStandardSize($0) }
            }
        }
        if let win = targetWindow {
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
    }

    /// If the app has a minimized window and no visible standard window, deminiaturizes the first one.
    private static func unminimizeFirstStandardWindow(pid: UInt32) {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        var listRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &listRef) == .success,
              let windows = listRef as? [AXUIElement] else { return }
        if let minimized = windows.first(where: { axWindowIsMinimized($0) }) {
            _ = AXUIElementSetAttributeValue(minimized, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    private static func axWindowIsMinimized(_ win: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &ref) == .success,
              let num = ref as? NSNumber else { return false }
        return num.boolValue
    }

    private static func axWindowIsStandardSize(_ win: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return true }
        var size = CGSize.zero
        guard AXValueGetValue(val as! AXValue, .cgSize, &size) else { return true }
        return size.width > 90 && size.height > 90
    }

    private static func hasOnScreenStandardWindow(pid: UInt32) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? Int).map({ UInt32($0) == pid }) == true,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let width = b["Width"], let height = b["Height"] else { return false }
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            return isStandardOnScreenWindow(layer: layer, onScreen: onScreen, alpha: alpha, width: width, height: height)
        }
    }

    private static let zOrderPassThroughOwners: Set<String> = [
        "Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center",
        "NotificationCenter", "ControlCenter", "WindowManager", "screencaptureui", "Screenshot"
    ]

    /// True when `pid`'s frontmost standard window sits at the top of WindowServer z-order on its own display
    /// (ignoring system chrome, our own process, and windows on other displays).
    static func isTopmostStandardWindowOnOwnDisplay(pid: UInt32) -> Bool {
        let ownPID = UInt32(ProcessInfo.processInfo.processIdentifier)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var standardWindows: [(pid: UInt32, rect: CGRect)] = []
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? Int,
                  UInt32(owner) != ownPID,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"] else { continue }
            let ownerName = w[kCGWindowOwnerName as String] as? String ?? ""
            if zOrderPassThroughOwners.contains(ownerName) { continue }
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard isStandardOnScreenWindow(layer: layer, onScreen: onScreen, alpha: alpha, width: width, height: height) else { continue }
            standardWindows.append((UInt32(owner), CGRect(x: x, y: y, width: width, height: height)))
        }
        guard let target = standardWindows.first(where: { $0.pid == pid }) else { return false }
        let targetCenter = CGPoint(x: target.rect.midX, y: target.rect.midY)
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        var displayBounds = target.rect
        if CGGetActiveDisplayList(16, &displayIDs, &count) == .success {
            for i in 0..<Int(count) {
                let bounds = CGDisplayBounds(displayIDs[i])
                if bounds.contains(targetCenter) {
                    displayBounds = bounds
                    break
                }
            }
        }
        for candidate in standardWindows {
            let center = CGPoint(x: candidate.rect.midX, y: candidate.rect.midY)
            if displayBounds.contains(center) || candidate.rect.intersects(target.rect) {
                return candidate.pid == pid
            }
        }
        return false
    }

    @MainActor public static func makeController(_ prefs: CompanionPreferences, key: String?, openAIKey: String? = nil, budget: LiveBudget? = nil) -> LiveCompanionController {
        let ctrl = LiveCompanionController(
            preferences: prefs,
            runtimeAPIKey: key,
            openAIAPIKey: openAIKey,
            budget: budget ?? LiveBudget(capUSD: prefs.spendCapUSD)
        )
        // Always wire live macOS hooks (launchApp, focus/window queries, pointer, recovery) even when
        // launching before an API key is entered, so adding a key in onboarding produces a full live session.
        ctrl.systemWindowAt = { [weak ctrl] p in
            LiveCompanionController.windowServerTopmost(at: p, ownVisible: Set(ctrl?.agentVisibleOwnWindowNumbers?() ?? []))
        }
        ctrl.systemFocusedPID = LiveCompanionController.accessibilityFocusedPID
        ctrl.systemFrontWindow = LiveCompanionController.windowServerFrontWindow
        ctrl.launchApp = { name in await AppLaunch.openOrFindApp(named: name) }
        ctrl.quitTargets = NamedAppQuit.running
        ctrl.autoRecover = true
        ctrl.preferencesFile = PreferencesStore.fileURL
        ctrl.appNotesFile = AppNotesStore.fileURL
        ctrl.appNotes = AppNotesStore.load()
        ctrl.currentPointer = { CGEvent(source: nil)?.location ?? .zero }
        ctrl.movePointer = { point in
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if prefs.model.allowNetworkTransmission {
            ctrl.startNetworkWatch()
        } else if prefs.model.requiresAPIKey && (key ?? "").isEmpty {
            ctrl.issue = LiveIssue.keyMissing(for: prefs.model.provider)
        } else if prefs.model.provider == .offlineRehearsal && !prefs.useOfflinePractice && (key ?? "").isEmpty {
            ctrl.issue = LiveIssue(.keyMissing)
        }
        return ctrl
    }

    public static let userFlags: Set<String> = ["--voice", "--read-only", "--share-app", "--exclude-app"]

    /// The first argument the app doesn't know, if any. Values of --voice and --api-key-file are skipped,
    /// and the arguments macOS itself adds (-psn_…, -NS… and -Apple… with their values) are allowed.
    public static func unknownOption(_ args: [String]) -> String? {
        if args.filter({ $0 == "--share-app" }).count > 1 { return "--share-app" }
        var i = 1
        while i < args.count {
            let a = args[i]
            if a == "--share-app" || a == "--exclude-app" {
                guard i + 1 < args.count, args[i+1].range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]+$"#, options: .regularExpression) != nil else { return a }
                i += 2
                continue
            }
            if a == "--voice" || a == "--api-key-file" || a.hasPrefix("-NS") || a.hasPrefix("-Apple") {
                guard i + 1 < args.count, !["--share-app", "--exclude-app"].contains(args[i+1]) else { return a }
                i += 2
                continue
            }
            if !["--practice", "--read-only", "--help", "-h"].contains(a) && !a.hasPrefix("-psn_") { return a }
            i += 1
        }
        return nil
    }

    /// A running copy of this app other than `ownPID`: the same bundle id, or, run unbundled, the same executable.
    public static func otherInstance(bundleID: String?, executable: String, ownPID: Int32,
                                     running: [(pid: Int32, bundleID: String?, executable: String?)]) -> Int32? {
        running.first { app in
            app.pid != ownPID && (bundleID != nil ? app.bundleID == bundleID : app.executable == executable)
        }?.pid
    }

    /// Launch preferences: the saved ones (or defaults), then live or practice from the key/provider, then flags.
    public static func parsePreferences(_ args: [String], hasKey: Bool, devFlags: Bool = false,
                                        saved: CompanionPreferences? = nil,
                                        hasOpenAIKey: Bool? = nil) -> CompanionPreferences {
        var prefs = saved ?? CompanionPreferences()
        prefs.sharedApplicationID = prefs.preferredSharedApplicationID
        prefs.excludedApplicationIDs = prefs.preferredExcludedApplicationIDs
        if prefs.sharedApplicationID != nil || !prefs.excludedApplicationIDs.isEmpty { prefs.readOnlyGuidanceOnly = true }
        let savedModel = saved?.model
        prefs.model = CompanionPreferences().model
        if !args.contains("--practice") && !prefs.useOfflinePractice {
            if var savedModel, savedModel.provider != .offlineRehearsal {
                savedModel.allowNetworkTransmission = (hasKey || !savedModel.requiresAPIKey)
                    && !savedModel.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                prefs.model = savedModel
            } else if hasKey {
                prefs.model = .preferredTerraFast
                prefs.model.allowNetworkTransmission = true
            }
        }
        var i = 1
        while i < args.count {
            // The app takes only user flags; model and tuning flags are for the developer probes.
            guard devFlags || Self.userFlags.contains(args[i]) else { i += 1; continue }
            switch args[i] {
            case "--preset" where i + 1 < args.count:
                switch args[i + 1].lowercased() {
                case "terra-fast", "terra":
                    prefs.model = .preferredTerraFast
                case "anthropic", "claude":
                    prefs.model = .defaultAnthropic
                case "gemini":
                    prefs.model = .defaultGemini
                case "openrouter":
                    prefs.model = .defaultOpenRouter
                case "local", "ollama":
                    prefs.model = .defaultLocalCompatible
                case "rehearsal", "offline":
                    prefs.model = .defaultOfflineRehearsal
                default:
                    break
                }
                i += 1
            case "--transcriber" where i + 1 < args.count:
                if let t = TranscriptionBackendKind(rawValue: args[i + 1]) { prefs.transcriptionBackend = t }
                i += 1
            case "--voice" where i + 1 < args.count:
                if let v = VoiceMode(rawValue: args[i + 1]) { prefs.voiceMode = v }
                i += 1
            case "--model" where i + 1 < args.count:
                prefs.model.modelID = args[i + 1]
                i += 1
            case "--reasoning" where i + 1 < args.count:
                if let r = ReasoningEffort(rawValue: args[i + 1]) { prefs.model.reasoningEffort = r }
                i += 1
            case "--speed" where i + 1 < args.count:
                if let s = ModelSpeedTier(rawValue: args[i + 1]) { prefs.model.speedTier = s }
                i += 1
            case "--cursor-speed" where i + 1 < args.count:
                if let c = CursorSpeedPreset(rawValue: args[i + 1]) { prefs.cursorSpeed = c }
                i += 1
            case "--exclude-app" where i + 1 < args.count:
                prefs.excludedApplicationIDs.append(args[i+1])
                prefs.readOnlyGuidanceOnly = true
                i += 1
            case "--share-app" where i + 1 < args.count:
                prefs.sharedApplicationID = args[i+1]
                prefs.readOnlyGuidanceOnly = true
                i += 1
            case "--read-only":
                prefs.readOnlyGuidanceOnly = true
            case "--background":
                prefs.preferForegroundControl = false
            case "--debug":
                prefs.showLatencyHUD = true
            case "--live":
                if prefs.model.provider == .offlineRehearsal { prefs.model = .preferredTerraFast }
                prefs.model.allowNetworkTransmission = true
            default:
                break
            }
            i += 1
        }
        // Native realtime audio is OpenAI-specific; other providers stay in transcribe mode.
        if !prefs.model.provider.supportsNativeAudio {
            prefs.voiceMode = .transcribe
        }
        // Live OpenAI sessions hear the user through GPT-Live-Transcribe by default; other providers
        // default to Apple On-Device transcription unless an OpenAI key is explicitly present and selected.
        let openAIKeyPresent = hasOpenAIKey ?? (prefs.model.provider == .openAIResponses && hasKey)
        if prefs.model.allowNetworkTransmission,
           !(devFlags && args.contains("--transcriber")) {
            if prefs.model.provider == .openAIResponses {
                if saved?.model.provider != .openAIResponses || prefs.transcriptionBackend == .offlineStub {
                    prefs.transcriptionBackend = .gptLiveTranscribe
                }
            } else if (prefs.model.isLocalEndpoint || !openAIKeyPresent) && (prefs.transcriptionBackend == .gptLiveTranscribe || prefs.transcriptionBackend == .offlineStub) {
                prefs.transcriptionBackend = .appleOnDevice
            }
        }
        // Migrate the old 420/900 ms aggressive endpointing defaults to the calmer human-paced values.
        if prefs.endOfSpeechSilenceMS == 420 {
            prefs.endOfSpeechSilenceMS = VoiceActivityMeter.defaultEndSilenceMS
        }
        if prefs.endOfSpeechHoldMS == 900 {
            prefs.endOfSpeechHoldMS = VoiceActivityMeter.defaultHoldSilenceMS
        }
        return prefs
    }
}

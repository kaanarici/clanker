import AppKit
import Foundation

/// Launch-time setup shared by the app and the developer probes: the API key, flags, and the live controller.
public enum AppLaunch {
    /// Key from --api-key-file (saved to the login Keychain), then OPENAI_API_KEY, then the login Keychain.
    public static func resolveAPIKey(_ args: [String]) -> String? {
        resolveAPIKey(args, for: .openAIResponses)
    }

    /// Key for `provider`: --api-key-file (OpenAI only), then provider env var, then the login Keychain.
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

    /// The running app matching `name` (name, bundle id, or generic role like "browser"), or the installed one, launched.
    @MainActor public static func openOrFindApp(named raw: String) async -> UInt32? {
        let name = raw.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let matches: (String?) -> (exact: Bool, prefix: Bool) = { candidate in
            let c = candidate?.lowercased() ?? ""
            return (c == name, !c.isEmpty && c.hasPrefix(name))
        }
        let runningMatch = regular.first(where: { matches($0.localizedName).exact || matches($0.bundleIdentifier).exact })
            ?? regular.first(where: { matches($0.localizedName).prefix })
            ?? roleQuery(from: name).flatMap { pickRunningApp(for: $0, from: regular, defaultBrowserID: defaultBrowserBundleID()) }
        if let app = runningMatch {
            app.unhide()
            app.activate()
            // If the running app has no on-screen window on any Space (all closed), reopening its bundle
            // asks macOS to create a fresh window or switch directly to its Space without a long poll.
            if let bundleURL = app.bundleURL, !hasStandardWindow(pid: UInt32(app.processIdentifier)) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
            }
            return UInt32(app.processIdentifier)
        }
        let fm = FileManager.default
        var url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw)
        if url == nil {
            let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                        fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
            let bundles = dirs.flatMap { dir in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".app") }.map { (dir, $0) } }
            let pick = bundles.first { matches(String($0.1.dropLast(4))).exact } ?? bundles.first { matches(String($0.1.dropLast(4))).prefix }
            url = pick.map { URL(fileURLWithPath: $0.0).appendingPathComponent($0.1) }
        }
        guard let url else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: config)).map { UInt32($0.processIdentifier) }
    }

    private static func hasStandardWindow(pid: UInt32) -> Bool {
        let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            (w[kCGWindowOwnerPID as String] as? Int).map { UInt32($0) == pid } == true
                && (w[kCGWindowLayer as String] as? Int ?? -1) == 0
                && ((w[kCGWindowBounds as String] as? [String: Double])?["Height"] ?? 0) > 60
        }
    }

    @MainActor public static func makeController(_ prefs: CompanionPreferences, key: String?, openAIKey: String? = nil) -> LiveCompanionController {
        let ctrl = LiveCompanionController(
            preferences: prefs,
            runtimeAPIKey: key,
            openAIAPIKey: openAIKey,
            budget: LiveBudget(capUSD: prefs.spendCapUSD)
        )
        // Always wire live macOS hooks (launchApp, focus/window queries, pointer, recovery) even when
        // launching before an API key is entered, so adding a key in onboarding produces a full live session.
        ctrl.systemWindowAt = { [weak ctrl] p in
            LiveCompanionController.windowServerTopmost(at: p, ownVisible: Set(ctrl?.agentVisibleOwnWindowNumbers?() ?? []))
        }
        ctrl.systemFocusedPID = LiveCompanionController.accessibilityFocusedPID
        ctrl.systemFrontWindow = LiveCompanionController.windowServerFrontWindow
        ctrl.launchApp = { name in await AppLaunch.openOrFindApp(named: name) }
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

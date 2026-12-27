import AppKit
import Foundation

/// What the app and the developer probes share at launch: the API key, the flags and the live controller.
extension AppLaunch {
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

    @MainActor public static func makeController(_ prefs: CompanionPreferences, key: String?, openAIKey: String? = nil, budget: LiveBudget? = nil) -> LiveCompanionController {
        let ctrl = LiveCompanionController(
            preferences: prefs,
            runtimeAPIKey: key,
            openAIAPIKey: openAIKey,
            budget: budget ?? LiveBudget(capUSD: prefs.spendCapUSD)
        )
        // Set on the system, this is every question's limit. macOS waits 6 seconds for an app that hangs, each time it is asked.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
        // Always wire live macOS hooks (launchApp, focus/window queries, pointer, recovery) even when
        // launching before an API key is entered, so adding a key in onboarding produces a full live session.
        ctrl.controlAt = { ControlUnderPoint.read(pid: $0, at: $1) }
        ctrl.focusedField = { ControlUnderPoint.focused(pid: $0) }
        ctrl.openMenuItem = { OpenMenuItem.at($0) }
        ctrl.inFilePanel = { ControlUnderPoint.isInFilePanel(pid: $0) }
        ctrl.underKeys = { ControlUnderPoint.underKeys(pid: $0) }
        ctrl.systemWindowAt = { [weak ctrl] p in
            LiveCompanionController.windowServerTopmost(at: p, ownVisible: Set(ctrl?.agentVisibleOwnWindowNumbers?() ?? []))
        }
        ctrl.systemPrompts = LiveCompanionController.windowServerPrompts
        ctrl.systemFocusedPID = LiveCompanionController.accessibilityFocusedPID
        ctrl.systemFrontWindow = LiveCompanionController.windowServerFrontWindow
        ctrl.launchApp = { name in await AppLaunch.openOrFindApp(named: name) }
        ctrl.launchAppResult = { name in await AppLaunch.openOrFindAppResult(named: name) }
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
            if a == "--voice" {
                guard i + 1 < args.count, VoiceMode(rawValue: args[i + 1]) != nil else { return a }
                i += 2
                continue
            }
            if a == "--api-key-file" {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else { return a }
                i += 2
                continue
            }
            if a.hasPrefix("-NS") || a.hasPrefix("-Apple") {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--"), args[i + 1] != "-h" else { return a }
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
            case "--preset" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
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
            case "--transcriber" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                if let t = TranscriptionBackendKind(rawValue: args[i + 1]) { prefs.transcriptionBackend = t }
                i += 1
            case "--voice" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                if let v = VoiceMode(rawValue: args[i + 1]) { prefs.voiceMode = v }
                i += 1
            case "--model" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                prefs.model.modelID = args[i + 1]
                i += 1
            case "--reasoning" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                if let r = ReasoningEffort(rawValue: args[i + 1]) { prefs.model.reasoningEffort = r }
                i += 1
            case "--speed" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                if let s = ModelSpeedTier(rawValue: args[i + 1]) { prefs.model.speedTier = s }
                i += 1
            case "--cursor-speed" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                if let c = CursorSpeedPreset(rawValue: args[i + 1]) { prefs.cursorSpeed = c }
                i += 1
            case "--exclude-app" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                prefs.excludedApplicationIDs.append(args[i+1])
                prefs.readOnlyGuidanceOnly = true
                i += 1
            case "--share-app" where i + 1 < args.count && !args[i + 1].hasPrefix("-"):
                prefs.sharedApplicationID = args[i+1]
                prefs.readOnlyGuidanceOnly = true
                i += 1
            case "--read-only":
                prefs.readOnlyGuidanceOnly = true
            case "--background":
                prefs.preferForegroundControl = false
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

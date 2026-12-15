import AppKit
import Foundation

/// Launch-time setup shared by the app and the developer probes: the API key, flags, and the live controller.
public enum AppLaunch {
    /// Key from --api-key-file (saved to the key file), then OPENAI_API_KEY, then the key file.
    public static func resolveAPIKey(_ args: [String]) -> String? {
        if let i = args.firstIndex(of: "--api-key-file"), i + 1 < args.count,
           let fileKey = try? String(contentsOfFile: args[i + 1], encoding: .utf8) {
            let key = fileKey.trimmingCharacters(in: .whitespacesAndNewlines)
            APIKeyStore.save(key)
            return key
        }
        return ProcessInfo.processInfo.environment["OPENAI_API_KEY"] ?? APIKeyStore.load()
    }

    /// The running app matching `name` (name or bundle id, exact then prefix), or the installed one, launched.
    @MainActor public static func openOrFindApp(named raw: String) async -> UInt32? {
        let name = raw.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let matches: (String?) -> (exact: Bool, prefix: Bool) = { candidate in
            let c = candidate?.lowercased() ?? ""
            return (c == name, !c.isEmpty && c.hasPrefix(name))
        }
        if let app = regular.first(where: { matches($0.localizedName).exact || matches($0.bundleIdentifier).exact })
            ?? regular.first(where: { matches($0.localizedName).prefix }) {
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

    @MainActor public static func makeController(_ prefs: CompanionPreferences, key: String?) -> LiveCompanionController {
        let ctrl = LiveCompanionController(
            preferences: prefs,
            runtimeAPIKey: key,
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
        ctrl.currentPointer = { CGEvent(source: nil)?.location ?? .zero }
        ctrl.movePointer = { point in
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if prefs.model.allowNetworkTransmission {
            ctrl.startNetworkWatch()
        } else if (key ?? "").isEmpty {
            ctrl.issue = LiveIssue(.keyMissing)
        }
        return ctrl
    }

    public static let userFlags: Set<String> = ["--voice", "--read-only"]

    /// The first argument the app doesn't know, if any. Values of --voice and --api-key-file are skipped,
    /// and the arguments macOS itself adds (-psn_…, -NS… and -Apple… with their values) are allowed.
    public static func unknownOption(_ args: [String]) -> String? {
        var i = 1
        while i < args.count {
            let a = args[i]
            if a == "--voice" || a == "--api-key-file" || a.hasPrefix("-NS") || a.hasPrefix("-Apple") { i += 2; continue }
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

    /// Launch preferences: the saved ones (or defaults), then live or practice from the key, then flags.
    public static func parsePreferences(_ args: [String], hasKey: Bool, devFlags: Bool = false,
                                        saved: CompanionPreferences? = nil) -> CompanionPreferences {
        var prefs = saved ?? CompanionPreferences()
        prefs.model = CompanionPreferences().model
        // Live with Terra by default once a key exists; --practice keeps the offline rehearsal.
        if hasKey, !args.contains("--practice") {
            prefs.model = .preferredTerraFast
            prefs.model.allowNetworkTransmission = true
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
        // Live sessions hear the user through GPT-Live-Transcribe by default; practice stays on-device.
        if prefs.model.allowNetworkTransmission,
           saved == nil || prefs.transcriptionBackend == .offlineStub || prefs.transcriptionBackend == .appleOnDevice,
           !(devFlags && args.contains("--transcriber")) {
            prefs.transcriptionBackend = .gptLiveTranscribe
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

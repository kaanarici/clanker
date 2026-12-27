import Foundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Launch flags, recovery and privacy. No network.
final class ProductionTests: XCTestCase {
    func testTheAppTakesOnlyUserFlags() {
        let app = AppLaunch.parsePreferences(["app", "--model", "x", "--reasoning", "high", "--voice", "native", "--read-only"], hasKey: true)
        XCTAssertEqual(app.model.modelID, ModelConfiguration.preferredTerraFast.modelID, "model flags are for the probes")
        XCTAssertEqual(app.model.reasoningEffort, .none)
        XCTAssertEqual(app.voiceMode, .native)
        XCTAssertTrue(app.readOnlyGuidanceOnly)
        XCTAssertTrue(app.model.allowNetworkTransmission, "live once a key exists")

        let probe = AppLaunch.parsePreferences(["probe", "--model", "x", "--reasoning", "high"], hasKey: true, devFlags: true)
        XCTAssertEqual(probe.model.modelID, "x")
        XCTAssertEqual(probe.model.reasoningEffort, .high)

        let practice = AppLaunch.parsePreferences(["app", "--practice"], hasKey: true)
        XCTAssertEqual(practice.model.provider, .offlineRehearsal)
        XCTAssertFalse(practice.model.allowNetworkTransmission)
    }

    @MainActor
    func testARejectedKeyRaisesTheKeyIssueUntilANewKeyIsSaved() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "sk-test")
        XCTAssertNil(ctrl.issue)
        try await adapter.ensureConnected()
        ws.pushIncomingJSON(["type": "error", "error": ["code": "invalid_api_key", "message": "Incorrect API key provided"]])
        let rejected = await waitUntil { ctrl.issue?.kind == .keyRejected }
        XCTAssertTrue(rejected)
        XCTAssertEqual(ctrl.issue?.actions, [.enterKey])
        XCTAssertFalse(ctrl.taskLabel.contains("_"))
        ctrl.setAPIKey("")
        XCTAssertEqual(ctrl.issue?.kind, .keyMissing, "an empty key asks for one")
    }

    @MainActor
    func testARefusedHandshakeCountsAsARejectedKey() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "sk-test")
        try await adapter.ensureConnected()
        ws.handshakeStatus = 401
        ws.close()
        let rejected = await waitUntil { ctrl.issue?.kind == .keyRejected }
        XCTAssertTrue(rejected)
    }

    /// The app's own wiring, exactly as it launches: under test it must not reach the real settings, notes, spending or keys.
    @MainActor
    func testTestsCannotTouchThePersonsOwnFiles() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let ctrl = AppLaunch.makeController(CompanionPreferences(), key: nil)
        let files = try [XCTUnwrap(ctrl.preferencesFile), XCTUnwrap(ctrl.appNotesFile), LiveBudget.defaultFileURL,
                         APIKeyStore.fileURL(for: .openAIResponses)]
        // Stops here if the protection is gone, before anything is written.
        guard !files.contains(where: { $0.path.hasPrefix(home + "/Library") }) else { return XCTFail("\(files)") }
        ctrl.preferences.spendCapUSD = 7
        XCTAssertEqual(PreferencesStore.load(from: files[0])?.spendCapUSD, 7, "a change is still saved, just not there")
    }

    @MainActor
    func testTheAppAsksForAKeyWhenThereIsNone() {
        let ctrl = AppLaunch.makeController(CompanionPreferences(), key: nil)
        XCTAssertEqual(ctrl.issue?.kind, .keyMissing)
    }

    @MainActor
    func testSpendingIsPublished() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = LiveBudget(capUSD: 30, fileURL: url)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber(), budget: budget)
        XCTAssertEqual(ctrl.spentUSD, 0)
        budget.record(usage: ["input_tokens": 1_000_000, "output_tokens": 0], model: "gpt-6.1-terra", tier: .default)
        let updated = await waitUntil { ctrl.spentUSD == 1.0 }
        XCTAssertTrue(updated)
    }

    func testProblemsReadAsPlainSentences() {
        for code in ["covered_target", "blocked_app", "password_field", "stale_snapshot", "off_space", "anything_else", ""] {
            let text = LiveCompanionController.plainProblem(code)
            XCTAssertFalse(text.contains("_"), text)
            XCTAssertTrue(text.hasSuffix("."), text)
        }
    }

    func testEveryIssueHasAPlainTitleAndItsButtons() {
        let kinds: [LiveIssue.Kind] = [.offline, .slowConnection, .reconnecting(secondsLeft: 3), .connectionFailed, .serviceUnavailable,
                                       .keyMissing, .keyRejected, .limitReached, .microphoneOff, .screenRecordingOff, .accessibilityOff,
                                       .captureFailed, .displayChanged, .requestTooLong, .driverRestarting]
        for kind in kinds {
            let issue = LiveIssue(kind)
            XCTAssertFalse(issue.title.isEmpty)
            XCTAssertFalse(issue.title.contains("_") || (issue.detail ?? "").contains("_"), issue.title)
        }
        XCTAssertEqual(LiveIssue(.reconnecting(secondsLeft: 3)).actions, [.cancelReconnect])
        XCTAssertEqual(LiveIssue(.microphoneOff).actions, [.openMicrophoneSettings])
        XCTAssertNotNil(LiveIssue.Action.openScreenRecordingSettings.settingsURL)
        XCTAssertNil(LiveIssue.Action.retry.settingsURL)
    }

    func testUnknownFlagsAreRejectedBeforeAnyWindowOpens() {
        XCTAssertEqual(AppLaunch.unknownOption(["app", "--step-probe"]), "--step-probe")
        XCTAssertEqual(AppLaunch.unknownOption(["app", "--practice", "--qualify", "/tmp/x"]), "--qualify")
        XCTAssertNil(AppLaunch.unknownOption(["app"]))
        XCTAssertNil(AppLaunch.unknownOption(["app", "--voice", "native", "--read-only", "--api-key-file", "/tmp/key", "--practice"]))
        XCTAssertNil(AppLaunch.unknownOption(["app", "-psn_0_12345", "-NSDocumentRevisionsDebugMode", "YES"]), "macOS's own arguments")
    }

    func testASecondCopyFindsTheFirst() {
        let running: [(pid: Int32, bundleID: String?, executable: String?)] = [
            (10, "com.example.other", "Other"), (20, "io.github.kaanarici.computah-live", "Clanker"), (30, nil, "clanker")]
        XCTAssertEqual(AppLaunch.otherInstance(bundleID: "io.github.kaanarici.computah-live", executable: "Clanker", ownPID: 99, running: running), 20)
        XCTAssertNil(AppLaunch.otherInstance(bundleID: "io.github.kaanarici.computah-live", executable: "Clanker", ownPID: 20, running: running),
                     "itself doesn't count")
        XCTAssertEqual(AppLaunch.otherInstance(bundleID: nil, executable: "clanker", ownPID: 99, running: running), 30, "unbundled")
        XCTAssertNil(AppLaunch.otherInstance(bundleID: nil, executable: "clanker", ownPID: 30, running: running))
    }

    func testTheLogRotatesAtItsCapKeepingOneBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("live.log")
        let line = String(repeating: "x", count: 99) + "\n"
        for _ in 0..<25 { LiveCompanionController.appendLogLine(line, to: url, capBytes: 1_000) }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, 1_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".2"), "one backup only")
    }

    func testProbesScriptsAndTestsNeverWriteToUsersLiveLog() {
        let fakeHome = URL(fileURLWithPath: "/tmp/fake-user-home", isDirectory: true)
        XCTAssertNil(LiveCompanionController.resolveLogURL(
            environment: ["HOME": fakeHome.path],
            bundlePath: "/tmp/clanker-probe",
            bundleIdentifier: nil,
            executableName: "clanker-probe",
            processName: "clanker-probe",
            hasXCTestClass: false,
            fallbackHomeDirectory: fakeHome
        ), "probe must not write to live.log without explicit COMPUTAH_LIVE_LOG")

        XCTAssertNil(LiveCompanionController.resolveLogURL(
            environment: ["HOME": fakeHome.path],
            bundlePath: "/tmp/SomeTool",
            bundleIdentifier: nil,
            executableName: "SomeTool",
            processName: "SomeTool",
            hasXCTestClass: false,
            fallbackHomeDirectory: fakeHome
        ), "real-app check scripts must not write to live.log")

        XCTAssertNil(LiveCompanionController.resolveLogURL(
            environment: ["HOME": fakeHome.path],
            bundlePath: "/Applications/Clanker.app",
            bundleIdentifier: "io.github.kaanarici.computah-live",
            executableName: "Clanker",
            processName: "Clanker",
            hasXCTestClass: true,
            fallbackHomeDirectory: fakeHome
        ), "XCTest must never write to live.log")

        let probeTempLog = LiveCompanionController.resolveLogURL(
            environment: ["HOME": fakeHome.path, "COMPUTAH_LIVE_LOG": "/tmp/step-probe.log"],
            bundlePath: "/tmp/clanker-probe",
            bundleIdentifier: nil,
            executableName: "clanker-probe",
            processName: "clanker-probe",
            hasXCTestClass: false,
            fallbackHomeDirectory: fakeHome
        )
        XCTAssertEqual(probeTempLog?.path, "/tmp/step-probe.log")

        let bundledAppLog = LiveCompanionController.resolveLogURL(
            environment: ["HOME": fakeHome.path],
            bundlePath: "/Applications/Clanker.app",
            bundleIdentifier: "io.github.kaanarici.computah-live",
            executableName: "Clanker",
            processName: "Clanker",
            hasXCTestClass: false,
            fallbackHomeDirectory: URL(fileURLWithPath: "/Users/ignored", isDirectory: true)
        )
        XCTAssertEqual(bundledAppLog?.path, "/tmp/fake-user-home/Library/Logs/ComputahLive/live.log")
    }

    func testTheKeyFileStaysPrivate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("openai-api-key")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("sk-test".utf8).write(to: url, options: .atomic)
        _ = APIKeyStore.load(from: url)
        let mode = { (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1 }
        XCTAssertEqual(mode(), 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(APIKeyStore.load(from: url), "sk-test")
        XCTAssertEqual(mode(), 0o600, "loading narrows it back")
        try Data("sk-other".utf8).write(to: url, options: .atomic)
        XCTAssertEqual(APIKeyStore.load(from: url), "sk-other")
        XCTAssertEqual(mode(), 0o600, "overwriting keeps it private")
    }

    func testLogLinesNeverCarryTextOrMessages() throws {
        let dir = URL(fileURLWithPath: #filePath.replacingOccurrences(of: "Tests/ClankerCoreTests/ProductionTests.swift",
                                                                   with: "Sources/ClankerCore"))
        let sources = try (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        // Whole calls, over as many lines as they take, however the function is reached.
        let calls = try NSRegularExpression(pattern: #"(?<!func )\blog\((?:[^()]|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))*\)"#)
        let logCalls = calls.matches(in: sources, range: NSRange(sources.startIndex..., in: sources)).compactMap { Range($0.range, in: sources).map { String(sources[$0]) } }
        XCTAssertGreaterThan(logCalls.count, 20)
        for call in logCalls {
            for banned in ["message", "utterance.text", "payload.text", "promptText", "instruction", "APIKey", "jpeg"] {
                XCTAssertFalse(call.replacingOccurrences(of: "payload.text?.count", with: "").contains(banned), "a log line uses \(banned): \(call)")
            }
            XCTAssertNil(call.firstMatch(of: #/\bkey\b(?!["\s])/#), "a log line uses a key: \(call)")
        }
    }

    @MainActor
    func testADismissedIssueStaysHiddenUntilItsKindChanges() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(5_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection)
        ctrl.dismissIssue()
        XCTAssertNil(ctrl.issue)
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(5_000)
        XCTAssertNil(ctrl.issue, "the same kind stays hidden")

        ctrl.issue = LiveIssue(.captureFailed)
        XCTAssertEqual(ctrl.issue?.kind, .captureFailed, "a different kind shows")
        ctrl.issue = nil
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(5_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection, "and after it, the dismissed kind can show again")

        ctrl.issue = LiveIssue(.offline)
        ctrl.dismissIssue()
        XCTAssertEqual(ctrl.issue?.kind, .offline, "only dismissible issues can be dismissed")

        // Actionable failures (like speech unavailable) reappear after dismissal, unlike recurring hints.
        for time in 1...2 {
            ctrl.issue = LiveIssue(kind: .speechUnavailable, title: "x", dismissible: true)
            XCTAssertNotNil(ctrl.issue, "speechUnavailable must show on attempt \(time)")
            ctrl.dismissIssue()
            XCTAssertNil(ctrl.issue)
        }
    }

    @MainActor
    func testPreferencesSurviveARestartAndOldFilesStillLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")

        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.preferencesFile = url
        ctrl.preferences.spendCapUSD = 12.5
        ctrl.preferences.voiceMode = .native
        ctrl.preferences.cursorSpeed = .fast
        ctrl.preferences.endOfSpeechSilenceMS = 380
        ctrl.preferences.readOnlyGuidanceOnly = true
        let loaded = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertEqual(loaded.spendCapUSD, 12.5)
        XCTAssertEqual(loaded.voiceMode, .native)
        XCTAssertEqual(loaded.cursorSpeed, .fast)
        XCTAssertEqual(loaded.endOfSpeechSilenceMS, 380)
        XCTAssertFalse(loaded.readOnlyGuidanceOnly, "read-only is per launch")

        // Legacy UserDefaults cursor speed never overwrites an existing preferences.json.
        let savedSpeed = UserDefaults.standard.object(forKey: CursorSpeedSetting.defaultsKey)
        defer {
            if let savedSpeed { UserDefaults.standard.set(savedSpeed, forKey: CursorSpeedSetting.defaultsKey) }
            else { UserDefaults.standard.removeObject(forKey: CursorSpeedSetting.defaultsKey) }
        }
        UserDefaults.standard.set(CursorSpeedPreset.deliberate.rawValue, forKey: CursorSpeedSetting.defaultsKey)
        let relaunched = LiveCompanionController(preferences: loaded, deltaIntervalMS: 0)
        relaunched.preferencesFile = url
        CursorSpeedSetting.migrateLegacyIfNeeded(into: relaunched)
        XCTAssertEqual(relaunched.preferences.cursorSpeed, .fast)
        XCTAssertNil(UserDefaults.standard.string(forKey: CursorSpeedSetting.defaultsKey))

        // First-run controller keeps launchApp wired even without a key and upgrades voice when a key is added.
        let firstRun = AppLaunch.makeController(AppLaunch.parsePreferences(["Clanker"], hasKey: false), key: nil)
        XCTAssertNotNil(firstRun.launchApp)
        firstRun.setAPIKey("sk-test-upgrade-key-1234567890")
        XCTAssertEqual(firstRun.preferences.transcriptionBackend, .gptLiveTranscribe)

        // At launch the saved settings stay; live or practice still follows the key.
        let live = AppLaunch.parsePreferences(["app"], hasKey: true, saved: loaded)
        XCTAssertEqual(live.spendCapUSD, 12.5)
        XCTAssertTrue(live.model.allowNetworkTransmission)
        let practice = AppLaunch.parsePreferences(["app", "--practice"], hasKey: true, saved: loaded)
        XCTAssertFalse(practice.model.allowNetworkTransmission)

        // An older file without newer fields, plus a field this version doesn't know.
        try #"{"spendCapUSD": 7, "someFutureSetting": true, "cursorSpeed": "deliberate"}"#.write(to: url, atomically: true, encoding: .utf8)
        let old = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertEqual(old.spendCapUSD, 7)
        XCTAssertEqual(old.cursorSpeed, .deliberate)
        XCTAssertEqual(old.voiceMode, .transcribe, "missing fields keep their defaults")
        XCTAssertEqual(old.endOfSpeechSilenceMS, VoiceActivityMeter.defaultEndSilenceMS)

        // One value this version doesn't know, as after going back a version, must not take the others with it.
        try #"{"cursorSpeed": "warp", "spendCapUSD": 7, "preferredExcludedApplicationIDs": ["com.example.bank"]}"#.write(to: url, atomically: true, encoding: .utf8)
        let newer = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertEqual(newer.cursorSpeed, .balanced)
        XCTAssertEqual(newer.spendCapUSD, 7)
        XCTAssertEqual(newer.preferredExcludedApplicationIDs, ["com.example.bank"], "an app kept private is suddenly seen")

        try "not json".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(PreferencesStore.load(from: url), "a broken file falls back to defaults")
    }

    @MainActor
    func testABugReportSaysWhatIsNeededAndNothingPrivate() {
        let c = LiveCompanionController(runtimeAPIKey: "sk-SENTINEL")
        c.appNotes = ["com.example.mail": ["SENTINEL-note"]]
        let log = (1...200).map { "line \($0)" }.joined(separator: "\n")
        let report = BugReport.text(for: c, log: log)
        for part in ["macOS", "Accessibility", "Screens:", "Keyboard:", "line 200", "line 121"] { XCTAssertTrue(report.contains(part), part) }
        XCTAssertFalse(report.contains("line 120"), "the end of the log is enough")
        XCTAssertFalse(report.contains("SENTINEL"))
        XCTAssertFalse(report.contains(NSUserName()))
    }

    @MainActor
    func testOverTheSpendingLimitTheRequestStaysInTheField() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).json")
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber(), budget: LiveBudget(capUSD: 0, fileURL: file))
        c.budget?.capUSD = 0
        for _ in 0..<2 {
            c.promptText = "Sort the list"
            c.submitOrSteerPrompt()
            XCTAssertEqual(c.promptText, "Sort the list")
        }
        c.stopSession()
    }
}

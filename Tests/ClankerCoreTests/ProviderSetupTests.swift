import AppKit
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class ProviderSetupTests: XCTestCase {
    func testDiscoveryNeverActivatesAnArbitraryModel() {
        var setup = ProviderSetup()
        let models = ["text", "vision"]
        for (listed, choice, accepted) in [([], "", false), (models, "", false), (models, "absent", false), (models, "vision", true)] {
            let check = setup.begin()
            XCTAssertEqual(setup.finish(check, .init(result: .connected, discoveredModels: listed),
                                        provider: .customCompatible, model: choice), accepted)
            XCTAssertEqual(setup.models, listed)
            XCTAssertFalse(setup.checking)
        }
    }

    func testOldChecksCannotReplaceANewerSelectionEvenAfterSwitchingBack() {
        var setup = ProviderSetup()
        let stale = setup.begin()
        setup.edit(clearModels: true)
        let fresh = setup.begin()
        XCTAssertFalse(setup.finish(stale, .init(result: .connected), provider: .gemini, model: "old"))
        XCTAssertTrue(setup.checking)
        XCTAssertFalse(setup.finish(fresh, .init(result: .rejected), provider: .anthropic, model: "new"))
        XCTAssertEqual(setup.result, .rejected)
        let retry = setup.begin()
        XCTAssertTrue(setup.finish(retry, .init(result: .connected), provider: .anthropic, model: "new"))
        XCTAssertFalse(setup.finish(retry, .init(result: .connected), provider: .anthropic, model: "new"))
        setup.edit()
        XCTAssertNil(setup.result)
    }

    @MainActor
    func testQueuedCallbacksFromReplacedProviderCannotStopTheCurrentTurn() async {
        let old = HTTPStreamingModelAdapter(configuration: .defaultGemini, transport: MockLiveHTTPStreamTransport())
        let ctrl = LiveCompanionController(modelAdapter: old, transcriber: OfflineStubTranscriber())
        let replacement = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, transport: MockLiveHTTPStreamTransport())
        old.onAuthRejected?()
        old.onConnectionReset?("fixture")
        ctrl.setModelAdapter(replacement)
        let namespace = ctrl.coordinator.connectionNamespace
        ctrl.isSessionRunning = true
        // Use a callback on the new adapter as the end of the event sequence.
        replacement.onReplyLatency?(20)
        await Task { @MainActor in }.value
        XCTAssertNil(ctrl.issue)
        XCTAssertTrue(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.coordinator.connectionNamespace, namespace)
    }

    @MainActor
    func testReplacingModelAdapterResetsSequenceAndCommandDeduplication() async throws {
        let ws1 = MockLiveWebSocketTransport()
        let old = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws1)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: old, transcriber: OfflineStubTranscriber())
        let obs = ctrl.publishFreshFixtureObservation()
        let ns1 = ctrl.coordinator.connectionNamespace
        for seq in UInt64(1)...5 {
            let outcome = ctrl.coordinator.ingest(CommandUpdate(
                connectionNamespace: ns1, sequenceID: seq, commandID: "http_resp_\(seq)", op: .ready, kind: .task,
                sourceFrameID: obs.frameID, steeringRevision: ctrl.coordinator.steeringRevision,
                displayGeneration: ctrl.coordinator.displayGeneration, payload: CommandPayload(taskTitle: "Old \(seq)")
            ), liveObservation: obs)
            XCTAssertEqual(outcome, .taskStatusUpdated("Old \(seq)"))
        }

        let ws2 = MockLiveWebSocketTransport()
        let replacement = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws2)
        ctrl.setModelAdapter(replacement)
        let ns2 = ctrl.coordinator.connectionNamespace
        XCTAssertEqual(ns2, ns1 + 1)

        // Events from the old connection namespace are rejected.
        let staleNS = ctrl.coordinator.ingest(CommandUpdate(
            connectionNamespace: ns1, sequenceID: 99, commandID: "from-old-ws", op: .ready, kind: .circle,
            sourceFrameID: obs.frameID, steeringRevision: ctrl.coordinator.steeringRevision,
            displayGeneration: ctrl.coordinator.displayGeneration
        ), liveObservation: obs)
        XCTAssertEqual(staleNS, .rejected(commandID: "from-old-ws", reason: .staleConnectionNamespace))

        // The replacement adapter starts fresh at sequenceID 1 and may reuse generated IDs like http_resp_1.
        let firstNew = ctrl.coordinator.ingest(CommandUpdate(
            connectionNamespace: ns2, sequenceID: 1, commandID: "http_resp_1", op: .ready, kind: .task,
            sourceFrameID: obs.frameID, steeringRevision: ctrl.coordinator.steeringRevision,
            displayGeneration: ctrl.coordinator.displayGeneration, payload: CommandPayload(taskTitle: "New 1")
        ), liveObservation: obs)
        XCTAssertEqual(firstNew, .taskStatusUpdated("New 1"))

        // setAPIKey rebuilds a fresh live adapter while preserving the existing LiveBudget.
        let budget = makeBudget(capUSD: 5)
        let budgeted = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: RehearsalScriptAdapter(), budget: budget)
        budgeted.setAPIKey("   ")
        XCTAssertFalse(budgeted.preferences.model.allowNetworkTransmission)
        let blankAdapter = try XCTUnwrap(budgeted.modelAdapter as? OpenAIResponsesWebSocketAdapter)
        XCTAssertTrue(blankAdapter.budget === budget)
        budgeted.setAPIKey("sk-test-placeholder")
        XCTAssertTrue(budgeted.preferences.model.allowNetworkTransmission)
        let liveAdapter = try XCTUnwrap(budgeted.modelAdapter as? OpenAIResponsesWebSocketAdapter)
        XCTAssertFalse(liveAdapter === blankAdapter)
        XCTAssertTrue(liveAdapter.budget === budget)
        await budgeted.stopLiveSession()
    }

    @MainActor
    func testOfflineChoiceAndMissingKeySurviveRestart() throws {
        let controller = LiveCompanionController()
        controller.isSessionRunning = true
        controller.setProviderConfiguration(.defaultOfflineRehearsal, apiKey: nil)
        XCTAssertFalse(controller.isSessionRunning)
        let practice = AppLaunch.parsePreferences(["app"], hasKey: true, saved: controller.preferences)
        XCTAssertEqual(practice.model.provider, .offlineRehearsal)
        XCTAssertFalse(practice.model.allowNetworkTransmission)
        var saved = CompanionPreferences()
        saved.model = .defaultGemini
        let missing = AppLaunch.parsePreferences(["app"], hasKey: false, saved: saved)
        XCTAssertEqual(missing.model.provider, .gemini)
        XCTAssertFalse(missing.model.allowNetworkTransmission)
    }

    // MARK: The key window

    private let stubKeyLoader: KeySetup.KeyLoader = { $0 == .openAIResponses ? "sk-test-0000000000000000old1" : nil }

    @MainActor
    private func connected(_ checker: @escaping KeySetup.Checker = { _, _, _, _ in .init(result: .rejected) })
        -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, KeySetup) {
        let adapter = OpenAIResponsesWebSocketAdapter(transport: MockLiveWebSocketTransport())
        var prefs = CompanionPreferences()
        prefs.model = .defaultConfiguration(for: .openAIResponses)
        prefs.model.allowNetworkTransmission = true
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        return (ctrl, adapter, KeySetup(controller: ctrl, loadKey: stubKeyLoader, checker: checker))
    }

    @MainActor
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<1000 where !done() { await Task.yield() }
    }

    /// A key the provider turned down opens on the field for a new one, never on "connected".
    @MainActor
    func testARefusedKeyAsksForANewOne() async {
        let (ctrl, adapter, before) = connected()
        XCTAssertTrue(before.ready)
        XCTAssertFalse(before.asksForKey)
        adapter.onAuthRejected?()
        await settle { ctrl.issue?.kind == .keyRejected }
        let setup = KeySetup(controller: ctrl, loadKey: stubKeyLoader)
        XCTAssertFalse(setup.ready)
        XCTAssertTrue(setup.asksForKey)
        XCTAssertFalse(setup.canKeepKey, "a refused key is nothing to go back to")
        XCTAssertFalse(before.ready, "a window already open must stop saying connected")
        // Another provider's key was never refused.
        setup.choose(.anthropic)
        XCTAssertFalse(setup.keyRefused)
    }

    /// Trying a bad key, looking at another provider, or changing your mind leaves the working key in use.
    @MainActor
    func testTheWorkingKeySurvivesAFailedReplacement() async {
        var asked: [String] = []
        let (_, _, setup) = connected { _, key, _, _ in asked.append(key); return .init(result: .rejected) }
        let posted = expectation(forNotification: APIKeyStore.didChange, object: nil)
        posted.isInverted = true
        setup.startReplacing()
        XCTAssertFalse(setup.canCheck)
        setup.binding(\.entry).wrappedValue = " sk-test-0000000000000000new2 "
        setup.submit()
        // Fields write their own text back when they lose focus; that isn't an edit.
        setup.binding(\.entry).wrappedValue = setup.entry
        XCTAssertTrue(setup.check.checking)
        await settle { !setup.check.checking }
        XCTAssertEqual(asked, ["sk-test-0000000000000000new2"])
        XCTAssertEqual(setup.check.result, .rejected)
        XCTAssertEqual(setup.saved, "sk-…old1")
        setup.keepKey()
        XCTAssertTrue(setup.ready)
        setup.choose(.gemini)
        XCTAssertFalse(setup.ready)
        setup.choose(.openAIResponses)
        XCTAssertTrue(setup.ready)
        await fulfillment(of: [posted], timeout: 0.05)
    }

    @MainActor
    func testAGoodReplacementIsSavedAndPutToUse() async {
        let (_, _, setup) = connected { _, _, _, _ in .init(result: .connected) }
        addTeardownBlock { APIKeyStore.save("", for: .openAIResponses) }
        var used: String?
        let watch = NotificationCenter.default.addObserver(forName: APIKeyStore.didChange, object: nil, queue: nil) { used = $0.object as? String }
        defer { NotificationCenter.default.removeObserver(watch) }
        setup.startReplacing()
        setup.entry = "sk-test-0000000000000000new2"
        setup.submit()
        await settle { used != nil }
        XCTAssertEqual(used, "sk-test-0000000000000000new2")
        XCTAssertEqual(APIKeyStore.load(for: .openAIResponses), used)
        XCTAssertEqual(setup.saved, "sk-…new2")
        XCTAssertTrue(setup.ready)
    }

    /// The window is always as tall as what's in it, and the agent can't see it.
    @MainActor
    func testTheKeyWindowFitsItsContent() async throws {
        _ = NSApplication.shared
        let (ctrl, _, setup) = connected()
        var closed = false
        let keys = KeyWindowController(controller: ctrl, setup: setup) { closed = true }
        keys.show(hidden: true)
        let window = try XCTUnwrap(keys.window), content = try XCTUnwrap(window.contentView)
        func height() -> CGFloat {
            content.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return window.frame.height
        }
        let small = height()
        XCTAssertEqual(small, content.fittingSize.height, accuracy: 1)
        setup.choose(.customCompatible)
        let tall = height()
        XCTAssertGreaterThan(tall, small)
        XCTAssertEqual(tall, content.fittingSize.height, accuracy: 1)
        window.close()
        XCTAssertTrue(closed)
    }

    /// The hidden title bar must not leave an empty strip under the buttons.
    @MainActor
    func testTheOnboardingWindowIsExactlyItsContent() throws {
        _ = NSApplication.shared
        let (ctrl, _, _) = connected()
        let onboarding = OnboardingWindowController(controller: ctrl, shortcut: nil, loadKey: stubKeyLoader) {}
        onboarding.show(hidden: true)
        let window = try XCTUnwrap(onboarding.shownWindow)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(window.frame.size, OnboardingView.size)
        window.delegate = nil
        window.orderOut(nil)
    }

    @MainActor
    func testLocalServerKeepsSavedKeyWhenChangingModelWithoutRetyping() async {
        var asked: [String] = []
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        var prefs = ctrl.preferences
        prefs.model = .defaultLocalCompatible
        prefs.model.modelID = "qwen2.5vl:7b"
        ctrl.preferences = prefs
        let setup = KeySetup(
            controller: ctrl,
            loadKey: { $0 == .customCompatible ? "local-bearer-secret" : nil },
            checker: { _, key, _, _ in asked.append(key); return .init(result: .connected) }
        )
        XCTAssertTrue(setup.isLocal)
        setup.modelID = "llama3.2-vision"
        setup.submit()
        await settle { !setup.check.checking }
        XCTAssertEqual(asked, ["local-bearer-secret"], "switching local model without retyping must preserve the saved key")

        // Changing to a different server endpoint with blank entry must NOT leak the previous server's bearer token.
        setup.endpointURL = "http://127.0.0.1:1234/v1"
        setup.modelID = "qwen3-vl"
        setup.submit()
        await settle { !setup.check.checking }
        XCTAssertEqual(asked, ["local-bearer-secret", ""], "switching to another local server must never leak the prior server's key")
    }

    @MainActor
    func testGlobalShortcutDeallocatesWithoutRetainCycle() {
        weak var weakShortcut: GlobalShortcut?
        do {
            let shortcut = GlobalShortcut {}
            weakShortcut = shortcut
            XCTAssertNotNil(weakShortcut)
        }
        XCTAssertNil(weakShortcut, "GlobalShortcut must not retain itself via a static reference")
    }
}

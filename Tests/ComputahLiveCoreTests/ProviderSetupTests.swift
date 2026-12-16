import XCTest
@testable import ComputahLiveCore
@testable import ComputahLiveUI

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
}

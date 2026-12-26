import XCTest
@testable import ClankerCore

final class HTTPConversationTests: XCTestCase {
    func testEvictionRemovesBytesAndPreservesToolResultsAcrossFormats() throws {
        var history = HTTPConversation()
        let old = Data("old screenshot".utf8)
        history.append(.user(text: "Find the draft", images: [old, old]))
        history.append(.toolResults([.init(callID: "save", tool: .click, outputJSON: #"{"ok":true}"#,
                                          postActionJPEG: old, desktopContext: "Notes")]))
        let fresh = Data("latest screenshot".utf8)
        history.append(.user(text: "And now?", images: [fresh]))
        let turns = history.snapshot(keepingImagesIn: 1)
        guard case .user(_, let photos, true) = turns[0], case .toolResults(let receipts) = turns[1] else {
            return XCTFail("Missing prior turns")
        }
        XCTAssertTrue(photos.isEmpty)
        XCTAssertNil(receipts.first?.postActionJPEG)
        XCTAssertEqual(receipts.first?.callID, "save")
        for provider in [ModelProviderKind.anthropic, .gemini, .openRouter, .customCompatible] {
            let body = HTTPRequestBody(configuration: .defaultConfiguration(for: provider), instructions: "Test", allowHelpers: false)
            let data = try JSONSerialization.data(withJSONObject: body.encode(history.snapshot(keepingImagesIn: 10)))
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(json.contains("Find the draft"))
            XCTAssertTrue(json.contains(fresh.base64EncodedString()))
            XCTAssertFalse(json.contains(old.base64EncodedString()))
            XCTAssertTrue(json.contains("earlier screenshot omitted"))
        }
        history.removeAll()
        XCTAssertTrue(history.snapshot(keepingImagesIn: 1).isEmpty)
    }

    @MainActor
    func testUnreadableReplyStopsWithAModelChoiceInsteadOfCompleting() async {
        var prefs = CompanionPreferences()
        prefs.model = .defaultLocalCompatible
        prefs.model.modelID = "fixture"
        prefs.model.allowNetworkTransmission = true
        let http = MockLiveHTTPStreamTransport()
        http.enqueueJSON(["unexpected": true])
        let adapter = HTTPStreamingModelAdapter(configuration: prefs.model, transport: http)
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.isSessionRunning = true
        let obs = ctrl.publishFreshFixtureObservation()
        await adapter.submitInstruction("Find my draft", observation: obs, frame: nil, deicticCrop: nil,
                                        steeringRevision: 0, displayGeneration: 0, connectionNamespace: 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while ctrl.isSessionRunning && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.issue?.actions, [.chooseModel])
        let error = HTTPStreamingModelAdapter.extractHTTPError(statusCode: 404, body: "")
        ctrl.handleServerError(code: error.code, message: error.message)
        XCTAssertEqual(ctrl.issue?.title, "Model not found")
    }

    func testConsecutiveUserTurnsAndToolResultsPreserveAlternatingRoles() {
        var history = HTTPConversation()
        history.append(.user(text: "First request", images: [Data("img1".utf8)]))
        history.append(.user(text: "Actually do this instead", images: [Data("img2".utf8)]))
        history.append(.assistant(text: nil, calls: [.init(callID: "c1", tool: .click, rawArguments: "{}", parsedArguments: [:], thoughtSignature: nil)]))
        history.append(.toolResults([.init(callID: "c1", tool: .click, outputJSON: #"{"ok":true}"#, postActionJPEG: nil, desktopContext: nil)]))
        history.append(.user(text: "And also check settings", images: []))
        let turns = history.snapshot(keepingImagesIn: 5)
        XCTAssertEqual(turns.count, 4, "interrupted consecutive user turns must coalesce into one turn")

        let anthropic = HTTPRequestBody(configuration: .defaultConfiguration(for: .anthropic), instructions: "Test", allowHelpers: false).encode(turns)
        let aRoles = (anthropic["messages"] as? [[String: Any]] ?? []).compactMap { $0["role"] as? String }
        XCTAssertEqual(aRoles, ["user", "assistant", "user"], "Anthropic requires strictly alternating roles")

        let gemini = HTTPRequestBody(configuration: .defaultConfiguration(for: .gemini), instructions: "Test", allowHelpers: false).encode(turns)
        let gRoles = (gemini["contents"] as? [[String: Any]] ?? []).compactMap { $0["role"] as? String }
        XCTAssertEqual(gRoles, ["user", "model", "user"], "Gemini requires strictly alternating user/model turns")
    }
}

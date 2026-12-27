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
        if case .user(_, let mergedImages, let omitted) = turns[0] {
            XCTAssertEqual(mergedImages, [Data("img1".utf8), Data("img2".utf8)], "coalescing user turns must preserve both earlier and newer images")
            XCTAssertFalse(omitted)
        } else {
            XCTFail("Expected coalesced user turn")
        }

        let anthropic = HTTPRequestBody(configuration: .defaultConfiguration(for: .anthropic), instructions: "Test", allowHelpers: false).encode(turns)
        let aRoles = (anthropic["messages"] as? [[String: Any]] ?? []).compactMap { $0["role"] as? String }
        XCTAssertEqual(aRoles, ["user", "assistant", "user"], "Anthropic requires strictly alternating roles")

        let gemini = HTTPRequestBody(configuration: .defaultConfiguration(for: .gemini), instructions: "Test", allowHelpers: false).encode(turns)
        let gRoles = (gemini["contents"] as? [[String: Any]] ?? []).compactMap { $0["role"] as? String }
        XCTAssertEqual(gRoles, ["user", "model", "user"], "Gemini requires strictly alternating user/model turns")
    }

    func testTextOnlyFollowUpPreservesEarlierUserScreenshot() {
        var history = HTTPConversation()
        let shot = Data("screen-bytes".utf8)
        history.append(.user(text: "Check the chart", images: [shot]))
        history.append(.user(text: "Focus on Q4", images: []))
        let turns = history.snapshot(keepingImagesIn: 5)
        XCTAssertEqual(turns.count, 1)
        guard case .user(let text, let images, let omitted) = turns[0] else {
            return XCTFail("Expected coalesced user turn")
        }
        XCTAssertTrue(text.contains("Check the chart"))
        XCTAssertTrue(text.contains("Focus on Q4"))
        XCTAssertEqual(images, [shot], "text-only follow-up must keep the earlier screenshot")
        XCTAssertFalse(omitted)
    }

    /// Reuse one history. Every other turn stops between two results. On the others,
    /// queue a correction and make sure it follows the results, not the tool calls.
    @MainActor func testStopAndReplanKeepEveryCommittedCallPaired() async throws {
        let http = MockLiveHTTPStreamTransport()
        let model = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, transport: http)
        let obs = LiveCompanionController(transcriber: OfflineStubTranscriber()).publishFreshFixtureObservation()
        func send(_ text: String) async {
            await model.submitInstruction(text, observation: obs, frame: nil, deicticCrop: nil,
                                          steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        }
        func reply(_ id: String) async {
            await model.submitToolOutput(callID: id, outputJSON: #"{"ok":true}"#, postActionFrame: nil,
                                         observation: obs, steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        }
        for i in 0..<20 {
            let ids = ["first-\(i)", "last-\(i)"]
            http.enqueueJSON(["content": ids.map { id in
                ["type":"tool_use", "name":"click", "id":id, "input":["x":0.5, "y":0.2]] as [String: Any]
            }])
            http.enqueueJSON(["content": [["type":"text", "text":"Acknowledged"]]])
            await send("Select the two rows")
            let ready = await waitUntil {
                let messages = model.buildRequestBody()["messages"] as? [[String: Any]]
                return messages?.last?["role"] as? String == "assistant"
            }
            guard ready else { return XCTFail("Calls not committed on turn \(i)") }
            await reply(ids[0])
            let stopped = i.isMultiple(of: 2)
            if stopped { model.silenceImmediately() }
            await send("Now show the summary \(i)")
            if !stopped { XCTAssertEqual(http.recordedRequests.count, 2 * i + 1) }
            await reply(ids[1]) // late output after Stop must not replace the cancellation
            let settled = await waitUntil { !model.isBusy }
            XCTAssertTrue(settled)
            let messages = try XCTUnwrap(http.recordedRequests.last?.jsonBody()?["messages"] as? [[String: Any]])
            let roles = messages.compactMap { $0["role"] as? String }
            XCTAssertFalse(zip(roles, roles.dropFirst()).contains { $0 == $1 }, "Anthropic messages must strictly alternate roles: \(roles)")
            let end = Array(messages.suffix(2))
            guard end.count == 2 else { return XCTFail("Missing messages") }
            let assistantBlocks = end[0]["content"] as? [[String: Any]] ?? []
            let userBlocks = end[1]["content"] as? [[String: Any]] ?? []
            XCTAssertEqual(assistantBlocks.compactMap { $0["id"] as? String }, ids)
            let toolResults = userBlocks.filter { ($0["type"] as? String) == "tool_result" }
            XCTAssertEqual(toolResults.compactMap { $0["tool_use_id"] as? String }, ids)
            // Anthropic requires tool_result blocks to precede trailing user text in the merged user message.
            XCTAssertEqual(Array(userBlocks.prefix(ids.count)).compactMap { $0["type"] as? String }, Array(repeating: "tool_result", count: ids.count))
            let results = toolResults.compactMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
            XCTAssertEqual(results.first, #"{"ok":true}"#)
            XCTAssertEqual(results.last?.contains("stopped_by_user"), stopped)
            XCTAssertTrue(userBlocks.dropFirst(ids.count).contains { ($0["text"] as? String)?.contains("summary \(i)") == true })
        }
        XCTAssertEqual(http.recordedRequests.count, 40)
        await model.disconnect()
    }
}

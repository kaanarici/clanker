import XCTest
@testable import ClankerCore

final class InterruptedConversationTests: XCTestCase {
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

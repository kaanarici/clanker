import XCTest
@testable import ComputahLiveCore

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
            let end = Array(messages.suffix(3))
            guard end.count == 3 else { return XCTFail("Missing messages") }
            let blocks = end.map { $0["content"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(blocks[0].compactMap { $0["id"] as? String }, ids)
            XCTAssertEqual(blocks[1].compactMap { $0["tool_use_id"] as? String }, ids)
            let results = blocks[1].compactMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
            XCTAssertEqual(results.first, #"{"ok":true}"#)
            XCTAssertEqual(results.last?.contains("stopped_by_user"), stopped)
            XCTAssertTrue((blocks[2].first?["text"] as? String)?.contains("summary \(i)") == true)
        }
        XCTAssertEqual(http.recordedRequests.count, 40)
        await model.disconnect()
    }
}

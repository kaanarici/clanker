import XCTest
@testable import ClankerCore

@MainActor
final class BoundActionReviewTests: XCTestCase {
    func testOneReviewBindsToTheExactStreamedAction() async throws {
        for (tool, arguments) in [(TerraToolName.click, ["x": 0.41, "y": 0.23] as [String: Any]),
                                  (.type, ["text": "hello", "submit": true]),
                                  (.drag, ["x": 0.4, "y": 0.2, "to_x": 0.5, "to_y": 0.9]),
                                  (.key, ["keys": "cmd+return"])] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let obs = c.publishFreshFixtureObservation()
            var stream = ToolCallStream()
            let ctx = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                                  ns: c.coordinator.connectionNamespace, obs: obs)
            let id = tool.rawValue
            var updates = stream.begin(itemID: "i", callID: id, tool: tool, responseID: "r", context: ctx)
            let args = arguments.merging(["review": "Send the draft to the team"]) { $1 }
            let wire = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            updates += stream.ingest(itemID: "i", delta: wire)
            updates += stream.finish(try XCTUnwrap(stream.take("i")), args: args)
            for update in updates { c.handleIncomingUpdate(update) }
            XCTAssertNil(c.actionTail, id)
            guard let review = c.pendingReview else { XCTFail("Dispatched without reviewing \(id)"); continue }
            XCTAssertEqual(review.summary, "Send the draft to the team")
            XCTAssertEqual(review.commandID, id)
            for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(c.activeConfirm?.id, id)
            c.denyPendingReview(expected: review)
            c.approvePendingReview(expected: review)
            XCTAssertNil(c.pendingReview)
            XCTAssertNil(c.actionTail)
        }
    }

    func testReviewIsOptionalForOrdinaryActionsAndCannotSuppressGuardedKeys() throws {
        let schemas = OpenAIResponsesWebSocketAdapter.toolSchemas
        for tool in [TerraToolName.click, .type, .drag, .key] {
            let schema = try XCTUnwrap(schemas.first { $0["name"] as? String == tool.rawValue })
            let params = try XCTUnwrap(schema["parameters"] as? [String: Any])
            XCTAssertNotNil((params["properties"] as? [String: Any])?["review"])
            XCTAssertFalse((params["required"] as? [String])?.contains("review") ?? false)
        }
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        var stream = ToolCallStream()
        for (tool, args, expected) in [(TerraToolName.key, ["keys": "cmd+w"], true),
                                       (.type, ["text": "send payment", "submit": false], false),
                                       (.open, ["app": "Safari"], false),
                                       (.click, ["x": 0.52, "y": 0.3], false),
                                       (.click, ["x": 0.52, "y": 0.3, "review": "  "], true)] as [(TerraToolName, [String: Any], Bool)] {
            _ = stream.begin(itemID: "i", callID: "c", tool: tool, responseID: "r", context: TurnContext(obs: obs))
            let update = try XCTUnwrap(stream.finish(try XCTUnwrap(stream.take("i")), args: args).last)
            XCTAssertEqual(c.coordinator.shouldRequireActionReview(kind: update.kind, payload: update.payload), expected)
        }
    }
}

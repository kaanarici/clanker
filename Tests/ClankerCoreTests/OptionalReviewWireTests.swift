import XCTest
@testable import ClankerCore

final class OptionalReviewWireTests: XCTestCase {
    func testActionReviewsHaveAnExplicitNoReviewValue() throws {
        for helpers in [false, true] {
            for name in ["click", "drag", "type", "key"] {
                let tool = try XCTUnwrap(OpenAIResponsesWebSocketAdapter.toolSchemas(includeHelpers: helpers).first { $0["name"] as? String == name })
                let params = try XCTUnwrap(tool["parameters"] as? [String: Any])
                let props = try XCTUnwrap(params["properties"] as? [String: Any])
                let review = try XCTUnwrap(props["review"] as? [String: Any])
                XCTAssertEqual(review["type"] as? [String], ["string", "null"], name)
                XCTAssertFalse((params["required"] as? [String])?.contains("review") ?? false, name)
            }
        }
    }

    @MainActor
    func testFinalWireDecisionPreservesMeaningfulAndMalformedReviewsAndLocalGuards() throws {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        let inputs: [(TerraToolName, [String: Any])] = [
            (.click, ["x": 0.25, "y": 0.6, "count": 2]), (.type, ["text": "notes"]),
            (.key, ["keys": "cmd+s"]), (.drag, ["x": 0.2, "y": 0.4, "to_x": 0.3, "to_y": 0.5]),
            (.key, ["keys": "cmd+w"]), (.key, ["keys": "cmd+delete"]), (.key, ["keys":"cmd+shift+d"])
        ]
        for (tool, args) in inputs {
            let guarded = ["cmd+w", "cmd+delete", "cmd+shift+d"].contains(args["keys"] as? String ?? "")
            for (value, requested) in [(nil, false), (NSNull(), false), ("", true), ("  ", true), (false, true), ("Share externally", true)] as [(Any?, Bool)] {
                let id = UUID().uuidString
                var stream = ToolCallStream()
                _ = stream.begin(itemID: id, callID: id, tool: tool, responseID: id, context: TurnContext(obs: obs))
                var request = args
                request["review"] = value
                let bytes = try JSONSerialization.data(withJSONObject: request)
                _ = stream.ingest(itemID: id, delta: String(decoding: bytes, as: UTF8.self))
                let final = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
                let update = try XCTUnwrap(stream.finish(try XCTUnwrap(stream.take(id)), args: final).last)
                XCTAssertEqual(update.payload.requiresReview, requested, "\(request)")
                XCTAssertEqual(c.coordinator.shouldRequireActionReview(kind: update.kind, payload: update.payload), requested || guarded, "\(request)")
            }
        }
    }
}

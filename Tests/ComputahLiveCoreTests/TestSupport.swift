import Foundation
@testable import ComputahLiveCore

/// Turns that asked the model for a reply (not warm-ups or preloads) sent on the mock socket.
func modelTurnCount(_ ws: MockLiveWebSocketTransport) -> Int {
    ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.create" && ($0["generate"] as? Bool) != false }.count
}

/// A call's result has gone back to the model on the mock socket.
func answered(_ ws: MockLiveWebSocketTransport, _ callID: String) -> Bool {
    ws.sentJSONObjects().contains { (($0["input"] as? [[String: Any]]) ?? []).contains { ($0["call_id"] as? String) == callID } }
}

/// Starts a task and waits until its first turn went out. A reply played before that would be grounded on
/// no turn at all, which the product can't produce, and the controller rightly drops it.
@MainActor
func startTask(_ ctrl: LiveCompanionController, _ text: String, on ws: MockLiveWebSocketTransport) async {
    let before = modelTurnCount(ws)
    ctrl.submitOrSteerPrompt(text)
    _ = await waitUntil(5) { modelTurnCount(ws) > before }
}

import XCTest
@testable import ClankerCore

@MainActor
final class ReviewedDeliveryTests: XCTestCase {
    func testApprovalCannotFollowARefusalToAnotherWindowOrSnapshot() async throws {
        for (refusal, foreground) in [("covered_target", false), ("stale_snapshot", false), ("covered_target", true), ("stale_snapshot", true)] {
            let desktop = TestBox(ResilienceDesktop(names: ["Drafts", "Mail"]))
            let driver = MockComputahNDJSONTransport { req in
                if req["method"] as? String == "act", let p = req["params"] as? [String: Any] {
                    let result: [String: Any] = ["snapshot_id": p["snapshot_id"]!, "lease_id": p["lease_id"]!,
                        "generation": 1, "delivery_mode": "background", "effect": "refused", "code": refusal,
                        "reason": "point (200.0, 150.0) is covered by window Some((800002, 11)) instead of leased (800001, 10)",
                        "evidence": [], "elapsed_ms": 1]
                    return [["type": "result", "request_id": req["request_id"]!, "ok": true, "result": result]]
                }
                return desktop.mutate { $0.respond(req) }
            }
            let adapter = OpenAIResponsesWebSocketAdapter(transport: MockLiveWebSocketTransport())
            let c = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
            c.preferences.preferForegroundControl = foreground
            c.pageState = { _ in nil }
            c.displayDescriptorsOverride = []
            c.fixtureDesktopContext = "Drafts, Mail"
            c.displayForNewTask = { 1 }
            c.displayScreenshotProvider = { _ in (try XCTUnwrap(desktop.get().image()), 1000, 540, .zero) }
            await c.startLiveSession(driver: ComputahProcessClient(transport: driver))
            let obs = try await c.observeScreen().observation
            let id = "reviewed"
            c.isSessionRunning = true
            c.handleIncomingUpdate(CommandUpdate(connectionNamespace: c.coordinator.connectionNamespace, sequenceID: 1,
                commandID: id, op: .ready, kind: .click, sourceFrameID: obs.frameID,
                steeringRevision: c.coordinator.steeringRevision, displayGeneration: c.coordinator.displayGeneration,
                payload: CommandPayload(points: [CGPoint(x: 0.2, y: 0.3)], requiresReview: true, toolCallID: id)))
            for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(c.activeConfirm?.id, id)
            let receipts = c.receipts()
            c.approvePendingReview()
            for _ in 0..<200 where receipts.get().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(receipts.get().last?.refusalCode, refusal)
            XCTAssertEqual(driver.sentRequests.filter { $0["method"] as? String == "act" }.count, 1, "\(refusal) foreground=\(foreground)")
            await c.stopLiveSession()
            await adapter.disconnect()
        }
    }
}

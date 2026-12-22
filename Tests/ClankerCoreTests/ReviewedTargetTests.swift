import XCTest
@testable import ClankerCore

@MainActor
final class ReviewedTargetTests: XCTestCase {
    enum Change: CaseIterable { case none, focus, otherEdit, sheet, sheetSamePixels, lateSheet, edit, noImage, pointerCovered }

    func testReviewStaysWithTheObservedWindowAndContent() async throws {
        for change in Change.allCases {
            try await check(change)
        }
    }

    private func check(_ change: Change) async throws {
        let desktop = TestBox(ResilienceDesktop(names: ["Draft", "Other"]))
        let driver = MockComputahNDJSONTransport { request in
            if change == .lateSheet, request["method"] as? String == "observe" {
                desktop.mutate { $0.sheet = true }
            }
            return desktop.mutate { $0.respond(request) }
        }
        let adapter = OpenAIResponsesWebSocketAdapter(transport: MockLiveWebSocketTransport())
        let c = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        c.preferences.preferForegroundControl = false
        c.pageState = { _ in nil }
        c.regionLuma = { _,_ in nil }
        c.displayDescriptorsOverride = []
        c.fixtureDesktopContext = "Draft and Other"
        c.displayForNewTask = { 1 }
        c.systemFocusedPID = { ResilienceDesktop.pid(desktop.get().front) }
        c.displayScreenshotProvider = { _ in
            var screen = desktop.get()
            if change == .sheetSamePixels || change == .pointerCovered { screen.sheet = false }
            return (try XCTUnwrap(screen.image()), 1000, 540, .zero)
        }
        let client = ComputahProcessClient(transport: driver)
        await c.startLiveSession(driver: client)
        let windows = try await client.listWindows()
        c.keyboardTarget = try XCTUnwrap(windows.first { $0.windowID == 10 })
        let obs = try await c.observeScreen().observation
        c.isSessionRunning = true
        let id = String(describing: change)
        let pointer = change == .pointerCovered
        let payload = pointer
            ? CommandPayload(points: [CGPoint(x: 0.2, y: 0.3)], requiresReview: true, toolCallID: id)
            : CommandPayload(hotkeyChord: "cmd+w", requiresReview: true, toolCallID: id)
        c.handleIncomingUpdate(CommandUpdate(connectionNamespace: c.coordinator.connectionNamespace, sequenceID: 1,
            commandID: id, op: .ready, kind: pointer ? .click : .hotkey, sourceFrameID: obs.frameID,
            steeringRevision: c.coordinator.steeringRevision, displayGeneration: c.coordinator.displayGeneration, payload: payload))
        for _ in 0..<200 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(c.activeConfirm?.id, id)
        switch change {
        case .sheet, .sheetSamePixels, .pointerCovered: desktop.mutate { $0.sheet = true }
        case .edit: desktop.mutate { $0.fields[0][0] = "A different document" }
        case .focus: desktop.mutate { $0.front = 1 }
        case .otherEdit: desktop.mutate { $0.fields[1][0] = "A different document" }
        case .noImage: c.displayScreenshotProvider = { _ in (Data(), 1000, 540, .zero) }
        case .none, .lateSheet: break
        }
        XCTAssertTrue(c.handleConfirmTabKey(), id)
        for _ in 0..<300 where c.lastReceipt == nil { try await Task.sleep(for: .milliseconds(5)) }
        let actions = driver.sentRequests.filter { $0["method"] as? String == "act" }
        if [.none, .focus, .otherEdit].contains(change) {
            XCTAssertEqual(actions.count, 1, id)
            let params = try XCTUnwrap(actions.first?["params"] as? [String: Any])
            let lease = try XCTUnwrap(params["lease_id"] as? String)
            XCTAssertEqual(desktop.get().leases[lease], 0, id)
        } else {
            XCTAssertEqual(actions.count, 0, id)
            XCTAssertEqual(c.lastReceipt?.refusalCode, "target_moved_or_content_changed", id)
        }
        await c.stopLiveSession()
        await adapter.disconnect()
    }
}

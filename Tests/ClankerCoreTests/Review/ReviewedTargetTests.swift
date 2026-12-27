import AppKit
import XCTest
@testable import ClankerCore

/// Reviewed target integrity: live content/window verification and single-attempt delivery after approval.
@MainActor
final class ReviewedTargetTests: XCTestCase {
    enum Change: CaseIterable { case none, focus, otherEdit, sheet, sheetSamePixels, lateSheet, edit, noImage, pointerCovered, caretBlinks, oneLetter }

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
        XCTAssertEqual(c.blinkWindowMS, 1_200)
        c.blinkWindowMS = 80
        c.blinkPollMS = 5
        c.preferences.preferForegroundControl = false
        c.pageState = { _ in nil }
        c.regionLuma = { _,_ in nil }
        c.displayDescriptorsOverride = []
        c.fixtureDesktopContext = "Draft and Other"
        c.displayForNewTask = { 1 }
        c.systemFocusedPID = { ResilienceDesktop.pid(desktop.get().front) }
        // What differs after the yes, and in how many screenshots: a cursor for two of them, a letter for good.
        let speck = TestBox((size: CGSize.zero, shots: 0))
        c.displayScreenshotProvider = { _ in
            var screen = desktop.get()
            if change == .sheetSamePixels || change == .pointerCovered { screen.sheet = false }
            let image = try XCTUnwrap(screen.image(scale: 1)), now = speck.mutate { s in defer { s.shots -= 1 }; return s }
            return (now.shots > 0 ? try Self.with(now.size, on: image) : image, 1000, 540, .zero)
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
        let shown = await waitUntil(2) { c.activeConfirm != nil }
        XCTAssertTrue(shown, id)
        XCTAssertEqual(c.activeConfirm?.id, id)
        switch change {
        case .sheet, .sheetSamePixels, .pointerCovered: desktop.mutate { $0.sheet = true }
        case .edit: desktop.mutate { $0.fields[0][0] = "A different document" }
        case .focus: desktop.mutate { $0.front = 1 }
        case .otherEdit: desktop.mutate { $0.fields[1][0] = "A different document" }
        case .noImage: c.displayScreenshotProvider = { _ in (Data(), 1000, 540, .zero) }
        case .caretBlinks: speck.mutate { $0 = (CGSize(width: 2, height: 16), 2) }
        case .oneLetter: speck.mutate { $0 = (CGSize(width: 7, height: 11), .max) }
        case .none, .lateSheet: break
        }
        let receipts = c.receipts()
        XCTAssertTrue(c.handleConfirmTabKey(), id)
        let gotReceipt = await waitUntil(3) { !receipts.get().isEmpty }
        XCTAssertTrue(gotReceipt, id)
        let actions = driver.sentRequests.filter { $0["method"] as? String == "act" }
        if [.none, .focus, .otherEdit, .caretBlinks].contains(change) {
            XCTAssertEqual(actions.count, 1, id)
            let params = try XCTUnwrap(actions.first?["params"] as? [String: Any])
            let lease = try XCTUnwrap(params["lease_id"] as? String)
            XCTAssertEqual(desktop.get().leases[lease], 0, id)
        } else {
            XCTAssertEqual(actions.count, 0, id)
            XCTAssertEqual(receipts.get().last?.refusalCode, "target_moved_or_content_changed", id)
        }
        await c.stopLiveSession()
        await adapter.disconnect()
    }

    func testApprovalCannotFollowARefusalToAnotherWindowOrSnapshot() async throws {
        for (refusal, foreground) in [("covered_target", false), ("stale_snapshot", false), ("covered_target", true), ("stale_snapshot", true)] {
            let desktop = TestBox(ResilienceDesktop(names: ["Drafts", "Mail"]))
            let driver = MockComputahNDJSONTransport { req in
                if req["method"] as? String == "act", let p = req["params"] as? [String: Any] {
                    let result: [String: Any] = ["snapshot_id": p["snapshot_id"]!, "lease_id": p["lease_id"]!,
                        "generation": 1, "delivery_mode": "background", "effect": "refused", "code": refusal,
                        "reason": "point (200.0, 150.0) is covered by window Some((800002, 11)) instead of leased (800001, 10)",
                        "covering_window_id": 11,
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
            let shown = await waitUntil(2) { c.activeConfirm != nil }
            XCTAssertTrue(shown)
            XCTAssertEqual(c.activeConfirm?.id, id)
            let receipts = c.receipts()
            c.approvePendingReview()
            let gotReceipt = await waitUntil(2) { !receipts.get().isEmpty }
            XCTAssertTrue(gotReceipt)
            XCTAssertEqual(receipts.get().last?.refusalCode, refusal)
            XCTAssertEqual(driver.sentRequests.filter { $0["method"] as? String == "act" }.count, 1, "\(refusal) foreground=\(foreground)")
            await c.stopLiveSession()
            await adapter.disconnect()
        }
    }

    /// The screenshot with a mark of this size in the middle of the first window.
    private static func with(_ size: CGSize, on jpeg: Data) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(data: jpeg)?.cgImage)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.setBlendMode(.difference)
        ctx.setFillColor(.white)
        ctx.fill(CGRect(origin: CGPoint(x: 200, y: image.height - 162), size: size))
        let marked = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: marked).representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    }
}

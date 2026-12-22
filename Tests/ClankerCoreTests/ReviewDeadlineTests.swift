import XCTest
@testable import ClankerCore

@MainActor
final class ReviewDeadlineTests: XCTestCase {
    func testAnswerWithoutAnimationTickRespectsTheDeadline() async {
        for (instant, expected) in [(11.999, ConfirmPromptState.Outcome.approved), (12.0, .elapsed), (15.0, .elapsed)] {
            let engine = OverlayStageEngine()
            engine.presentConfirm(id: "first", anchorCG: .zero, text: "Share", durationMS: 2000, nowSec: 10)
            XCTAssertEqual(engine.resolveConfirm(id: "first", approved: true, nowSec: instant), expected)
            XCTAssertEqual(engine.confirmState(id: "first")?.allowsAction, instant < 12)
            XCTAssertNil(engine.resolveConfirm(id: "first", approved: true, nowSec: instant))
            engine.presentConfirm(id: "second", anchorCG: .zero, text: "Send", durationMS: 2000, nowSec: 16)
            XCTAssertNil(engine.resolveConfirm(id: "first", approved: true, nowSec: 16.1))
            XCTAssertEqual(engine.confirmState(id: "second")?.outcome, .waiting)
        }
    }

    func testCardCantUndoTimeoutOrCancellation() async throws {
        for expired in [true, false] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let obs = c.publishFreshFixtureObservation()
            c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "review", op: .ready, kind: .hotkey,
                sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: "review")))
            for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(10)) }
            let id = try XCTUnwrap(c.activeConfirm?.id)
            if expired {
                c.overlayEngine.presentConfirm(id: id, anchorCG: .zero, text: "Quit", durationMS: 2000,
                                               nowSec: LiveClock.monotonicSeconds() - 2.01)
            } else {
                XCTAssertTrue(c.cancelConfirm())
            }
            c.approvePendingReview()
            XCTAssertNil(c.pendingReview)
            XCTAssertNil(c.actionTail, "A declined or expired review must not dispatch an action")
            XCTAssertFalse(c.overlayEngine.confirmState(id: id)?.allowsAction ?? true)
            XCTAssertEqual(c.taskLabel, expired ? "Timed out" : "Review cancelled")
        }
    }

    func testOlderCardCannotAnswerNewReviewAndCurrentApprovalOnlyDispatchesOnce() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        func request(_ n: UInt64) async throws -> ActionReviewRequest {
            let obs = c.publishFreshFixtureObservation()
            let id = "quit-\(n)"
            c.handleIncomingUpdate(CommandUpdate(sequenceID: n, commandID: id, op: .ready, kind: .hotkey,
                sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: id)))
            for _ in 0..<100 where c.activeConfirm?.id != id { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(c.activeConfirm?.id, id)
            return try XCTUnwrap(c.pendingReview)
        }
        let first = try await request(1)
        c.denyPendingReview(expected: first)
        let second = try await request(2)
        c.approvePendingReview(expected: first)
        c.denyPendingReview(expected: first)
        XCTAssertEqual(c.pendingReview, second)
        XCTAssertEqual(c.overlayEngine.confirmState(id: second.commandID)?.outcome, .waiting)
        XCTAssertNil(c.actionTail)
        c.approvePendingReview(expected: second)
        let action = try XCTUnwrap(c.actionTail)
        XCTAssertNil(c.pendingReview)
        c.approvePendingReview(expected: second)
        XCTAssertEqual(action, c.actionTail)
        await action.value
    }
}

extension ReviewDeadlineTests {
    func testSpokenYesCannotAnswerAnUnpresentedReviewWithAReusedID() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        let id = "shortcut"
        c.overlayEngine.presentConfirm(id: id, anchorCG: .zero, text: "Previous turn", durationMS: 5000)
        XCTAssertEqual(c.overlayEngine.resolveConfirm(id: id, approved: true), .approved)
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: id, op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: id)))
        let pending = try XCTUnwrap(c.pendingReview)
        XCTAssertNil(c.activeConfirm)
        c.handleFinalTranscript(TranscriptUtterance(itemID: "answer", text: "Yes", words: [], isFinal: true,
                                                    speechOnsetNS: 10, completedNS: 20))
        XCTAssertNil(c.actionTail)
        XCTAssertEqual(c.pendingReview, pending)
    }

    func testApprovedShortcutWhoseTargetChangedAnswersTheProviderWithoutActing() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        defer { c.stopSession() }
        try await adapter.ensureConnected()
        c.submitOrSteerPrompt("Close the current document")
        for _ in 0..<100 where socket.sentJSONObjects().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        adapter.playReply("resp", [("win", "key", ["keys": "cmd+w"])])
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(10)) }
        let review = try XCTUnwrap(c.pendingReview)
        let changed = c.publishFreshFixtureObservation(signature: "another document")
        XCTAssertFalse(review.sourceObservation.matchesLiveTarget(changed))
        XCTAssertTrue(c.handleConfirmTabKey())
        func replies() -> [String] {
            socket.sentJSONObjects().flatMap { $0["input"] as? [[String: Any]] ?? [] }
                .filter { $0["call_id"] as? String == "win" }.compactMap { $0["output"] as? String }
        }
        for _ in 0..<100 where replies().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(c.actionTail)
        XCTAssertNil(c.pendingReview)
        XCTAssertEqual(replies().count, 1)
        XCTAssertTrue(replies().first?.contains("target_moved_or_content_changed") == true)
    }
}

import XCTest
@testable import ClankerCore

@MainActor
final class ReviewInterruptionTests: XCTestCase {
    func testStopDisarmsEverySurfaceBeforeTheNextFrame() async throws {
        for reason in [InterruptionReason.stopButton, .stopShortcut] {
            let controller = try await reviewing()
            controller.triggerPhysicalTakeover(reason: reason)
            XCTAssertNil(controller.pendingReview)
            XCTAssertFalse(controller.handleConfirmTabKey())
            XCTAssertNotEqual(controller.overlayEngine.confirmState(id: "pending")?.outcome, .waiting)
            XCTAssertFalse(controller.frame.snapshot.confirms.contains { $0.outcome == .waiting })
            XCTAssertNil(controller.actionTail)
        }
    }

    func testEscapeOnPresentedReviewDeclinesItOnceAndNextEscapeStillStops() async throws {
        let controller = try await reviewing()
        defer { controller.stopSession() }
        // Native monitors cancel the drawn prompt before forwarding the key.
        controller.overlayEngine.resolveConfirm(approved: false)
        controller.triggerPhysicalTakeover(reason: .escapeKey)
        XCTAssertFalse(controller.wasStoppedByUser)
        XCTAssertNil(controller.pendingReview)
        XCTAssertNil(controller.actionTail)
        controller.triggerPhysicalTakeover(reason: .escapeKey)
        XCTAssertTrue(controller.wasStoppedByUser)
    }

    private func reviewing() async throws -> LiveCompanionController {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "pending", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "pending")))
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(c.overlayEngine.confirmState(id: "pending")?.outcome, .waiting)
        return c
    }

    func testRejectedCreateDoesNotSwallowTheNextRequest() async throws {
        let c = LiveCompanionController()
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        c.setModelAdapter(adapter)
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        func send(_ command: String) async {
            await adapter.submitInstruction(command, observation: obs, frame: nil, deicticCrop: nil,
                                            steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        }
        await send("first-rejected-8961")
        let count = ws.sentJSONObjects().count
        XCTAssertTrue(adapter.isBusy)
        adapter.handleServerEventJSON(#"{"type":"error","error":{"code":"validation_error","param":"input[0].content","message":"untrusted detail"}}"#)
        for _ in 0..<40 where c.isSessionRunning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(adapter.isBusy)
        XCTAssertFalse(c.isSessionRunning)
        await send("second-fresh-3206")
        XCTAssertEqual(ws.sentJSONObjects().count, count + 1)
        XCTAssertFalse(String(describing: ws.sentJSONObjects().last).contains("first-rejected-8961"))
        XCTAssertTrue(String(describing: ws.sentJSONObjects().last).contains("second-fresh-3206"))
        await adapter.disconnect()
    }
}

extension ReviewInterruptionTests {
    func testValidationOnPreloadOrActiveReplyCannotEndARealRequest() async throws {
        let c = LiveCompanionController()
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        c.setModelAdapter(adapter)
        let obs = c.publishFreshFixtureObservation()
        let error = #"{"type":"error","error":{"code":"validation_error","param":"private-data"}}"#
        await adapter.warmUp()
        XCTAssertEqual(adapter.pendingPreloads.count, 1)
        adapter.handleServerEventJSON(error)
        XCTAssertTrue(adapter.pendingPreloads.isEmpty)
        await adapter.submitInstruction("one", observation: obs, frame: nil, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"active"}}"#)
        adapter.handleServerEventJSON(error)
        XCTAssertEqual(adapter.activeResponseID, "active")
        XCTAssertTrue(adapter.isBusy)
        XCTAssertEqual(OpenAIResponsesWebSocketAdapter.validationField("private-data"), "unknown")
        XCTAssertEqual(OpenAIResponsesWebSocketAdapter.validationField("input[2].nested"), "input")
        await adapter.disconnect()
    }

    func testSpokenAnswerBelongsToExistingRequestAndCountsOnlyPresentedReviews() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.startVoiceReviewCount(spoken: true)
        let original = try XCTUnwrap(c.voiceReviewCount?.id)
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "pending", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "pending")))
        XCTAssertEqual(c.voiceReviewCount?.policy, 0)
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        c.handleFinalTranscript(TranscriptUtterance(itemID: "decline", text: "no", words: [], isFinal: true,
                                                    speechOnsetNS: 10, completedNS: 20))
        XCTAssertEqual(c.voiceReviewCount?.summary, "voice request=\(original) policy=1 tool=0")
        c.triggerPhysicalTakeover(reason: .stopButton)
        XCTAssertNil(c.voiceReviewCount)
    }
}

extension ReviewInterruptionTests {
    func testPassiveClickDoesNotDispatchAnAlreadyManuallyClickedAction() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "send", op: .ready, kind: .click,
            sourceFrameID: obs.frameID, payload: CommandPayload(points: [CGPoint(x: 0.2, y: 0.4)], targetLabel: "Send", toolCallID: "send")))
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        c.cursorLog.record(pointCG: try XCTUnwrap(c.activeConfirm?.anchorCG))
        c.triggerPhysicalTakeover(reason: .physicalClick)
        XCTAssertFalse(c.overlayEngine.confirmState(id: "send")?.allowsAction ?? false)
        XCTAssertNil(c.pendingReview)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(c.actionTail)
    }
}

import XCTest
@testable import ClankerCore

@MainActor
final class SpokenTurnBoundaryTests: XCTestCase {
    private func say(_ text: String, to c: LiveCompanionController) {
        let now = LiveClock.monotonicNanoseconds()
        c.handleSpeechOnset(atMonotonicNS: now)
        c.handleFinalTranscript(TranscriptUtterance(itemID: UUID().uuidString, text: text, words: [], isFinal: true,
                                                    speechOnsetNS: now, completedNS: now))
    }

    func testAnswerAtSpeechOnsetBelongsToTheVisibleReview() async throws {
        for (answer, decision) in [("Go ahead.", ConfirmPromptState.Outcome.approved), ("Cancel", .cancelled)] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let obs = c.publishFreshFixtureObservation()
            c.lastVoiceSubmit = ("Close the document", LiveClock.monotonicNanoseconds(), nil, false)
            c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "close", op: .ready, kind: .hotkey,
                sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "review")))
            let visible = await waitUntil { c.activeConfirm != nil }
            XCTAssertTrue(visible)
            say(answer, to: c)
            XCTAssertNil(c.pendingVoiceContinuation)
            XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, decision)
            XCTAssertFalse(c.lastVoiceSubmit?.text.contains(answer) == true)
        }
    }

    func testStopDuringContinuationCancelsInsteadOfResubmittingAndOrdinarySpeechStillJoins() {
        for stop in [true, false] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.lastVoiceSubmit = ("Show tomorrow", LiveClock.monotonicNanoseconds(), nil, false)
            say(stop ? "Stop now!" : "in London", to: c)
            XCTAssertNil(c.pendingVoiceContinuation)
            if stop {
                XCTAssertFalse(c.isSessionRunning)
                XCTAssertNil(c.lastVoiceSubmit)
                XCTAssertTrue(c.stoppedByUser)
            } else {
                XCTAssertEqual(c.lastVoiceSubmit?.text, "Show tomorrow in London")
            }
        }
    }

    func testMissingReadbackIsNotAConfirmedNavigation() async {
        for changed in [true, false] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "next"
            let r = ComputahActionReceipt(ok: true, commandID: "next", toolCallID: "next", method: "act",
                                          elapsedMS: 1, effectKind: "unverifiable")
            let receipts = c.receipts()
            await c.replyWithScreen(r, callID: "next", epoch: c.coordinator.stateEpoch, kind: "hotkey", observedChange: changed)
            XCTAssertEqual(c.issue?.kind, changed ? nil : .navigationUnconfirmed)
            XCTAssertEqual(receipts.get(), [r])
            XCTAssertNil(c.actionTail)
        }
    }
}

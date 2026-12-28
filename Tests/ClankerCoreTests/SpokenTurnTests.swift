import XCTest
@testable import ClankerCore

/// Spoken answers to review cards, spoken cancellation/continuations, and turn boundaries.
@MainActor
final class SpokenTurnTests: XCTestCase {
    private func asking(_ body: (LiveCompanionController) async throws -> Void) async throws {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        defer { c.stopSession() }
        c.isSessionRunning = true
        let obs = c.publishFreshFixtureObservation()
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "close", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "close")))
        let shown = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(shown)
        try await body(c)
    }

    private func say(_ text: String, to c: LiveCompanionController, startedSecondsAgo: Double = 0) {
        let now = LiveClock.monotonicNanoseconds() - UInt64(startedSecondsAgo * 1e9)
        c.handleSpeechOnset(atMonotonicNS: now)
        c.handleFinalTranscript(TranscriptUtterance(itemID: UUID().uuidString, text: text, words: [], isFinal: true,
                                                    speechOnsetNS: now, completedNS: now))
    }

    // MARK: Spoken Review Answers

    func testFailedOrEmptyRecognitionCannotAuthorizeAPartialYes() async throws {
        let ear = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        for ending in [#""type":"conversation.item.input_audio_transcription.failed""#,
                       #""type":"conversation.item.input_audio_transcription.completed","transcript":"""#] {
            try await asking { c in
                if ending.contains("failed") {
                    c.readAnswerOverride = { _, _ in .yes }
                    say("That works for me", to: c)
                    XCTAssertNotNil(c.cardReading)
                }
                ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"yes"}"#)
                let recovered = try XCTUnwrap(ear.handleServerEventJSON(#"{"item_id":"a",\#(ending)}"#))
                XCTAssertEqual(recovered.text, "yes")
                c.handleFinalTranscript(recovered)
                XCTAssertNil(c.cardReading)
                XCTAssertEqual(c.issue?.kind, .notHeard)
                XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .waiting)
                say("Cancel", to: c)
                XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .cancelled)
            }
        }
    }

    func testOnlyConfirmedSilenceReleasesAHeldRequest() throws {
        let ear = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        let c = LiveCompanionController(deltaIntervalMS: 0)
        defer { c.stopSession() }
        c.pendingVoiceContinuation = ("Open Calendar", nil)
        let failure = try XCTUnwrap(ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"f"}"#))
        c.handleFinalTranscript(failure)
        XCTAssertFalse(c.isSessionRunning)
        XCTAssertNil(c.pendingVoiceContinuation)
        XCTAssertEqual(c.issue?.kind, .notHeard)

        c.pendingVoiceContinuation = ("Open Notes", nil)
        ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"w","delta":" "}"#)
        let empty = try XCTUnwrap(ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"w","transcript":""}"#))
        c.handleFinalTranscript(empty)
        XCTAssertEqual(c.lastVoiceSubmit?.text, "Open Notes")
    }

    func testRecoveredPartialCanStopButCannotStartWork() throws {
        let ear = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        let c = LiveCompanionController(deltaIntervalMS: 0)
        defer { c.stopSession() }
        func fail(_ text: String) throws {
            ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"b","delta":"\#(text)"}"#)
            let partial = try XCTUnwrap(ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"b"}"#))
            c.handleFinalTranscript(partial)
        }
        try fail("Open the calendar")
        XCTAssertFalse(c.isSessionRunning)
        XCTAssertNil(c.lastVoiceSubmit)
        c.isSessionRunning = true
        try fail("Stop")
        XCTAssertTrue(c.stoppedByUser)
    }

    func testEverydayWordsAnswerTheCard() async throws {
        for (words, outcome) in [("Oh yeah, I approve it.", ConfirmPromptState.Outcome.approved), ("Yeah, yeah, go ahead.", .approved),
                                 ("Yes please, do it", .approved), ("Okay, sounds good", .approved), ("No problem, go ahead", .approved),
                                 ("No no, don’t do that", .cancelled), ("Nah, not now", .cancelled)] {
            try await asking { c in
                say(words, to: c)
                XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, outcome, words)
                let settled = await waitUntil { c.pendingReview == nil }
                XCTAssertTrue(settled)
                await c.actionTail?.value
                XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, outcome == .approved ? 1 : 0, words)
            }
        }
    }

    func testWordsThatArentAClearYesNeverApproveOnTheirOwn() {
        for words in ["Yes, but change the title first", "Yeah, no", "Is that okay?", "Okay, delete it", "I approve of the weather", "Sure, if Sam agrees", "um"] {
            XCTAssertEqual(SpokenAnswer.read(words, card: "Send the draft to Sam"), .unclear, words)
        }
        XCTAssertEqual(SpokenAnswer.read("Yeah, send it", card: "Send the draft to Sam"), .yes)
        XCTAssertEqual(SpokenAnswer.read("Okay, don't send it", card: "Send the draft to Sam"), .unclear)
    }

    func testOtherWordsAreReadByTheSmallModelAndOnlyAClearYesActs() async throws {
        for (words, reading, acts) in [("Yeah that one works for me", SpokenAnswer.yes, true), ("Evet, gönder gitsin", .yes, true),
                                       ("Yes but change the title", .yes, false), ("I'd rather you left it", .no, false),
                                       ("What does it say", .unclear, false), ("Let's roll", nil, false)] as [(String, SpokenAnswer?, Bool)] {
            try await asking { c in
                c.readAnswerOverride = { _, _ in reading }
                say(words, to: c)
                let settled = await waitUntil { c.pendingReview == nil }
                XCTAssertTrue(settled, words)
                await c.actionTail?.value
                XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, acts ? 1 : 0, words)
            }
        }
    }

    func testMoreWordsBeforeTheReadingIsBackAreOneAnswer() async throws {
        try await asking { c in
            let heard = TestBox<[String]>([])
            c.readAnswerOverride = { said, _ in
                heard.mutate { $0.append(said) }
                try? await Task.sleep(for: .milliseconds(25))
                return said.contains("hang on") ? .no : .yes
            }
            say("Yeah that one works", to: c)
            say("hang on", to: c)
            let settled = await waitUntil { c.pendingReview == nil }
            XCTAssertTrue(settled)
            try await Task.sleep(for: .milliseconds(35))
            XCTAssertTrue(heard.get().contains("Yeah that one works hang on"))
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, 0)
        }
    }

    func testAYesBegunBeforeTheCardWasUpDoesNotApproveIt() async throws {
        try await asking { c in
            say("Yeah, go ahead", to: c, startedSecondsAgo: 5)
            XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .waiting)
            say("Yeah, go ahead", to: c)
            XCTAssertEqual(c.overlayEngine.confirmState(id: "close")?.outcome, .approved)
        }
    }

    // MARK: Spoken Cancellation & Turn Boundaries

    func testOnlyAnUnqualifiedCancelWithdrawsHeldSpeech() {
        for text in ["Cancel.", "cancel tomorrow’s meeting", "don't cancel"] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            let now = LiveClock.monotonicNanoseconds()
            c.lastVoiceSubmit = ("Check the schedule", now, nil, false)
            c.handleSpeechOnset(atMonotonicNS: now)
            XCTAssertNotNil(c.pendingVoiceContinuation)
            c.handleFinalTranscript(.init(itemID: "follow-up", text: text, words: [], isFinal: true,
                                          speechOnsetNS: now, completedNS: now))
            XCTAssertNil(c.pendingVoiceContinuation)
            if text == "Cancel." {
                XCTAssertTrue(c.stoppedByUser)
                XCTAssertNil(c.lastVoiceSubmit)
            } else {
                XCTAssertEqual(c.lastVoiceSubmit?.text, "Check the schedule \(text)")
            }
        }
    }

    func testStoppingDuringAReviewNeverSendsOrTimesALateDenial() async {
        let (screen, c, adapter, socket) = await ResilienceDesktop.makeController(names: ["Draft", "Inbox"])
        c.defaultConfirmDurationMS = 60
        c.displayDescriptorsOverride = []
        c.fixtureDesktopContext = "Private documents"
        await startTask(c, "Organize these documents", on: socket)
        adapter.playReply("review", [("close", "key", ["keys": "cmd+w"])])
        let appeared = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(appeared)
        c.stopSession()
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertNil(c.activeConfirm)
        XCTAssertNil(c.pendingReview)
        XCTAssertNil(c.pendingStep)
        XCTAssertFalse(answered(socket, "close"))
        XCTAssertTrue(screen.get().attempts.isEmpty)
        await c.stopLiveSession()
        await adapter.disconnect()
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
}

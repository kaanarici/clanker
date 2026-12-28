import XCTest
@testable import ClankerCore

/// Emits words the way a live transcriber does: partials while someone talks, then the finished sentence.
private final class ScriptedTranscriber: StreamingTranscriber, @unchecked Sendable {
    let backend: TranscriptionBackendKind = .offlineStub
    private var onDelta: (@Sendable (TranscriptUtterance) -> Void)?
    private var onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    func setHandlers(onDelta: (@Sendable (TranscriptUtterance) -> Void)?, onFinal: (@Sendable (TranscriptUtterance) -> Void)?) {
        self.onDelta = onDelta; self.onFinal = onFinal
    }
    func start() async throws {}
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {}
    func commitTurn(endedAtMonotonicNS: UInt64) async {}
    func stop() async {}
    private func words(_ text: String, final: Bool) -> TranscriptUtterance {
        let now = LiveClock.monotonicNanoseconds()
        return TranscriptUtterance(itemID: "speech", text: text, words: [], isFinal: final, speechOnsetNS: now, completedNS: now)
    }
    func hear(_ text: String) { onDelta?(words(text, final: false)) }
    func finish(_ text: String) { onFinal?(words(text, final: true)) }
}

@MainActor
final class LiveSteeringTests: XCTestCase {
    private func working() async throws
        -> (LiveCompanionController, ScriptedTranscriber, MockLiveWebSocketTransport, OpenAIResponsesWebSocketAdapter) {
        let ws = MockLiveWebSocketTransport(), voice = ScriptedTranscriber()
        let model = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: model, transcriber: voice)
        try await model.ensureConnected()
        await startTask(c, "Tidy up the list", on: ws)
        return (c, voice, ws, model)
    }
    private let click: (id: String, name: String, args: [String: Any]) = ("c", "click", ["x": 0.9, "y": 0.1])
    private func clicked(_ c: LiveCompanionController, _ id: String = "c", within s: Double = 5) async -> Bool {
        await waitUntil(s) { c.fixtureDriver.executedToolCallIDs == [id] }
    }
    /// The click has reached its turn and is parked behind the hold; nothing but the hold keeps it from landing.
    private func parked(_ c: LiveCompanionController) async -> Bool { await waitUntil(5) { c.actionsHeldForSpeech == 1 } }
    private func output(_ ws: MockLiveWebSocketTransport, _ id: String) -> String? { toolOutputs(ws, id).first }

    /// The point of it all: "no, the other one" stops the next click while the words are still coming.
    func testACorrectionStopsTheNextActionBeforeTheSentenceIsFinished() async throws {
        let (c, voice, ws, model) = try await working()
        defer { c.stopSession() }
        voice.hear("no the")
        let held = await waitUntil(1) { c.isHeldForSpeech }
        XCTAssertTrue(held)
        model.playReply("r1", [click])
        let waiting = await parked(c)
        XCTAssertTrue(waiting)
        XCTAssertTrue(c.fixtureDriver.executedToolCallIDs.isEmpty, "the click must not land mid-correction")
        XCTAssertTrue(c.isSessionRunning, "the task itself keeps going")
        c.taskLabel = "Tidying the list"
        voice.finish("No, the other one.")
        let noted = await waitUntil(1) { c.taskLabel == "Changing that" }
        XCTAssertTrue(noted, c.taskLabel)
        let answeredOld = await waitUntil(3) { answered(ws, "c") }
        XCTAssertTrue(answeredOld)
        XCTAssertTrue(c.fixtureDriver.executedToolCallIDs.isEmpty)
        XCTAssertTrue(output(ws, "c")?.contains("changed_by_user") == true, output(ws, "c") ?? "no output")
        let sent = ws.sentMessages
        let words = try XCTUnwrap(sent.firstIndex { $0.contains("the other one") }), result = try XCTUnwrap(sent.firstIndex { $0.contains("corrected the task first") })
        XCTAssertLessThanOrEqual(words, result, "the model hears the correction no later than the dropped step")
        // The next step, planned with the correction, runs normally.
        model.playReply("r2", [("c2", "click", ["x": 0.9, "y": 0.1])])
        let landed = await clicked(c, "c2")
        XCTAssertTrue(landed)
    }

    func testSayingMmHmWhileItWorksAddsNothingToTheTask() async throws {
        let (c, voice, ws, model) = try await working()
        defer { c.stopSession() }
        model.playReply("r1", [click], complete: false)
        let landed = await clicked(c)
        XCTAssertTrue(landed)
        voice.finish("Mm-hm, okay great.")
        c.submitOrSteerPrompt("Also add milk.")
        let added = await waitUntil(3) { ws.sentMessages.contains { $0.contains("Also add milk") } }
        XCTAssertTrue(added)
        XCTAssertFalse(ws.sentMessages.contains { $0.contains("okay great") })
        XCTAssertTrue(c.isSessionRunning)
    }

    func testAnAdditionNeverPausesTheWork() async throws {
        let (c, voice, ws, model) = try await working()
        defer { c.stopSession() }
        c.steerNoteDuration = .milliseconds(80)
        c.taskLabel = "Tidying the list"
        voice.hear("also add the")
        model.playReply("r1", [click], complete: false)
        let landed = await clicked(c)
        XCTAssertTrue(landed)
        XCTAssertFalse(c.isHeldForSpeech)
        voice.finish("Also add the milk.")
        let steered = await waitUntil(3) { ws.sentMessages.contains { $0.contains("response.steer") && $0.contains("milk") } }
        XCTAssertTrue(steered)
        XCTAssertEqual(c.taskLabel, "Adding that")
        let titleBack = await waitUntil(3) { c.taskLabel == "Tidying the list" }
        XCTAssertTrue(titleBack, c.taskLabel)
    }

    func testWorkResumesAsSoonAsTheNextWordShowsItWasNoCorrection() async throws {
        let (c, voice, _, model) = try await working()
        defer { c.stopSession() }
        voice.hear("don't")
        let held = await waitUntil(1) { c.isHeldForSpeech }
        XCTAssertTrue(held)
        model.playReply("r1", [click])
        voice.hear("don't forget to")
        let landed = await clicked(c, within: 1)
        XCTAssertTrue(landed, "the finished sentence hasn't come yet, and isn't needed")
    }

    func testWaitHoldsUntilGoOnAndNeitherCostsAModelTurn() async throws {
        let (c, voice, ws, model) = try await working()
        defer { c.stopSession() }
        let sent = ws.sentMessages.count
        voice.hear("wait")
        voice.finish("Wait.")
        let paused = await waitUntil(1) { c.taskLabel.hasPrefix("Paused") }
        XCTAssertTrue(paused)
        model.playReply("r1", [click], complete: false)
        let waiting = await parked(c)
        XCTAssertTrue(waiting)
        XCTAssertTrue(c.fixtureDriver.executedToolCallIDs.isEmpty)
        voice.hear("go on")
        voice.finish("Go on.")
        let landed = await clicked(c)
        XCTAssertTrue(landed)
        XCTAssertFalse(c.taskLabel.hasPrefix("Paused"))
        XCTAssertEqual(ws.sentMessages.count, sent, "neither word is sent to the model")
    }

    func testAMisheardCorrectionThatNeverFinishesLetsTheWorkCarryOn() async throws {
        let (c, voice, _, model) = try await working()
        c.speechHoldGraceNS = 150_000_000
        defer { c.stopSession() }
        voice.hear("no")
        let held = await waitUntil(0.5) { c.isHeldForSpeech }
        XCTAssertTrue(held)
        model.playReply("r1", [click])
        let landed = await clicked(c)
        XCTAssertTrue(landed)
        XCTAssertFalse(c.isHeldForSpeech)
    }

    func testStopStillEndsEverythingWhilePaused() async throws {
        let (c, voice, _, model) = try await working()
        defer { c.stopSession() }
        voice.hear("wait"); voice.finish("Wait.")
        let paused = await waitUntil(2) { c.isHeldForSpeech }
        XCTAssertTrue(paused)
        model.playReply("r1", [click])
        let waiting = await parked(c)
        XCTAssertTrue(waiting)
        let action = c.actionTail
        XCTAssertNotNil(action)
        voice.finish("Stop.")
        let stopped = await waitUntil(2) { !c.isSessionRunning }
        XCTAssertTrue(stopped)
        XCTAssertFalse(c.isHeldForSpeech)
        await action?.value
        XCTAssertEqual(c.actionsHeldForSpeech, 0)
        XCTAssertTrue(c.fixtureDriver.executedToolCallIDs.isEmpty)
    }

    func testPoliteStopWhilePausedCancelsTheParkedAction() async throws {
        let (c, voice, _, model) = try await working()
        defer { c.stopSession() }
        voice.finish("Wait.")
        let paused = await waitUntil { c.isHeldForSpeech }
        XCTAssertTrue(paused)
        model.playReply("r1", [click])
        let waiting = await parked(c)
        XCTAssertTrue(waiting)
        voice.finish("Okay, Clanker, please stop now.")
        let stopped = await waitUntil(1) { !c.isSessionRunning }
        XCTAssertTrue(stopped)
        XCTAssertTrue(c.fixtureDriver.executedToolCallIDs.isEmpty)
    }

    func testCuesReadTheWayPeopleTalk() {
        for s in ["no", "No, the other one", "actually make it blue", "um no not that", "open the red one instead", "wait, not Safari",
                  "scratch that", "I meant Tuesday", "Oh sorry, never mind", "don’t send it", "stop, go back",
                  "okay stop it", "OK, no, the other one"] {
            XCTAssertEqual(SpokenCue.read(s), .correct, s)
        }
        for s in ["wait", "Hold on.", "wait wait", "one second", "um, hang on"] { XCTAssertEqual(SpokenCue.read(s), .pause, s) }
        for s in ["go on", "Okay, go ahead.", "okay, go on", "Continue"] { XCTAssertEqual(SpokenCue.read(s), .resume, s) }
        for s in ["", "okay", "also add milk", "and then close Notes", "no problem", "No worries, take your time", "wait for the page to load",
                  "nobody told me", "don't forget the milk", "don't stop", "that's great", "make the title bigger", "now open Safari",
                  "do not cancel the timer", "note the number"] {
            XCTAssertEqual(SpokenCue.read(s), .none, s)
        }
    }

    func testNodsAreNotInstructions() {
        for s in ["Mm-hm.", "uh-huh", "Okay.", "Okay, great.", "yeah, got it", "Thank you!"] { XCTAssertTrue(SpokenCue.isNod(s), s) }
        for s in ["", "yes, the blue one", "great, now close it", "okay go back", "good morning Sam", "right click it"] { XCTAssertFalse(SpokenCue.isNod(s), s) }
    }
}

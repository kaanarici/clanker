import XCTest
@testable import ClankerCore

/// What is said is heard once, belongs to the right task, and stops counting when it is taken back.
@MainActor
final class EverySentenceCountsTests: XCTestCase {
    private func working(_ task: String? = "Tidy up the list") async throws -> (LiveCompanionController, MockLiveWebSocketTransport, OpenAIResponsesWebSocketAdapter) {
        let ws = MockLiveWebSocketTransport()
        let model = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: model, transcriber: OfflineStubTranscriber())
        try await model.ensureConnected()
        if let task { await startTask(c, task, on: ws) }
        return (c, ws, model)
    }

    private func finish(_ text: String, to c: LiveCompanionController, began: UInt64 = LiveClock.monotonicNanoseconds()) {
        c.handleFinalTranscript(TranscriptUtterance(itemID: UUID().uuidString, text: text, words: [], isFinal: true, speechOnsetNS: began, completedNS: began))
    }

    func testWordsTakenBackWithEscOrMuteNeverStartATask() async throws {
        for mute in [false, true] {
            let (c, ws, _) = try await working(mute ? nil : "Tidy up the list")
            defer { c.stopSession() }
            c.voiceState = .listening
            c.isUserSpeaking = true
            // Mid-word: the meter has heard no pause yet.
            for _ in 0..<12 { c.audioPipeline.ingestFloatSamples((0..<480).map { 0.25 * sin(2 * .pi * 520 * Float($0) / 24_000) }) }
            XCTAssertTrue(c.audioPipeline.meter.isSpeaking)
            let began = LiveClock.monotonicNanoseconds()
            if mute { c.toggleMicMute() } else { c.triggerPhysicalTakeover(reason: .escapeKey) }
            c.isUserSpeaking = false
            c.audioPipeline.meter.stopSpeaking()
            let turns = modelTurnCount(ws)
            finish("Send it to Bob", to: c, began: began)
            try await Task.sleep(for: .milliseconds(25))
            XCTAssertFalse(c.isSessionRunning, mute ? "muted" : "Esc")
            XCTAssertEqual(modelTurnCount(ws), turns)
            // What is said after it counts again.
            c.isUserSpeaking = false
            finish("Open Notes", to: c)
            XCTAssertTrue(c.isSessionRunning)
        }
    }

    func testSpeakingAgainAfterAddingADetailKeepsTheTask() async throws {
        let (c, _, model) = try await working()
        defer { c.stopSession() }
        XCTAssertTrue(model.isBusy)
        finish("Use my work email", to: c)
        c.handleSpeechOnset()
        XCTAssertTrue(c.isSessionRunning)
        XCTAssertNil(c.pendingVoiceContinuation)
        XCTAssertTrue(c.taskText?.contains("Tidy up the list") == true, c.taskText ?? "none")
    }

    func testAPausedSentenceIsSentWholeHoweverLateItsEndArrives() async throws {
        for tail in ["and go to GitHub", ""] {
            let (c, _, _) = try await working(nil)
            defer { c.stopSession() }
            c.continuationFlushDelay = .milliseconds(120)
            finish("Open Safari", to: c)
            c.handleSpeechOnset()
            XCTAssertEqual(c.pendingVoiceContinuation?.text, "Open Safari")
            c.handleSpeechEnd(LiveClock.monotonicNanoseconds())
            try await Task.sleep(for: .milliseconds(45))
            XCTAssertFalse(c.isSessionRunning, "half a request must not go out alone")
            finish(tail, to: c)
            XCTAssertEqual(c.taskText, tail.isEmpty ? "Open Safari" : "Open Safari and go to GitHub")
        }
    }

    func testUnansweredLocalSpeechCannotActLaterOrReleaseHalfARequest() async {
        // No microphone or service required. An unopened recognizer never answers commitTurn.
        for held in [false, true] {
            let c = LiveCompanionController(transcriber: AppleOnDeviceTranscriber())
            defer { c.stopSession() }
            c.continuationFlushDelay = .milliseconds(20)
            if held { c.pendingVoiceContinuation = ("Open Safari", nil) }
            let began = LiveClock.monotonicNanoseconds()
            c.handleSpeechEnd(began + 1)
            await c.continuationFlushTask?.value
            XCTAssertFalse(c.wordsComing)
            XCTAssertEqual(c.issue?.kind, .notHeard)
            XCTAssertNil(c.pendingVoiceContinuation)
            finish("Open Calendar", to: c, began: began)
            XCTAssertFalse(c.isSessionRunning)
            finish("Open Notes", to: c)
            XCTAssertEqual(c.taskText, "Open Notes")
            XCTAssertNil(c.issue)
        }
    }

    /// Slow to connect, like the first second of a real session.
    private final class SlowEar: StreamingTranscriber, @unchecked Sendable {
        let backend = TranscriptionBackendKind.gptLiveTranscribe
        let connected = TestBox(false), heard = TestBox<[String]>([])
        func setHandlers(onDelta: (@Sendable (TranscriptUtterance) -> Void)?, onFinal: (@Sendable (TranscriptUtterance) -> Void)?) {}
        func start() async throws { while !connected.get() { try await Task.sleep(for: .milliseconds(5)) }; heard.mutate { $0.append("start") } }
        func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async { heard.mutate { $0.append("audio \(chunk.sequence)") } }
        func commitTurn(endedAtMonotonicNS: UInt64) async { heard.mutate { $0.append("commit") } }
        func stop() async { heard.mutate { $0.append("stop") } }
    }

    private func chunk(_ n: Int) -> AudioChunk {
        AudioChunk(sequence: UInt64(n), captureMonotonicNS: LiveClock.monotonicNanoseconds(), sampleRate: 24_000, pcm16Data: Data(repeating: UInt8(n), count: 960), isSpeech: true)
    }

    func testTheFirstWordsWaitForTheConnectionAndTheLastOnesForTheButton() async throws {
        let ear = SlowEar()
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: ear)
        c.voiceState = .listening
        c.openEar()
        for n in 1...3 { c.audioPipeline.onAudioChunk?(chunk(n), n == 1) }
        c.audioPipeline.onSpeechEnd?(LiveClock.monotonicNanoseconds())
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(ear.heard.get(), [])
        ear.connected.set(true)
        let first = await waitUntil { ear.heard.get() == ["start", "audio 1", "audio 2", "audio 3", "commit"] }
        XCTAssertTrue(first, "\(ear.heard.get())")
        finish("Open Safari", to: c)

        // Off in the middle of a word: that sentence is finished, and only then is the line closed.
        ear.heard.set([])
        c.isUserSpeaking = true
        c.audioPipeline.onAudioChunk?(chunk(4), true)
        c.toggleVoice()
        XCTAssertFalse(c.isUserSpeaking)
        let committed = await waitUntil { ear.heard.get() == ["audio 4", "commit"] }
        XCTAssertTrue(committed, "\(ear.heard.get())")
        finish("and Notes", to: c)
        let closed = await waitUntil { ear.heard.get().last == "stop" }
        XCTAssertTrue(closed)
        c.stopSession()
    }

    /// Words said while a dropped connection is being replaced.
    func testTalkingOnThroughAReconnectLosesNothing() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        client.reconnectDelayNS = 15_000_000
        try await client.start()
        await client.appendAudioChunk(chunk(1), speechOnset: true)
        let before = ws.sentJSONObjects().count
        ws.close()
        for n in 2...25 {
            await client.appendAudioChunk(chunk(n), speechOnset: false)
            try await Task.sleep(for: .milliseconds(1))
        }
        await client.commitTurn(endedAtMonotonicNS: LiveClock.monotonicNanoseconds())
        let said = { ws.sentJSONObjects().dropFirst(before).compactMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.first } }.map(Int.init) }
        let all = await waitUntil(3) { said().count >= 25 }
        XCTAssertTrue(all)
        XCTAssertEqual(said(), Array(1...25))
        XCTAssertEqual(ws.sentJSONObjects().last?["type"] as? String, "input_audio_buffer.commit")
        await client.stop()
    }

    private final class Headset: AudioSource {
        let sampleRate = 24_000.0
        var onSamples: (([Float]) -> Void)?
        var onConfigurationChange: (() -> Void)?
        var isRunning = false
        let starts = TestBox(0), gone = TestBox(false)
        var whileOpening: (() -> Void)?
        func start() throws { starts.mutate { $0 += 1 }; whileOpening?(); if gone.get() { throw Microphone.NoInput() }; isRunning = true }
        func stop() { isRunning = false }
    }

    func testAHeadsetThatComesOrGoesKeepsTheMicrophoneOpen() async throws {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        defer { c.stopSession() }
        let mic = Headset()
        c.audioPipeline.makeSource = { mic }
        c.audioPipeline.mayListen = { true }
        c.audioPipeline.restartDelays = [0.01, 0.01]
        try c.audioPipeline.startMicrophone(playCue: false)
        c.voiceState = .listening
        mic.isRunning = false
        mic.onConfigurationChange?()
        let back = await waitUntil { mic.starts.get() == 2 }
        XCTAssertTrue(back)
        XCTAssertEqual(c.voiceState, .listening)
        // None left: say so instead of pretending to listen.
        mic.gone.set(true)
        mic.onConfigurationChange?()
        let told = await waitUntil { c.issue?.title == "Microphone disconnected" }
        XCTAssertTrue(told)
        XCTAssertEqual(c.voiceState, .unavailable)
    }

    /// Opening takes a moment, and in it the person turns the microphone off.
    func testAMicrophoneTurnedOffWhileItReopensStaysOff() async throws {
        for silent in [true, false] {
            let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
            defer { c.stopSession() }
            let mic = Headset(), pipeline = c.audioPipeline
            pipeline.makeSource = { mic }
            pipeline.mayListen = { true }
            pipeline.restartDelays = [0.01]
            pipeline.silentDeathSec = silent ? 0.03 : 60
            try pipeline.startMicrophone(playCue: false)
            mic.whileOpening = { pipeline.stopMicrophone(playCue: false) }
            if !silent { mic.onConfigurationChange?() }
            let again = await waitUntil { mic.starts.get() == 2 }
            XCTAssertTrue(again)
            let off = await waitUntil { !mic.isRunning }
            XCTAssertTrue(off, "still recording after it was turned off")
            try await Task.sleep(for: .milliseconds(90))
            XCTAssertFalse(mic.isRunning)
            XCTAssertEqual(mic.starts.get(), 2)
        }
    }

    func testAMicrophoneThatStopsDeliveringIsOpenedAgainAndThenReported() async throws {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        defer { c.stopSession() }
        let mic = Headset()
        c.audioPipeline.makeSource = { mic }
        c.audioPipeline.mayListen = { true }
        c.audioPipeline.silentDeathSec = 0.08
        try c.audioPipeline.startMicrophone(playCue: false)
        c.voiceState = .listening
        // A quiet room is not a dead microphone: regular zero frames past silentDeathSec keep it alive.
        for _ in 0..<6 {
            mic.onSamples?([Float](repeating: 0, count: 480))
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertEqual(mic.starts.get(), 1)
        c.audioPipeline.silentDeathSec = 0.04
        let again = await waitUntil(10) { mic.starts.get() == 3 }
        XCTAssertTrue(again, "nothing arrives, so it is opened again")
        let told = await waitUntil(10) { c.issue?.title == "Microphone disconnected" }
        XCTAssertTrue(told)
    }

    func testDelayedSpeechEndFromStopListeningDoesNotResurrectStoppedSession() async {
        let ear = SlowEar()
        ear.connected.set(true)
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: ear)
        c.voiceState = .listening
        c.isUserSpeaking = true
        // User toggles voice off (queuing async handleSpeechEnd), then immediately hits Stop before main queue drains.
        c.stopListening(playCue: false, finishing: true)
        c.stopSession()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(c.wordsComing, "queued speech-end from before stopSession must not flip wordsComing back on")
        XCTAssertFalse(ear.heard.get().contains("commit"), "stopped session must never commit the cancelled turn")
    }
}

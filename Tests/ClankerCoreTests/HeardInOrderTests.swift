import XCTest
@testable import ClankerCore

/// Everything said reaches the transcriber: every piece of audio, in order, and the end of the turn only after the last one.
@MainActor
final class HeardInOrderTests: XCTestCase {
    /// macOS hands the microphone over in bursts of about 100 ms, cut here into five pieces at once.
    func testBurstsOfAudioArriveInOrderAndTheTurnEndsAfterThem() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: client)
        try await client.start()
        let mic = DispatchQueue(label: "mic")
        func audio() -> [[String: Any]] { ws.sentJSONObjects().filter { ($0["type"] as? String)?.hasPrefix("input_audio_buffer") == true } }
        let baseCount = ws.sentMessages.count
        var said = 0
        for turn in 0..<20 {
            mic.sync {
                for _ in 0..<20 {
                    for _ in 0..<5 {
                        said += 1
                        let chunk = AudioChunk(sequence: UInt64(said), captureMonotonicNS: LiveClock.monotonicNanoseconds(), sampleRate: 24_000,
                                               pcm16Data: withUnsafeBytes(of: Int32(said).littleEndian) { Data($0) }, isSpeech: true)
                        c.audioPipeline.onAudioChunk?(chunk, false)
                    }
                    usleep(100)
                }
                c.audioPipeline.onSpeechEnd?(LiveClock.monotonicNanoseconds())
            }
            let expectedEvents = baseCount + (turn + 1) * 101
            _ = await waitUntil(3) { ws.sentMessages.count >= expectedEvents }
        }
        let order = audio().map { event -> Int in
            guard let data = (event["audio"] as? String).flatMap({ Data(base64Encoded: $0) }), data.count == 4 else { return -1 }
            return Int(data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        }
        let words = order.filter { $0 > 0 }
        let swapped = zip(words, words.dropFirst()).filter { $1 != $0 + 1 }.count
        var expected: [Int] = []
        for turn in 0..<20 { expected += Array(turn * 100 + 1...turn * 100 + 100) + [-1] }
        XCTAssertEqual(swapped, 0, "pieces out of place among \(words.count)")
        XCTAssertEqual(order, expected, "each turn ends after its own last piece")
        c.stopSession()
    }

    private func piece(_ n: Int, speech: Bool = true) -> AudioChunk {
        AudioChunk(sequence: UInt64(n), captureMonotonicNS: UInt64(n) * 20_000_000, sampleRate: 24_000, pcm16Data: Data(repeating: UInt8(n), count: 960), isSpeech: speech)
    }

    /// The voice connection lasts an hour at most, and networks blink. A sentence cut in half by it is said again on the next one.
    func testASentenceSurvivesADroppedConnection() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        client.reconnectDelayNS = 1_000_000
        let finals = TestBox<[String]>([])
        client.setHandlers(onDelta: nil, onFinal: { u in finals.mutate { $0.append(u.text) } })
        try await client.start()
        for n in 1...3 { await client.appendAudioChunk(piece(n, speech: false), speechOnset: false) }
        await client.appendAudioChunk(piece(4), speechOnset: true)
        await client.appendAudioChunk(piece(5), speechOnset: false)
        let before = ws.sentJSONObjects().count
        ws.close()
        let back = await waitUntil(3) { ws.connectCount == 2 && ws.sentJSONObjects().count >= before + 6 }
        XCTAssertTrue(back)
        await client.appendAudioChunk(piece(6), speechOnset: false)
        await client.commitTurn(endedAtMonotonicNS: 200_000_000)
        let again = ws.sentJSONObjects().dropFirst(before)
        XCTAssertEqual(again.first?["type"] as? String, "session.update")
        XCTAssertEqual(again.compactMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.first } }.map(Int.init), [1, 2, 3, 4, 5, 6],
                       "the whole sentence, from just before it began")
        XCTAssertEqual(again.last?["type"] as? String, "input_audio_buffer.commit")

        // Committed but unanswered when it drops: said again too. Answered: never twice.
        let committed = ws.sentJSONObjects().count
        ws.close()
        let third = await waitUntil(3) { ws.connectCount == 3 && ws.sentJSONObjects().count == committed + 8 }
        XCTAssertTrue(third, "\(ws.sentJSONObjects().count - committed)")
        client.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"i"}"#)
        client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"i","transcript":"open Safari"}"#)
        XCTAssertEqual(finals.get(), ["open Safari"])
        let answered = ws.sentJSONObjects().count
        ws.close()
        let fourth = await waitUntil(3) { ws.connectCount == 4 && ws.sentJSONObjects().count > answered }
        XCTAssertTrue(fourth)
        XCTAssertEqual(ws.sentJSONObjects().count, answered + 1, "only the session is set up again")

        // Stopped on purpose, it stays closed.
        await client.stop()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(ws.connectCount, 4)
    }

    /// Offline for longer than the first tries take, as after sleep or on a train: voice is back once the network is.
    /// What was said long before is let go. Acting on it now would come out of nowhere.
    func testVoiceComesBackHoweverLongTheNetworkWasGone() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        client.reconnectDelayNS = 1_000
        try await client.start()
        await client.appendAudioChunk(piece(1), speechOnset: true)
        await client.commitTurn(endedAtMonotonicNS: 40_000_000)
        let before = ws.sentJSONObjects().count
        ws.refusedConnections = 30
        ws.close()
        let back = await waitUntil(3) { ws.connectCount == 2 && ws.sentJSONObjects().count > before }
        XCTAssertTrue(back, "deaf until voice is turned off and on")
        await client.appendAudioChunk(piece(2), speechOnset: true)
        let heard = ws.sentJSONObjects().dropFirst(before).compactMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.first } }
        XCTAssertEqual(heard, [2])
        await client.stop()
    }

    /// Voice turned off while a connection is still opening must not leave one behind.
    func testTurningVoiceOffWhileItConnectsLeavesNothingOpen() async throws {
        for again in [false, true] {
            let ws = MockLiveWebSocketTransport()
            let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
            client.reconnectDelayNS = 1_000
            if again { try await client.start() }
            let stopped = TestBox(false)
            ws.whileConnecting = { await client.stop(); stopped.set(true) }
            if again { ws.close() } else { try? await client.start() }
            let off = await waitUntil { stopped.get() }
            XCTAssertTrue(off)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(ws.isClosed, again ? "while reconnecting" : "while starting")
        }
    }

    func testLateTranscriptionCannotOverrideMoreRecentSpeech() async throws {
        let ear = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: MockLiveWebSocketTransport())
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: ear)
        defer { c.stopSession() }
        try await ear.start()
        for id in 1...3 {
            await ear.appendAudioChunk(piece(id), speechOnset: true)
            await ear.commitTurn(endedAtMonotonicNS: UInt64(id) * 20_000_000 + 10)
            ear.handleServerEventJSON(#"{"type":"input_audio_buffer.committed","item_id":"\#(id)"}"#)
        }
        func finish(_ id: Int, _ words: String) {
            ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(id)","transcript":"\#(words)"}"#)
        }
        finish(2, "Sort the list")
        let begun = await waitUntil { c.taskText == "Sort the list" }
        XCTAssertTrue(begun)
        ear.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"1","delta":"stop"}"#)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertFalse(c.isHeldForSpeech)
        finish(1, "Stop")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertTrue(c.isSessionRunning)
        finish(3, "Stop")
        let stopped = await waitUntil { !c.isSessionRunning }
        XCTAssertTrue(stopped)
        await ear.stop()
    }

    /// Words that already came through are never lost to an empty or failed ending.
    func testAnEmptyOrFailedEndingKeepsTheWordsThatCameThrough() {
        let client = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        let finals = TestBox<[String]>([])
        client.setHandlers(onDelta: nil, onFinal: { u in finals.mutate { $0.append(u.text) } })
        for (id, ending) in [("a", #""type":"conversation.item.input_audio_transcription.completed","transcript":"""#),
                             ("b", #""type":"conversation.item.input_audio_transcription.failed","error":{"code":"x"}"#)] {
            client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(id)","delta":"next tab"}"#)
            client.handleServerEventJSON(#"{"item_id":"\#(id)",\#(ending)}"#)
        }
        XCTAssertEqual(finals.get(), ["next tab", "next tab"])
    }

    func testSpeechThatBringsNoWordsIsOwnedUpTo() {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        func said(_ text: String, ms: UInt64) {
            c.handleFinalTranscript(TranscriptUtterance(itemID: "u", text: text, words: [], isFinal: true, speechOnsetNS: 1_000_000_000,
                                                        completedNS: 1_000_000_000 + ms * 1_000_000))
        }
        said("", ms: 400)
        XCTAssertNil(c.issue, "a cough or a click is nothing to mention")
        said("", ms: 3_100)
        XCTAssertEqual(c.issue?.title, "Didn’t catch that")
        said("open Safari", ms: 2_000)
        XCTAssertNil(c.issue)
    }

    func testTheSessionCarriesLanguagesAndNames() throws {
        let client = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        client.context = { SpeechContext(languages: ["en", "tr"], keywords: ["Clanker", "Figma"]) }
        let session = try XCTUnwrap(client.buildSessionUpdatePayload()["session"] as? [String: Any])
        let input = try XCTUnwrap((session["audio"] as? [String: Any])?["input"] as? [String: Any])
        let model = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(model["languages"] as? [String], ["en", "tr"])
        XCTAssertEqual(model["keywords"] as? [String], ["Clanker", "Figma"])
        XCTAssertEqual(SpeechContext.current(locale: "en-US").languages.first, "en")
        let apps: [(bundleID: String?, name: String?, path: String?)] = [
            ("com.1password.1password", "1Password", "/Applications/1Password.app/Contents/MacOS/1Password"),
            ("com.apple.keychainaccess", "Keychain Access", "/System/Applications/Utilities/Keychain Access.app/Contents/MacOS/Keychain Access"),
            ("com.apple.Safari", "Safari", "/Applications/Safari.app/Contents/MacOS/Safari"),
            ("com.apple.Notes", "Notes", "/System/Applications/Notes.app/Contents/MacOS/Notes"),
        ]
        XCTAssertEqual(SpeechContext.build(languages: ["en"], apps: apps, sharedApplicationID: nil, excludedApplicationIDs: ["com.apple.Notes"]).keywords, ["Clanker", "Safari"])
        XCTAssertEqual(SpeechContext.build(languages: ["en"], apps: apps, sharedApplicationID: "com.apple.Notes", excludedApplicationIDs: []).keywords, ["Clanker", "Notes"])
    }

    // MARK: What the pill shows

    func testThePillTidiesAndRewritesButTheTaskKeepsTheRealWords() async {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        c.rewriteSpeechOverride = { said in said.hasSuffix("figma file") ? "Open Safari and check the Figma file" : nil }
        c.showSpoken("um so open the the")
        XCTAssertEqual(c.spokenText, "So open the", "hesitations and stutters go at once")
        c.showSpoken("um so open the the safari no um and check the figma file")
        let reworded = await waitUntil(2) { c.spokenRewrites == 1 }
        XCTAssertTrue(reworded)
        XCTAssertEqual(c.spokenText, "Open Safari and check the Figma file")
        c.showSpoken("um so open the the safari no um and check the figma file uh then close it")
        XCTAssertEqual(c.spokenText, "Open Safari and check the Figma file then close it")
        XCTAssertEqual(c.liveTranscript, "um so open the the safari no um and check the figma file uh then close it", "the real words are untouched")
        c.liveTranscript = ""
        XCTAssertEqual(c.spokenText, "")
        c.liveTranscript = "previous spoken turn"
        c.isUserSpeaking = false
        c.submitOrSteerPrompt("Open Safari")
        XCTAssertEqual(c.liveTranscript, "")
        XCTAssertEqual(c.taskLabel, "Open Safari")
    }

    /// The model is told what was said, not what the pill made of it.
    func testTheModelGetsTheWordsAsTheyWereSaid() async throws {
        let ws = MockLiveWebSocketTransport()
        let model = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: model, transcriber: OfflineStubTranscriber())
        try await model.ensureConnected()
        c.showSpoken("um open the the mail")
        c.handleFinalTranscript(TranscriptUtterance(itemID: "u", text: "um open the the mail", words: [], isFinal: true, speechOnsetNS: 1, completedNS: 2))
        let sent = await waitUntil(3) { ws.sentMessages.contains { $0.contains("um open the the mail") } }
        XCTAssertTrue(sent)
        c.stopSession()
    }

    func testALateRewriteNeverReplacesNewerWords() {
        var s = SpokenDisplay()
        s.hear("open the mail app and")
        s.hear("close the mail app and wait")
        s.rewrite("open the mail app and", as: "Open Mail")
        XCTAssertEqual(s.text, "Close the mail app and wait")
        XCTAssertEqual(s.rewrites, 0)
        for (said, shown) in [("no no the other one", "No no the other one"), ("very very big", "Very very big"), ("i i i want 5 5 5", "I want 5 5 5"), ("uh", "")] {
            XCTAssertEqual(SpokenDisplay.tidy(said), shown)
        }
    }
}

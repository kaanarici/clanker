import CoreGraphics
import ImageIO
import Foundation
import XCTest
@testable import ClankerCore

/// Waits up to `timeout` for `condition`, polling every 5 ms.
func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}

/// Preload payloads, end-of-speech timing and the native-audio session, all on mock sockets. No network.
final class VoiceLatencyTests: XCTestCase {
    private func jpeg(seed: UInt8 = 42) throws -> Data {
        try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40, seed: seed))))
    }

    private func screen(_ frameID: UInt64, map: String = "Displays: 1 (shown)", jpeg data: Data) -> (observation: Observation, frame: CapturedFrame) {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let obs = Observation(
            frameID: frameID, epoch: 1, displayGeneration: 1, windowID: 1, windowTitle: "Built-in", windowBoundsCG: bounds,
            transform: CoordinateTransform(displayGeneration: 1, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: bounds,
                                           imagePixelSize: CGSize(width: 64, height: 40)),
            snapshotID: "screen-1-\(frameID)", regionRevision: frameID, targetRegionHash: frameID, desktopContext: map)
        let frame = CapturedFrame(frameID: frameID, width: 64, height: 40, windowID: 1, windowBoundsCG: bounds, displayID: 1,
                                  displayScale: 2, lumaGrid16x16: [], targetCropHash: frameID, jpegData: data)
        return (obs, frame)
    }

    private func terra() async throws -> (OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        try await adapter.ensureConnected()
        return (adapter, ws)
    }

    private func complete(_ ws: MockLiveWebSocketTransport, _ id: String) {
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": id]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": id, "output": []]])
    }

    private static func content(_ payload: [String: Any]) -> [[String: Any]] {
        ((payload["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]) ?? []
    }

    private static func types(_ content: [[String: Any]]) -> [String] { content.compactMap { $0["type"] as? String } }

    // MARK: - Preload payloads

    func testPreloadSendsTheScreenAheadThenTheTurnCarriesOnlyTheWords() async throws {
        let (adapter, ws) = try await terra()
        let finished = TestBox(0)
        adapter.onTaskFinished = { finished.mutate { $0 += 1 } }
        let s = screen(7, map: "Displays: 1 (shown)\nWindows: Notes", jpeg: try jpeg())

        let sent = await adapter.preload(observation: s.observation, frame: s.frame)
        XCTAssertTrue(sent)
        let pre = try XCTUnwrap(ws.sentJSONObjects().last)
        XCTAssertEqual(pre["type"] as? String, "response.create")
        XCTAssertEqual(pre["generate"] as? Bool, false)
        XCTAssertNil(pre["previous_response_id"])
        XCTAssertEqual(Self.types(Self.content(pre)), ["input_text", "input_image"])
        XCTAssertTrue((Self.content(pre).first?["text"] as? String)?.contains("Windows: Notes") == true, "desk map rides along")

        complete(ws, "resp_pre")
        let chained = await waitUntil { adapter.preloadedFrameID == 7 }
        XCTAssertTrue(chained)
        XCTAssertEqual(adapter.previousResponseID, "resp_pre")
        XCTAssertFalse(adapter.isBusy)
        XCTAssertEqual(finished.get(), 0, "a preload is not the end of a task")

        await adapter.submitInstruction("Click Export", observation: s.observation, frame: s.frame, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        let turn = try XCTUnwrap(ws.sentJSONObjects().last)
        XCTAssertNil(turn["generate"])
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.types(Self.content(turn)), ["input_text"])
        XCTAssertEqual(Self.content(turn).first?["text"] as? String, "Click Export")
        // Same prompt prefix as the preload, so it caches.
        for key in ["instructions", "prompt_cache_key", "model", "stream_id"] {
            XCTAssertEqual(turn[key] as? String, pre[key] as? String, key)
        }
        XCTAssertEqual((turn["tools"] as? [[String: Any]])?.count, (pre["tools"] as? [[String: Any]])?.count)
    }

    func testAChangedScreenIsResentAloneAndChainedOnThePreload() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(1, jpeg: try jpeg(seed: 1)), b = screen(2, jpeg: try jpeg(seed: 2))
        await adapter.preload(observation: a.observation, frame: a.frame)
        complete(ws, "resp_a")
        _ = await waitUntil { adapter.preloadedFrameID == 1 }

        await adapter.preload(observation: b.observation, frame: b.frame)
        let refresh = try XCTUnwrap(ws.sentJSONObjects().last)
        XCTAssertEqual(refresh["generate"] as? Bool, false)
        XCTAssertEqual(refresh["previous_response_id"] as? String, "resp_a")
        XCTAssertEqual(Self.types(Self.content(refresh)), ["input_text", "input_image"])
        complete(ws, "resp_b")
        _ = await waitUntil { adapter.preloadedFrameID == 2 }

        await adapter.submitInstruction("Send it", observation: b.observation, frame: b.frame, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        let turn = try XCTUnwrap(ws.sentJSONObjects().last)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_b")
        XCTAssertEqual(Self.types(Self.content(turn)), ["input_text"])
    }

    func testTheSameScreenIsNotPreloadedTwice() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(3, jpeg: try jpeg())
        await adapter.preload(observation: a.observation, frame: a.frame)
        complete(ws, "resp_a")
        _ = await waitUntil { adapter.preloadedFrameID == 3 }
        let again = await adapter.preload(observation: a.observation, frame: a.frame)
        XCTAssertFalse(again)
        XCTAssertEqual(ws.sentJSONObjects().count, 1)
    }

    func testATurnOnAnotherScreenCarriesItsScreenshot() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(1, jpeg: try jpeg(seed: 1)), b = screen(2, jpeg: try jpeg(seed: 2))
        await adapter.preload(observation: a.observation, frame: a.frame)
        complete(ws, "resp_a")
        _ = await waitUntil { adapter.preloadedFrameID == 1 }
        await adapter.submitInstruction("Click", observation: b.observation, frame: b.frame, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        let turn = try XCTUnwrap(ws.sentJSONObjects().last)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_a")
        XCTAssertEqual(Self.types(Self.content(turn)), ["input_text", "input_image"])
    }

    func testTheTurnWaitsForAPreloadStillInFlight() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(5, jpeg: try jpeg())
        await adapter.preload(observation: a.observation, frame: a.frame)
        let turn = Task {
            await adapter.submitInstruction("Go", observation: a.observation, frame: a.frame, deicticCrop: nil,
                                            steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(ws.sentJSONObjects().count, 1, "nothing goes out before the preload has an id")
        complete(ws, "resp_late")
        await turn.value
        let sent = ws.sentJSONObjects()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last?["previous_response_id"] as? String, "resp_late")
        XCTAssertEqual(Self.types(Self.content(try XCTUnwrap(sent.last))), ["input_text"])
    }

    func testNoPreloadWhileTheModelIsWorking() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(1, jpeg: try jpeg()), b = screen(2, jpeg: try jpeg(seed: 9))
        await adapter.submitInstruction("Do it", observation: a.observation, frame: a.frame, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_task"]])
        _ = await waitUntil { adapter.activeResponseID == "resp_task" }
        let sent = await adapter.preload(observation: b.observation, frame: b.frame)
        XCTAssertFalse(sent)
        XCTAssertEqual(ws.sentJSONObjects().count, 1)
    }

    func testAPreloadAfterStopAnswersTheCallsStopLeftOpen() async throws {
        let (adapter, ws) = try await terra()
        let a = screen(1, jpeg: try jpeg())
        adapter.playReply("resp_1", [("call_1", "click", ["x": 0.5, "y": 0.5])], complete: false)
        await adapter.cancelInFlight(steeringRevision: 2)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_1","output":[{"type":"function_call"}]}}"#)
        await adapter.preload(observation: a.observation, frame: a.frame)
        let pre = try XCTUnwrap(ws.sentJSONObjects().last)
        let input = try XCTUnwrap(pre["input"] as? [[String: Any]])
        XCTAssertEqual(input.first?["type"] as? String, "function_call_output")
        XCTAssertEqual(input.first?["call_id"] as? String, "call_1")
        XCTAssertEqual(pre["previous_response_id"] as? String, "resp_1")
    }

    // MARK: - Screen change

    func testScreenChangeIgnoresTinyDifferencesAndCatchesRealOnes() throws {
        let base = try jpeg(seed: 3)
        XCTAssertFalse(ScreenChange.differs(screen(1, jpeg: base), screen(2, jpeg: base)))
        XCTAssertTrue(ScreenChange.differs(screen(1, jpeg: base), screen(2, map: "Displays: 1 (shown)\nWindows: Mail", jpeg: base)))
        XCTAssertTrue(ScreenChange.differs(screen(1, jpeg: base), screen(2, jpeg: try jpeg(seed: 200))))
        // Re-encoding the same picture moves no cell past the threshold.
        let img = try XCTUnwrap(CGImageSourceCreateWithData(base as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let reencoded = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: img, maxSide: 64, quality: 0.6))
        XCTAssertNotEqual(base, reencoded)
        XCTAssertFalse(ScreenChange.differs(screen(1, jpeg: base), screen(2, jpeg: reencoded)))
    }

    // MARK: - VAD timing

    /// 20 ms chunks: `speech` voiced, then silent, for each (speechMS, silenceMS) pair. Returns the ms at which each turn ended.
    private func endTimes(_ meter: VoiceActivityMeter, _ pattern: [(Int, Int)], chunkMS: Int = 20, afterSpeech: (Int) -> Void = { _ in }) -> [Int] {
        var t = 0, ends: [Int] = []
        let n = 24 * chunkMS
        for (k, (speech, silence)) in pattern.enumerated() {
            for _ in 0..<(speech / chunkMS) {
                let samples = (0..<n).map { i in Float(0.3 * sin(2 * Double.pi * 220 * Double(t * 24 + i) / 24_000)) }
                if meter.analyze(samples: samples).speechEnd { ends.append(t) }
                t += chunkMS
            }
            afterSpeech(k)
            for _ in 0..<(silence / chunkMS) {
                t += chunkMS
                if meter.analyze(samples: [Float](repeating: 0, count: n)).speechEnd { ends.append(t) }
            }
        }
        return ends
    }

    func testEndOfSpeechComesAfterTheConfiguredPauseAndShortPausesDoNotSplit() {
        let meter = VoiceActivityMeter()
        XCTAssertEqual(meter.endSilenceMS, VoiceActivityMeter.defaultEndSilenceMS)
        // A 700 ms thinking pause inside the sentence does not split; then 1.2 s of silence ends at 950 ms.
        let ends = endTimes(meter, [(600, 700), (500, 1_200)])
        XCTAssertEqual(ends, [600 + 700 + 500 + VoiceActivityMeter.defaultEndSilenceMS])
    }

    func testAnUnfinishedTranscriptHoldsTheTurnOpen() {
        let meter = VoiceActivityMeter()
        // The partial after the first stretch of speech reads "open the"; after the second it is complete.
        let ends = endTimes(meter, [(600, 1_100), (400, 1_800)]) { k in meter.transcriptLooksUnfinished = k == 0 ? true : meter.transcriptLooksUnfinished }
        XCTAssertEqual(ends, [600 + 1_100 + 400 + VoiceActivityMeter.defaultHoldSilenceMS], "a 1.1 s pause after \"open the\" does not end the turn")
        XCTAssertFalse(meter.transcriptLooksUnfinished, "the hold lasts one turn")
        XCTAssertEqual(meter.lastEndSilenceMS, VoiceActivityMeter.defaultHoldSilenceMS)
        meter.transcriptLooksUnfinished = true  // a late partial of the last turn
        XCTAssertEqual(endTimes(meter, [(400, 1_100)]).count, 1, "a new utterance starts without it")
        XCTAssertEqual(meter.lastEndSilenceMS, VoiceActivityMeter.defaultEndSilenceMS)
    }

    func testEndSilenceIsConfigurableAndIndependentOfChunkSize() {
        let short = VoiceActivityMeter(endSilenceMS: 200)
        XCTAssertEqual(endTimes(short, [(600, 300), (500, 600)]), [800, 1_600])
        let coarse = VoiceActivityMeter(endSilenceMS: 400)
        XCTAssertEqual(endTimes(coarse, [(600, 1_000)], chunkMS: 100), [1_000])
    }

    func testPartialsThatStopMidPhraseLookUnfinished() {
        for s in ["open the", "click on", "Draw a circle around the export button and", "first,", "um"] {
            XCTAssertTrue(SpeechEndpointer.looksUnfinished(s), s)
        }
        for s in ["", "open the settings", "Click Export.", "is it raining?", "close this window"] {
            XCTAssertFalse(SpeechEndpointer.looksUnfinished(s), s)
        }
    }

    @MainActor
    func testPreferencesSetTheEndOfSpeechPause() {
        var prefs = CompanionPreferences()
        XCTAssertEqual(prefs.voiceMode, .transcribe, "Terra plus transcription stays the default")
        prefs.endOfSpeechSilenceMS = 300
        prefs.endOfSpeechHoldMS = 700
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        XCTAssertEqual(ctrl.audioPipeline.meter.endSilenceMS, 300)
        XCTAssertEqual(ctrl.audioPipeline.meter.holdSilenceMS, 700)
        ctrl.preferences.endOfSpeechSilenceMS = 500
        XCTAssertEqual(ctrl.audioPipeline.meter.endSilenceMS, 500)
    }

    // MARK: - Native audio session

    private func native() async throws -> (OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .realtimeNative, transport: ws)
        await adapter.warmUp()
        return (adapter, ws)
    }

    func testNativeSessionSetupUsesTheSameToolsTextOutputAndClientVAD() async throws {
        let (adapter, ws) = try await native()
        XCTAssertEqual(ws.connectedURL?.absoluteString, "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
        let sent = ws.sentJSONObjects()
        XCTAssertEqual(sent.compactMap { $0["type"] as? String }, ["session.update"], "warm-up only configures the session")
        let session = try XCTUnwrap(sent.first?["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "realtime")
        XCTAssertEqual(session["model"] as? String, "gpt-realtime-2.1")
        XCTAssertEqual(session["output_modalities"] as? [String], ["text"])
        XCTAssertEqual((session["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        let names = (session["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, OpenAIResponsesWebSocketAdapter.toolSchemas.compactMap { $0["name"] as? String })
        let input = try XCTUnwrap((session["audio"] as? [String: Any])?["input"] as? [String: Any])
        XCTAssertTrue(input["turn_detection"] is NSNull)
        XCTAssertEqual((input["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertTrue((session["instructions"] as? String)?.contains("talks to you directly") == true)
        XCTAssertTrue((session["instructions"] as? String)?.hasPrefix("You are Clanker") == true)
        XCTAssertFalse(adapter.isBusy)
    }

    func testNativeTurnSendsScreenAtOnsetThenAudioThenCommitAndReply() async throws {
        let (adapter, ws) = try await native()
        let s = screen(11, jpeg: try jpeg())
        let pre = await adapter.preload(observation: s.observation, frame: s.frame)
        XCTAssertTrue(pre)
        let preloaded = await waitUntil { adapter.preloadedFrameID == 11 }
        XCTAssertTrue(preloaded, "the screenshot item is acknowledged locally")

        func chunk(_ seq: UInt64) -> AudioChunk {
            AudioChunk(sequence: seq, captureMonotonicNS: seq, sampleRate: 24_000, pcm16Data: Data([UInt8(seq), 0]),
                       rmsLevel: 0, spectrum8Bands: [], isSpeech: false)
        }
        adapter.streamAudio(chunk(1), speechOnset: false)  // pre-roll, held until onset
        XCTAssertEqual(ws.sentJSONObjects().count, 2)
        adapter.streamAudio(chunk(2), speechOnset: true)
        adapter.streamAudio(chunk(3), speechOnset: false)
        await adapter.submitAudioTurn(observation: s.observation, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)

        let sent = ws.sentJSONObjects().dropFirst()  // session.update
        XCTAssertEqual(sent.compactMap { $0["type"] as? String },
                       ["conversation.item.create", "input_audio_buffer.append", "input_audio_buffer.append", "input_audio_buffer.append",
                        "input_audio_buffer.commit", "response.create"])
        let item = try XCTUnwrap(sent.first?["item"] as? [String: Any])
        XCTAssertEqual(item["role"] as? String, "user")
        let content = try XCTUnwrap(item["content"] as? [[String: Any]])
        XCTAssertEqual(Self.types(content), ["input_text", "input_image"])
        XCTAssertNil(content[1]["detail"])
        let audio = sent.filter { ($0["type"] as? String) == "input_audio_buffer.append" }.compactMap { $0["audio"] as? String }
        XCTAssertEqual(audio, [Data([1, 0]), Data([2, 0]), Data([3, 0])].map { $0.base64EncodedString() }, "pre-roll first, in order")
        XCTAssertEqual(sent.last?.count, 1, "the session holds the config; response.create is bare")
        XCTAssertTrue(adapter.isBusy)
    }

    func testNativeToolCallsRouteLikeTerraAndOutputsComeBackAsItems() async throws {
        let (adapter, ws) = try await native()
        let s = screen(4, jpeg: try jpeg())
        let updates = TestBox<[CommandUpdate]>([])
        let finished = TestBox(0)
        adapter.setUpdateHandler { u in updates.mutate { $0.append(u) } }
        adapter.onTaskFinished = { finished.mutate { $0 += 1 } }
        await adapter.submitAudioTurn(observation: s.observation, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)

        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_rt", "status": "in_progress"]])
        ws.pushIncomingJSON(["type": "response.output_item.added", "response_id": "resp_rt",
                             "item": ["id": "item_1", "type": "function_call", "call_id": "call_1", "name": "click", "arguments": ""]])
        ws.pushIncomingJSON(["type": "response.function_call_arguments.delta", "item_id": "item_1", "call_id": "call_1", "delta": "{\"x\":0.25,"])
        ws.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "item_1", "call_id": "call_1", "arguments": "{\"x\":0.25,\"y\":0.75}"])
        ws.pushIncomingJSON(["type": "response.done", "response": ["id": "resp_rt", "status": "completed",
                                                                    "output": [["type": "function_call", "call_id": "call_1", "name": "click"]],
                                                                    "usage": ["input_tokens": 10, "output_tokens": 2]]])
        let ready = await waitUntil { updates.get().contains { $0.op == .ready } }
        XCTAssertTrue(ready)
        let click = try XCTUnwrap(updates.get().first { $0.op == .ready })
        XCTAssertEqual(click.kind, .click)
        XCTAssertEqual(click.payload.toolCallID, "call_1")
        XCTAssertEqual(click.payload.points, [CGPoint(x: 0.25, y: 0.75)])
        XCTAssertEqual(click.sourceFrameID, 4, "grounded on the screenshot of that turn")
        XCTAssertEqual(finished.get(), 0)

        let before = ws.sentJSONObjects().count
        let after = screen(5, jpeg: try jpeg(seed: 8))
        await adapter.submitToolOutput(callID: "call_1", outputJSON: "{\"ok\":true}", postActionFrame: after.frame, observation: after.observation,
                                       steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        let sent = Array(ws.sentJSONObjects().dropFirst(before))
        XCTAssertEqual(sent.compactMap { $0["type"] as? String }, ["conversation.item.create", "conversation.item.create", "response.create"])
        let output = try XCTUnwrap(sent[0]["item"] as? [String: Any])
        XCTAssertEqual(output["type"] as? String, "function_call_output")
        XCTAssertEqual(output["call_id"] as? String, "call_1")
        XCTAssertTrue((output["output"] as? String)?.hasPrefix("{\"ok\":true}") == true)
        let shot = try XCTUnwrap(sent[1]["item"] as? [String: Any])
        XCTAssertEqual(Self.types(try XCTUnwrap(shot["content"] as? [[String: Any]])), ["input_text", "input_image"])

        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_rt2"]])
        ws.pushIncomingJSON(["type": "response.done", "response": ["id": "resp_rt2", "status": "completed", "output": []]])
        let done = await waitUntil { finished.get() == 1 }
        XCTAssertTrue(done, "a reply with no tool calls ends the task")
    }

    func testNativeSpeechWhileBusyIsCommittedForTheNextReply() async throws {
        let (adapter, ws) = try await native()
        let s = screen(4, jpeg: try jpeg())
        await adapter.submitAudioTurn(observation: s.observation, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_rt"]])
        _ = await waitUntil { adapter.activeResponseID == "resp_rt" }
        let before = ws.sentJSONObjects().count
        await adapter.submitAudioTurn(observation: s.observation, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
        XCTAssertEqual(ws.sentJSONObjects().dropFirst(before).compactMap { $0["type"] as? String }, ["input_audio_buffer.commit"])
    }

    func testTheSpeechGateSendsPreRollThenTheUtteranceAndNothingAfter() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        client.sendsOnlySpeech = true
        client.prerollMS = 60
        try await client.start()
        func chunk(_ n: UInt8) -> AudioChunk {   // 20 ms at 24 kHz
            AudioChunk(sequence: UInt64(n), captureMonotonicNS: UInt64(n), sampleRate: 24_000,
                       pcm16Data: Data(repeating: n, count: 960), rmsLevel: 0, spectrum8Bands: [], isSpeech: false)
        }
        let appends = { ws.sentJSONObjects().filter { ($0["type"] as? String) == "input_audio_buffer.append" }.compactMap { $0["audio"] as? String } }
        for n: UInt8 in 1...5 { await client.appendAudioChunk(chunk(n), speechOnset: false) }
        XCTAssertTrue(appends().isEmpty, "silence stays on the Mac")
        await client.appendAudioChunk(chunk(6), speechOnset: true)
        await client.appendAudioChunk(chunk(7), speechOnset: false)
        XCTAssertEqual(appends(), ([3, 4, 5, 6, 7] as [UInt8]).map { Data(repeating: $0, count: 960).base64EncodedString() },
                       "60 ms of pre-roll, then the utterance")
        await client.commitTurn(endedAtMonotonicNS: 8)
        await client.appendAudioChunk(chunk(9), speechOnset: false)
        XCTAssertEqual(appends().count, 5, "nothing after the commit until the next onset")
        await client.stop()
    }

    // MARK: - Timing and cost

    func testTurnTimelineLogLine() {
        var t = TurnTimeline()
        t.mode = "transcribe"
        t.preload = "hit"
        t.endpointMS = 420
        t.speechEndNS = 1_000_000_000
        t.finalTranscriptNS = 1_600_000_000
        t.submitNS = 1_600_000_000
        t.firstToolCallNS = 2_400_000_000
        XCTAssertNil(t.logLine)
        t.firstActionDoneNS = 2_700_000_000
        XCTAssertEqual(t.logLine, "turn mode=transcribe preload=hit vad=420ms speech_end→final=600ms final→first_tool=800ms first_tool→action_done=300ms total=1700ms")
    }

    func testStepLogLine() {
        var s = StepTiming(kind: "click", actionMS: 99, doneNS: 1_000_000_000)
        s.capturedNS = 1_250_000_000
        s.jpegBytes = 310 * 1024
        s.sentNS = 1_260_000_000
        XCTAssertEqual(s.logLine(nextNS: 3_000_000_000, next: "type"),
                       "step click actions=1 action=99ms capture=250ms jpeg=310KB sent=+10ms model=1740ms total=2000ms next=type")
        var skipped = StepTiming(kind: "type", actionMS: 70, doneNS: 1_000_000_000)
        skipped.sentNS = 1_002_000_000
        XCTAssertEqual(skipped.logLine(nextNS: 2_000_000_000, next: "done"),
                       "step type actions=1 action=70ms capture=skipped sent=+2ms model=998ms total=1000ms next=done")
    }

    func testCacheWritesArePricedAtOneAndAQuarterInput() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("budget-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = LiveBudget(capUSD: 1, fileURL: url)
        let cost = budget.record(usage: ["input_tokens": 4_135, "output_tokens": 37,
                                         "input_tokens_details": ["cached_tokens": 1_132, "cache_write_tokens": 3_000]],
                                 model: "gpt-6.1-terra", tier: .fast)
        // Fast Terra: $2 input, $0.10 cached, $10 output per million.
        let expected: Double = 3 * 2 + 3_000 * 2.5 + 1_132 * 0.1 + 37 * 10
        XCTAssertEqual(cost, expected / 1_000_000, accuracy: 1e-12)
    }

    func testRealtimeUsageIsPricedWithAudioAndImageRates() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("budget-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = LiveBudget(capUSD: 1, fileURL: url)
        let usage = RealtimeDialectTransport.responsesUsage([
            "input_tokens": 3_000, "output_tokens": 100,
            "input_token_details": ["audio_tokens": 1_000, "image_tokens": 1_000, "cached_tokens": 500, "text_tokens": 1_000],
        ])
        let cost = budget.record(usage: usage, model: "gpt-realtime-2.1", tier: .default)
        // 500 text × $4 + 500 cached × $0.40 + 1000 audio × $32 + 1000 image × $5 + 100 out × $24, per million.
        let expected: Double = 2_000 + 200 + 32_000 + 5_000 + 2_400
        XCTAssertEqual(cost, expected / 1_000_000, accuracy: 1e-12)
    }
}

extension VoiceLatencyTests {
    func testNativeReplacementExplainsTheResetWithoutInsertingAnAudioTurn() async throws {
        let (adapter, socket) = try await native()
        let state = screen(8, jpeg: try jpeg())
        func speak(_ rev: UInt64) async {
            await adapter.submitAudioTurn(observation: state.observation, steeringRevision: rev,
                                          displayGeneration: 1, connectionNamespace: 1)
        }
        await speak(1)
        await adapter.cancelInFlight(steeringRevision: 2)
        await speak(3)
        let sent = socket.sentJSONObjects()
        XCTAssertEqual(sent.suffix(3).compactMap { $0["type"] as? String },
                       ["session.update", "input_audio_buffer.commit", "response.create"])
        let response = try XCTUnwrap(sent.last?["response"] as? [String: Any])
        let instructions = try XCTUnwrap(response["instructions"] as? String)
        XCTAssertTrue(instructions.hasPrefix(adapter.instructions))
        XCTAssertTrue(instructions.contains("earlier context is gone"))
        adapter.playReply("current", [])
        await speak(4)
        XCTAssertNil(socket.sentJSONObjects().last?["response"])
        await adapter.disconnect()
    }
}

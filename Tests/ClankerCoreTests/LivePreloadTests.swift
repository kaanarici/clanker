import XCTest
@testable import ClankerCore

/// The screen goes ahead while someone types or speaks.
@MainActor
final class LivePreloadTests: LiveTestCase {
    /// Feeds `ms` of a voiced tone or of silence through the mic pipeline in 20 ms chunks.
    private func speak(ms: Int, voiced: Bool) async {
        for k in 0..<(ms / 20) {
            ctrl.audioPipeline.ingestFloatSamples((0..<480).map { i in voiced ? Float(0.3 * sin(2 * Double.pi * 220 * Double(k * 480 + i) / 24_000)) : 0 })
            await Task.yield()
        }
    }

    func testTypingPreloadsTheScreenAndTheTurnSendsOnlyTheWords() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])

        ctrl.promptText = "C"
        await expect(2, "the first character sends the screen ahead") { preloads.count == 1 }
        XCTAssertEqual(Self.contentTypes(preloads[0]), ["input_text", "input_image"])
        ctrl.promptText = "Click Notes"
        XCTAssertEqual(preloads.count, 1, "only the first character preloads")
        acknowledgePreload()

        ctrl.submitOrSteerPrompt()
        await expect { !turns.isEmpty }
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text"], "the screen went ahead; the turn is just the words")
        XCTAssertEqual(ctrl.timeline.preload, "hit")

        let r = try await call("c_notes", "click", at(400, 350))
        XCTAssertTrue(r.ok, "actions are grounded on the preloaded screenshot")
        XCTAssertEqual(acts.map(\.action), ["click"])
        XCTAssertNotNil(ctrl.timeline.firstToolCallNS)
        XCTAssertNotNil(ctrl.timeline.firstActionDoneNS)
    }

    func testTypingOnAChangedScreenSendsTheNewScreenshotWithTheWords() async throws {
        let shots = TestBox<Data?>(nil)
        try await live(driver([Self.notes]), shots: shots)
        ctrl.promptText = "C"
        _ = await waitUntil { preloads.count == 1 }
        acknowledgePreload()
        shots.set(FrameChangeDetector.makeSyntheticJPEG(seed: 200))

        await start("Click Notes")
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text", "input_image"])
        XCTAssertEqual(ctrl.timeline.preload, "miss")
    }

    func testSpeechOnsetPreloadsAndTheFinalTranscriptGoesAloneWithTimings() async throws {
        try await live(driver([Self.notes]))
        await speak(ms: 400, voiced: true)
        await expect(2, "speech onset sends the screen ahead") { preloads.count == 1 }
        acknowledgePreload()
        await speak(ms: VoiceActivityMeter.defaultEndSilenceMS + 120, voiced: false)
        await expect { ctrl.timeline.speechEndNS != nil }
        XCTAssertEqual(ctrl.timeline.endpointMS, VoiceActivityMeter.defaultEndSilenceMS)
        _ = await waitUntil { ctrl.timeline.preload == "hit" }
        XCTAssertEqual(preloads.count, 1, "an unchanged screen is not sent again")

        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "u1", text: "click notes", words: [], isFinal: true,
                                                       speechOnsetNS: 0, completedNS: LiveClock.monotonicNanoseconds()))
        _ = await waitUntil { !turns.isEmpty }
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text"])
        XCTAssertNotNil(ctrl.timeline.finalTranscriptNS)
        XCTAssertEqual(ctrl.timeline.mode, "transcribe")
    }

    func testNativeVoiceTurnRunsThroughTheSameExecutor() async throws {
        try await live(driver([Self.notes]), on: [Self.notes], config: .realtimeNative)
        XCTAssertNotNil(ctrl.nativeAdapter)

        await speak(ms: 400, voiced: true)
        await speak(ms: VoiceActivityMeter.defaultEndSilenceMS + 120, voiced: false)
        await expect { ws.sentJSONObjects().contains { ($0["type"] as? String) == "response.create" } }
        let types = ws.sentJSONObjects().compactMap { $0["type"] as? String }
        XCTAssertEqual(types.first, "session.update")
        let screenAt = try XCTUnwrap(types.firstIndex(of: "conversation.item.create"))
        let firstAudio = try XCTUnwrap(types.firstIndex(of: "input_audio_buffer.append"))
        let commit = try XCTUnwrap(types.firstIndex(of: "input_audio_buffer.commit"))
        XCTAssertLessThan(firstAudio, commit)
        XCTAssertLessThan(screenAt, commit, "the screenshot is in the conversation before the audio is committed")
        XCTAssertEqual(types.last, "response.create")
        XCTAssertTrue(ctrl.isSessionRunning)

        let receiptBox = TestBox<ComputahActionReceipt?>(nil)
        ctrl.onActionReceipt = { receiptBox.set($0) }
        let p = at(400, 350)
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_rt"]])
        ws.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "it1", "type": "function_call", "call_id": "call_rt", "name": "click"]])
        ws.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "it1", "call_id": "call_rt",
                             "arguments": String(data: try JSONSerialization.data(withJSONObject: p), encoding: .utf8)!])
        ws.pushIncomingJSON(["type": "response.done", "response": ["id": "resp_rt", "status": "completed", "output": [["type": "function_call"]]]])
        await expect(3) { receiptBox.get() != nil }
        XCTAssertEqual(receiptBox.get()?.ok, true)
        XCTAssertEqual(acts.map(\.action), ["click"])
        XCTAssertEqual(acts.first?.lease, "lease-10")
        await expect(2, "the receipt goes back as a function_call_output item") {
            ws.sentJSONObjects().contains { (($0["item"] as? [String: Any])?["call_id"] as? String) == "call_rt" }
        }
        XCTAssertNotNil(ctrl.timeline.firstActionDoneNS)
        XCTAssertEqual(ctrl.timeline.mode, "native")
    }
}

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
        var said = 0
        for _ in 0..<20 {
            mic.sync {
                for _ in 0..<20 {
                    for _ in 0..<5 {
                        said += 1
                        let chunk = AudioChunk(sequence: UInt64(said), captureMonotonicNS: LiveClock.monotonicNanoseconds(), sampleRate: 24_000,
                                               pcm16Data: withUnsafeBytes(of: Int32(said).littleEndian) { Data($0) }, rmsLevel: 0.1,
                                               spectrum8Bands: Array(repeating: 0.1, count: 8), isSpeech: true)
                        c.audioPipeline.onAudioChunk?(chunk, false)
                    }
                    usleep(500)
                }
                c.audioPipeline.onSpeechEnd?(LiveClock.monotonicNanoseconds())
            }
            let sent = said
            _ = await waitUntil(3) { audio().filter { $0["audio"] != nil }.count >= sent && audio().contains { $0["type"] as? String == "input_audio_buffer.commit" } }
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
}

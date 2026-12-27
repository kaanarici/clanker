import AVFoundation
import Speech
import XCTest
@testable import ClankerCore

/// Opt-in (CLANKER_STEER_AUDIO=1): real audio at real speed through the mic pipeline and on-device recognition,
/// over a running task. No network. CLANKER_SPEECH_WAVS adds recordings of people reading ordinary sentences.
@MainActor
final class SpokenSteeringAudioTests: XCTestCase {
    private func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        return AudioVoicePipeline.convert(input, with: try XCTUnwrap(AVAudioConverter(from: file.processingFormat, to: AudioVoicePipeline.speechFormat)))
    }
    private func spoken(_ text: String, _ voice: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("steer-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@24000", text]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "SpokenSteeringAudioTests", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "/usr/bin/say failed for voice \(voice)"])
        }
        return try samples(url)
    }
    /// Milliseconds from the first audible sample to the work being held and to the finished sentence, and how long it was held.
    private func play(_ audio: [Float]) async throws -> (held: Double?, finished: Double?, heldFor: Double) {
        let ws = MockLiveWebSocketTransport(), voice = AppleOnDeviceTranscriber(localeIdentifier: "en-US")
        let model = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: model, transcriber: voice)
        defer { c.stopSession() }
        try await model.ensureConnected()
        try await voice.start()
        await startTask(c, "Tidy up the list", on: ws)
        let first = audio.firstIndex { abs($0) > 0.02 } ?? 0
        let all = [Float](repeating: 0, count: 12_000) + audio + [Float](repeating: 0, count: 60_000)
        let goal = c.taskText, start = LiveClock.monotonicNanoseconds()
        let speechNS = start + UInt64((12_000 + first) / 24) * 1_000_000
        var held: Double?, finished: Double?, heldFor = 0.0, last: Double?
        for (k, at) in stride(from: 0, to: all.count, by: 480).enumerated() {
            c.audioPipeline.ingestFloatSamples(Array(all[at..<min(all.count, at + 480)]))
            let due = start + UInt64(k + 1) * 20_000_000
            while LiveClock.monotonicNanoseconds() < due {
                try? await Task.sleep(for: .milliseconds(3))
                let ms = (Double(LiveClock.monotonicNanoseconds()) - Double(speechNS)) / 1e6
                if c.isHeldForSpeech {
                    held = held ?? ms
                    if let prev = last { heldFor += max(0, ms - prev) }
                }
                last = ms
                if finished == nil, c.taskText != goal { finished = ms }
            }
            if finished != nil, at > 12_000 + audio.count { break }
        }
        c.stopSession()
        await voice.stop()
        return (held, finished, heldFor)
    }
    private func ready() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLANKER_STEER_AUDIO"] == "1", "opt-in: real-time audio")
        try XCTSkipUnless(SFSpeechRecognizer.authorizationStatus() == .authorized, "no speech permission")
    }

    func testCorrectionsHoldWorkWhileStillBeingSaid() async throws {
        try ready()
        for (voice, text) in [("Samantha", "No, use the second one instead of the first one."), ("Daniel", "Actually, put it in the blue folder on the desktop."),
                              ("Samantha", "Wait, not that window, the one behind it."), ("Daniel", "Stop, go back to the previous page and start again.")] {
            let r = try await play(try spoken(text, voice))
            print("STEER correct \(voice) held=\(r.held.map { Int($0) } ?? -1)ms finished=\(r.finished.map { Int($0) } ?? -1)ms | \(text)")
            let held = try XCTUnwrap(r.held, text), finished = try XCTUnwrap(r.finished, text)
            XCTAssertLessThan(held, finished, text)
        }
    }
    func testAdditionsNeverHoldWork() async throws {
        try ready()
        for (voice, text) in [("Samantha", "And also add milk and eggs to the list."), ("Daniel", "Then open Notes and make a new note called groceries."),
                              ("Samantha", "Make the title bigger and center it on the page."), ("Daniel", "Don't forget to save it when you are finished.")] {
            let r = try await play(try spoken(text, voice))
            print("STEER add \(voice) paused_for=\(Int(r.heldFor))ms finished=\(r.finished.map { Int($0) } ?? -1)ms | \(text)")
            XCTAssertNotNil(r.finished, text)
            XCTAssertLessThan(r.heldFor, 500, text)   // a word that could go either way may pause for a moment
        }
    }
    func testPeopleReadingOrdinarySentencesNeverHoldWork() async throws {
        try ready()
        let wavPath = ProcessInfo.processInfo.environment["CLANKER_SPEECH_WAVS"]
        try XCTSkipUnless(wavPath?.isEmpty == false, "set CLANKER_SPEECH_WAVS to run human speech recordings")
        let folder = URL(fileURLWithPath: try XCTUnwrap(wavPath))
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter({ $0.pathExtension == "wav" }).sorted(by: { $0.path < $1.path }) {
            let r = try await play(try samples(url))
            print("STEER people \(url.lastPathComponent) held=\(r.held.map { Int($0) } ?? -1)ms")
            XCTAssertNil(r.held, url.lastPathComponent)
        }
    }
}

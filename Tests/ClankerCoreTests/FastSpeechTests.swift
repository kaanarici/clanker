import AVFoundation
import XCTest
@testable import ClankerCore

/// Runs only with an explicitly supplied scratch directory and existing on-device speech permission.
/// The saved regression uses Samantha's default rate. The other clips are generated at 210–235 wpm.
final class FastSpeechTests: XCTestCase {
    func testLocalCommandRecognition() async throws {
        guard let scratch = ProcessInfo.processInfo.environment["CLANKER_SPEECH_FIXTURES"] else {
            throw XCTSkip("Set CLANKER_SPEECH_FIXTURES to an empty temporary folder for local speech tests")
        }
        let controls = [
            "Next tab and then previous tab", "Next page no wait previous page",
            "Find the next tavern on the map", "Go to the next table and highlight the total",
            "Don't close the window", "Cancel", "Stop now", "Go ahead"
        ]
        let fast = [
            "Scroll down and then scroll up", "Show the next page", "Open the downloads folder",
            "Go back to the previous window", "Select the first paragraph", "Open a new document",
            "Read the title of this page", "Copy the selected text", "Find the weather in Boston",
            "Search for a train to Chicago", "Move the window to the left", "Show the previous message",
            "Switch to the next tab", "Go to the first page", "Show me the calendar", "Open the menu"
        ]
        var hits = 0
        for (index, phrase) in (controls + fast).enumerated() {
            let rate = index < controls.count ? nil : 210 + (index % 6) * 5
            let url = URL(fileURLWithPath: scratch).appendingPathComponent("speech-\(index).aiff")
            if !FileManager.default.fileExists(atPath: url.path) {
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["-v", "Samantha", "-o", url.path] + (rate.map { ["-r", String($0)] } ?? []) + [phrase]
                try say.run()
                say.waitUntilExit()
                XCTAssertEqual(say.terminationStatus, 0)
            }
            let heard = try await recognize(url)
            func words(_ s: String) -> [Substring] { s.lowercased().split { !$0.isLetter } }
            let correct = words(heard) == words(phrase)
            print("speech[\(index)] \(correct ? "pass" : "miss") \(phrase) -> \(heard)")
            if rate == nil { XCTAssertTrue(correct, "\(phrase) became \(heard)") }
            else if correct { hits += 1 }
        }
        XCTAssertGreaterThanOrEqual(hits, 14, "exact word sequences on 16 fast clips")
    }

    private func recognize(_ url: URL) async throws -> String {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let converter = try XCTUnwrap(AVAudioConverter(from: buffer.format, to: AudioVoicePipeline.speechFormat))
        var samples = AudioVoicePipeline.convert(buffer, with: converter)
        samples += [Float](repeating: 0, count: 14_400)
        let pipeline = AudioVoicePipeline()
        let engine = AppleOnDeviceTranscriber(localeIdentifier: "en-US")
        let (results, continuation) = AsyncStream<String>.makeStream()
        engine.setHandlers(onDelta: nil) { utterance in continuation.yield(utterance.text) }
        try await engine.start()
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            continuation.finish()
        }
        for start in stride(from: 0, to: samples.count, by: 480) {
            let chunk = pipeline.ingestFloatSamples(Array(samples[start..<min(start + 480, samples.count)]))
            await engine.appendAudioChunk(chunk, speechOnset: start == 0)
        }
        await engine.commitTurn(endedAtMonotonicNS: LiveClock.monotonicNanoseconds())
        var iterator = results.makeAsyncIterator()
        let transcript = await iterator.next()
        timeout.cancel()
        await engine.stop()
        return try XCTUnwrap(transcript, "No final transcript for \(url.lastPathComponent)")
    }
}

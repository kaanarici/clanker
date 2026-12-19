import AVFoundation
@testable import ClankerCore

/// Local integration gate. The first case uses the original voice and rate.
/// A missing voice, missing permission, timeout or failed control fails the run.
@main struct FastSpeech {
    static func main() async throws {
        let scratch = CommandLine.arguments[1]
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
        var hits = 0, failures = 0
        for (index, phrase) in (controls + fast).enumerated() {
            let rate = index < controls.count ? nil : 210 + (index % 6) * 5
            let url = URL(fileURLWithPath: scratch).appendingPathComponent("speech-\(index).aiff")
            if !FileManager.default.fileExists(atPath: url.path) {
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["-v", "Samantha", "-o", url.path] + (rate.map { ["-r", String($0)] } ?? []) + [phrase]
                try say.run()
                say.waitUntilExit()
                guard say.terminationStatus == 0 else { exit(2) }
            }
            let heard = try await recognize(url)
            func words(_ s: String) -> [Substring] { s.lowercased().split { !$0.isLetter } }
            let correct = words(heard) == words(phrase)
            print("speech[\(index)] \(correct ? "pass" : "miss") \(phrase) -> \(heard)")
            if rate == nil { if !correct { failures += 1 } }
            else if correct { hits += 1 }
        }
        print("Fast clips: \(hits)/\(fast.count), failed controls: \(failures)")
        guard hits >= 14, failures == 0 else { exit(1) }
    }

    private static func recognize(_ url: URL) async throws -> String {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { exit(3) }
        try file.read(into: buffer)
        guard let converter = AVAudioConverter(from: buffer.format, to: AudioVoicePipeline.speechFormat) else { exit(4) }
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
        guard let transcript else { print("No final transcript for \(url.lastPathComponent)"); exit(5) }
        return transcript
    }
}

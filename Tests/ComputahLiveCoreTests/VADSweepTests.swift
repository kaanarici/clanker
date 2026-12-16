import Foundation
import XCTest
@testable import ComputahLiveCore

/// How `VoiceActivityMeter.defaultEndSilenceMS` was picked: synthetic speech from macOS `say` (local, no network)
/// runs through the real meter in 20 ms chunks, and every pause the meter sees inside a sentence is measured.
/// The default is the longest in-sentence pause plus a margin. Run with `VAD_SWEEP=1 swift test --filter VADSweep`.
final class VADSweepTests: XCTestCase {
    static let sentences = [
        "Open Safari, go to the weather page, and tell me if it will rain tomorrow.",
        "Click the blue button in the top right corner of the window.",
        "Find the email from Sarah about the budget, then reply that I agree.",
        "Draw a circle around the export button, and label it with the word export.",
        "Scroll down to the bottom of the page and click on the link that says terms.",
        "Move this file to the documents folder, then rename it to report final.",
        "Hmm, okay, so, close this window, and then open the calendar.",
    ]

    /// 24 kHz mono float samples of `text` spoken by `say` at `rate` words per minute.
    static func say(_ text: String, rate: Int) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vad-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-r", String(rate), "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@24000", text]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let data = try Data(contentsOf: url)
        guard let range = data.range(of: Data("data".utf8)) else { return [] }
        let pcm = data[(range.upperBound + 4)...]
        return stride(from: pcm.startIndex, to: pcm.endIndex - 1, by: 2).map { i in
            Float(Int16(littleEndian: Int16(bitPattern: UInt16(pcm[i]) | UInt16(pcm[i + 1]) << 8))) / 32_768
        }
    }

    /// How many times the meter ends a turn inside `samples` (half a second of silence before, 1.5 s after).
    static func ends(_ samples: [Float], endSilenceMS: Int) -> Int {
        let meter = VoiceActivityMeter(endSilenceMS: endSilenceMS)
        let all = [Float](repeating: 0, count: 12_000) + samples + [Float](repeating: 0, count: 36_000)
        return stride(from: 0, to: all.count, by: 480).filter { start in
            meter.analyze(samples: Array(all[start..<min(all.count, start + 480)])).speechEnd
        }.count
    }

    private static func isSingleTurn(_ samples: [Float], at ms: Int) -> Bool {
        ends(samples, endSilenceMS: ms) == 1
    }

    func testSilenceCannotPassAsASpokenTurn() {
        XCTAssertFalse(Self.isSingleTurn([], at: VoiceActivityMeter.defaultEndSilenceMS))
    }

    func testSaySweep() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAD_SWEEP"] == "1", "set VAD_SWEEP=1 to run the sweep")
        var clips: [(String, [Float])] = []
        for rate in [150, 175, 200] {
            for s in Self.sentences { clips.append(("\(rate) \(s.prefix(32))", try Self.say(s, rate: rate))) }
        }
        var shortestClean: Int?
        let baseline = VoiceActivityMeter.defaultEndSilenceMS
        for (clip, samples) in clips {
            XCTAssertTrue(Self.isSingleTurn(samples, at: baseline), clip)
        }
        for ms in stride(from: 100, through: max(800, baseline), by: 20) {
            let split = clips.filter { !Self.isSingleTurn($0.1, at: ms) }
            print("end_silence=\(ms)ms invalid \(split.count)/\(clips.count)" + (split.isEmpty ? "" : " e.g. \(split[0].0)"))
            if split.isEmpty && shortestClean == nil { shortestClean = ms }
        }
        print("VAD sweep: shortest end silence with one turn per clip \(shortestClean ?? -1) ms; default \(VoiceActivityMeter.defaultEndSilenceMS) ms")
        XCTAssertLessThanOrEqual(shortestClean ?? .max, VoiceActivityMeter.defaultEndSilenceMS)
    }
}

import Accelerate
import AVFoundation
import CryptoKit
import Foundation
import Speech
import XCTest
@testable import ClankerCore

/// Verifies one-time OpenAI voice backend migration, noise/empty VAD rejection,
/// idle buffer hygiene in `GPTLiveTranscribeClient`, and offline clip-replay
/// end-of-speech latency (median & p95) without splits on pauses or corrections.
final class VoiceEndpointAndMigrationTests: XCTestCase {

    // MARK: - 1. Preferences Migration (ISS-08)

    func testLegacyOpenAIAppleOnDevicePreferencesMigrateOnceToGPTLiveTranscribe() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-migration-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        // Legacy saved preferences written before voice migration: OpenAI provider + default appleOnDevice,
        // with no migration marker key.
        let legacyJSON: [String: Any] = [
            "model": [
                "provider": ModelProviderKind.openAIResponses.rawValue,
                "modelID": "gpt-6.1-terra",
                "reasoningEffort": ReasoningEffort.none.rawValue,
                "speedTier": ModelSpeedTier.fast.rawValue,
                "endpointURL": "wss://api.openai.com/v1/responses",
                "streamID": "main",
                "promptCacheKey": "computah-live-terra-v1",
                "imageMaxSide": 1024,
                "allowNetworkTransmission": true
            ],
            "transcriptionBackend": TranscriptionBackendKind.appleOnDevice.rawValue,
            "spendCapUSD": 25.0
        ]
        try JSONSerialization.data(withJSONObject: legacyJSON).write(to: url)

        // First launch with an OpenAI key migrates saved appleOnDevice -> gptLiveTranscribe.
        let loaded = try XCTUnwrap(PreferencesStore.load(from: url))
        let launched = AppLaunch.parsePreferences(["app"], hasKey: true, saved: loaded, hasOpenAIKey: true)
        XCTAssertEqual(launched.model.provider, .openAIResponses)
        XCTAssertEqual(launched.transcriptionBackend, .gptLiveTranscribe)
        XCTAssertEqual(launched.spendCapUSD, 25.0)

        // Once the user explicitly chooses Apple On-Device and saves, future launches honor their choice.
        var explicit = launched
        explicit.transcriptionBackend = .appleOnDevice
        PreferencesStore.save(explicit, to: url)

        let reloaded = try XCTUnwrap(PreferencesStore.load(from: url))
        let relaunched = AppLaunch.parsePreferences(["app"], hasKey: true, saved: reloaded, hasOpenAIKey: true)
        XCTAssertEqual(relaunched.transcriptionBackend, .appleOnDevice)
    }

    func testLegacyNonOpenAIAndOfflinePracticePreferencesStayOnAppleOnDevice() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-migration-non-openai-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let anthropicLegacy: [String: Any] = [
            "model": [
                "provider": ModelProviderKind.anthropic.rawValue,
                "modelID": ModelProviderKind.anthropic.defaultModelID,
                "reasoningEffort": ReasoningEffort.none.rawValue,
                "speedTier": ModelSpeedTier.default.rawValue,
                "endpointURL": ModelProviderKind.anthropic.defaultEndpointURL,
                "streamID": "main",
                "promptCacheKey": "computah-live-anthropic-v1",
                "imageMaxSide": 1024,
                "allowNetworkTransmission": true
            ],
            "transcriptionBackend": TranscriptionBackendKind.appleOnDevice.rawValue
        ]
        try JSONSerialization.data(withJSONObject: anthropicLegacy).write(to: url)
        let loadedAnt = try XCTUnwrap(PreferencesStore.load(from: url))
        let launchedAnt = AppLaunch.parsePreferences(["app"], hasKey: true, saved: loadedAnt, hasOpenAIKey: true)
        XCTAssertEqual(launchedAnt.transcriptionBackend, .appleOnDevice)

        let practiceLegacy: [String: Any] = [
            "model": [
                "provider": ModelProviderKind.openAIResponses.rawValue,
                "modelID": "gpt-6.1-terra",
                "reasoningEffort": ReasoningEffort.none.rawValue,
                "speedTier": ModelSpeedTier.fast.rawValue,
                "endpointURL": "wss://api.openai.com/v1/responses",
                "streamID": "main",
                "promptCacheKey": "computah-live-terra-v1",
                "imageMaxSide": 1024,
                "allowNetworkTransmission": false
            ],
            "useOfflinePractice": true,
            "transcriptionBackend": TranscriptionBackendKind.appleOnDevice.rawValue
        ]
        try JSONSerialization.data(withJSONObject: practiceLegacy).write(to: url)
        let loadedPractice = try XCTUnwrap(PreferencesStore.load(from: url))
        let launchedPractice = AppLaunch.parsePreferences(["app"], hasKey: true, saved: loadedPractice, hasOpenAIKey: true)
        XCTAssertEqual(launchedPractice.transcriptionBackend, .appleOnDevice)
    }

    // MARK: - 2. Empty & Noise VAD Rejection

    /// Deterministic xorshift64 PRNG so noise tests never depend on system randomness.
    private struct SeededRNG {
        var state: UInt64
        mutating func nextFloat() -> Float {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Float(Double(state & 0xFFFF_FFFF) / Double(UInt32.max)) * 2.0 - 1.0
        }
    }

    private func runVADCount(_ samples: [Float], sampleRate: Double = 24_000) -> (onsets: Int, ends: Int) {
        let meter = VoiceActivityMeter()
        let lead = [Float](repeating: 0, count: Int(sampleRate * 0.4))
        let tail = [Float](repeating: 0, count: Int(sampleRate * 1.6))
        let all = lead + samples + tail
        let step = Int(sampleRate * 0.02)
        var onsets = 0
        var ends = 0
        for start in stride(from: 0, to: all.count, by: step) {
            let chunk = Array(all[start..<min(all.count, start + step)])
            let res = meter.analyze(samples: chunk, sampleRate: sampleRate)
            if res.speechOnset { onsets += 1 }
            if res.speechEnd { ends += 1 }
        }
        return (onsets, ends)
    }

    func testNonSpeechNoiseProfilesNeverTriggerEmptyVADCommits() {
        let sr = 24_000.0
        let count = Int(sr * 1.2) // 1.2 s of noise
        var rng = SeededRNG(state: 0xC0FFEE_1234_5678)

        let hum60Hz = (0..<count).map { i in
            Float(0.15 * sin(2.0 * Double.pi * 60.0 * Double(i) / sr))
        }
        let hvacRumble = (0..<count).map { i in
            Float(0.20 * sin(2.0 * Double.pi * 50.0 * Double(i) / sr)
                  + 0.08 * sin(2.0 * Double.pi * 35.0 * Double(i) / sr))
        }
        let dcOffset = [Float](repeating: 0.20, count: count)
        let whiteNoise = (0..<count).map { _ in rng.nextFloat() * 0.14 }

        var pinkAcc: Float = 0
        let pinkFanNoise: [Float] = (0..<count).map { _ in
            pinkAcc = 0.92 * pinkAcc + 0.14 * rng.nextFloat()
            return pinkAcc
        }

        // Rapid mechanical keyboard typing (10 clicks/sec, 12 ms damped broadband bursts)
        var keyboardClicks = [Float](repeating: 0, count: count)
        for k in 0..<12 {
            let start = Int((Double(k) * 0.095 + 0.02) * sr)
            for j in 0..<min(300, count - start) {
                let env = Float(exp(-Double(j) / 55.0))
                keyboardClicks[start + j] = 0.55 * env * rng.nextFloat()
            }
        }

        // Low-frequency desk thumps (45 Hz damped bumps every 220 ms)
        var deskThumps = [Float](repeating: 0, count: count)
        for k in 0..<5 {
            let start = Int((Double(k) * 0.22 + 0.05) * sr)
            for j in 0..<min(2400, count - start) {
                let env = Float(exp(-Double(j) / 600.0))
                deskThumps[start + j] = 0.35 * env * Float(sin(2.0 * Double.pi * 45.0 * Double(j) / sr))
            }
        }

        let cases: [(String, [Float])] = [
            ("silence", [Float](repeating: 0, count: count)),
            ("60Hz hum", hum60Hz),
            ("50Hz HVAC rumble", hvacRumble),
            ("DC offset", dcOffset),
            ("broadband white noise", whiteNoise),
            ("pink fan noise", pinkFanNoise),
            ("keyboard typing clicks", keyboardClicks),
            ("desk thumps", deskThumps)
        ]

        var falseTriggers = 0
        for (label, samples) in cases {
            let res = runVADCount(samples, sampleRate: sr)
            if res.onsets > 0 || res.ends > 0 { falseTriggers += 1 }
            XCTAssertEqual(res.onsets, 0, "\(label) should not raise speechOnset")
            XCTAssertEqual(res.ends, 0, "\(label) should not commit an empty turn")
        }
        XCTAssertEqual(falseTriggers, 0)
    }

    /// A real voice: its pitch sits between the analysis bands' centres, it wobbles, its harmonics are
    /// shaped by the vowel, and it pauses for breath between sentences. Each sentence must start and end
    /// a turn; before, frames that just missed onset raised the noise floor until the voice was ignored.
    func testAVoicePitchedBetweenTheBandsIsHeardSentenceAfterSentence() {
        let sr = 24_000.0
        var rng = SeededRNG(state: 0x5EED_0F_5EEC4)
        // Vowel resonances (centre, width) cycling per syllable: "ah", "ee", "oo".
        let vowels: [[(Double, Double)]] = [[(730, 90), (1090, 110), (2440, 170)],
                                            [(270, 60), (2290, 100), (3010, 120)],
                                            [(300, 70), (870, 90), (2240, 150)]]
        var samples: [Float] = []
        var phase = 0.0
        for sentence in 0..<6 {
            let length = Int(sr * 1.6)
            var voice: [Float] = []
            voice.reserveCapacity(length)
            var gains = [Double](repeating: 0, count: 16)
            let invSqrtK = (1...16).map { 1.0 / Double($0).squareRoot() }
            for i in 0..<length {
                let t = Double(i) / sr
                let f0 = (255 + 18 * sin(2 * .pi * 0.7 * t + Double(sentence))) * (1 + 0.01 * Double(rng.nextFloat()))
                phase += 2 * .pi * f0 / sr
                if i % 480 == 0 {
                    let syllable = Int(t * 4.2) % vowels.count
                    let formants = vowels[syllable]
                    for k in 1...16 {
                        let h = Double(k) * f0
                        var g = 0.0
                        for (c, w) in formants {
                            let d = (h - c) / w
                            g += 1.0 / (1.0 + d * d)
                        }
                        gains[k - 1] = g * invSqrtK[k - 1]
                    }
                }
                let envelope = 0.55 + 0.45 * sin(2 * .pi * 4.2 * t)
                let twoCos = 2.0 * cos(phase)
                var sPrev2 = 0.0
                var sPrev1 = sin(phase)
                var v = gains[0] * sPrev1
                for k in 2...16 {
                    let sCur = twoCos * sPrev1 - sPrev2
                    sPrev2 = sPrev1
                    sPrev1 = sCur
                    v += gains[k - 1] * sCur
                }
                voice.append(Float(envelope * v))
            }
            // An ordinary speaking level at the microphone: about 0.07 RMS.
            let rms = (voice.reduce(0) { $0 + $1 * $1 } / Float(voice.count)).squareRoot()
            samples += voice.map { $0 * 0.07 / rms + rng.nextFloat() * 0.004 }
            // A breath between sentences: quiet noise, long enough to end the turn.
            samples += (0..<Int(sr * 1.4)).map { _ in rng.nextFloat() * 0.006 }
        }
        let res = runVADCount(samples, sampleRate: sr)
        XCTAssertEqual(res.onsets, 6, "every sentence should start a turn")
        XCTAssertEqual(res.ends, 6, "every sentence should end its turn")
    }

    // MARK: - 3. GPTLiveTranscribeClient Buffer Hygiene

    func testGPTLiveTranscribeSkipsEmptyCommitAndClearsLongIdleSilence() async throws {
        let ws = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        try await client.start()

        // Committing with zero appended audio must not emit an empty commit frame.
        await client.commitTurn(endedAtMonotonicNS: 1_000_000_000)
        let afterEmpty = ws.sentJSONObjects().compactMap { $0["type"] as? String }
        XCTAssertEqual(afterEmpty, ["session.update"])

        // Stream 2.4 seconds of idle silence (120 x 20ms chunks) before speech onset.
        for seq: UInt64 in 1...120 {
            let chunk = AudioChunk(
                sequence: seq,
                captureMonotonicNS: seq * 20_000_000,
                sampleRate: 24_000,
                pcm16Data: Data(repeating: UInt8(seq), count: 960),
                isSpeech: false
            )
            await client.appendAudioChunk(chunk, speechOnset: false)
        }
        let speechChunk = AudioChunk(
            sequence: 121,
            captureMonotonicNS: 121 * 20_000_000,
            sampleRate: 24_000,
            pcm16Data: Data(repeating: 200, count: 960),
            isSpeech: true
        )
        await client.appendAudioChunk(speechChunk, speechOnset: true)
        await client.commitTurn(endedAtMonotonicNS: 122 * 20_000_000)

        let types = ws.sentJSONObjects().compactMap { $0["type"] as? String }
        XCTAssertTrue(types.contains("input_audio_buffer.clear"), "stale idle silence should clear before speech commits")
        XCTAssertEqual(types.last, "input_audio_buffer.commit")
        // What was said just before the meter noticed is sent again after the clear, in order, up to the speech itself.
        let events = ws.sentJSONObjects()
        let clear = try XCTUnwrap(events.lastIndex { $0["type"] as? String == "input_audio_buffer.clear" })
        let kept = events[clear...].compactMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.first } }.map(Int.init)
        let first = try XCTUnwrap(kept.first)
        XCTAssertGreaterThan(kept.count, 3)
        XCTAssertEqual(kept, Array(first...120) + [200])
        let cleared = events[..<clear].compactMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.first } }.map(Int.init)
        XCTAssertTrue(cleared.contains(first), "the clear dropped audio that is then sent again")
        await client.stop()
    }

    // MARK: - 4. Offline Clip-Replay End-of-Speech Harness (Recorded + Synthetic + Corrections)

    private struct ClipResult {
        let label: String
        let category: String
        let turns: Int
        let endpointMS: Int?
    }

    private static func loadWAV(_ url: URL) throws -> (sampleRate: Double, samples: [Float]) {
        let data = try Data(contentsOf: url)
        guard data.count >= 44,
              let fmtRange = data.range(of: Data("fmt ".utf8)),
              let dataRange = data.range(of: Data("data".utf8))
        else { return (24_000, []) }
        let srOffset = fmtRange.upperBound + 8
        let sr = UInt32(data[srOffset])
            | (UInt32(data[srOffset + 1]) << 8)
            | (UInt32(data[srOffset + 2]) << 16)
            | (UInt32(data[srOffset + 3]) << 24)
        let samples: [Float] = data[(dataRange.upperBound + 4)...].withUnsafeBytes { raw in
            let count = raw.count / 2
            guard count > 0, let base = raw.baseAddress else { return [] }
            var floats = [Float](repeating: 0, count: count)
            var scale: Float = 1.0 / 32_768.0
            if Int(bitPattern: base) & 1 == 0 {
                vDSP_vflt16(base.assumingMemoryBound(to: Int16.self), 1, &floats, 1, vDSP_Length(count))
            } else {
                var aligned = [Int16](repeating: 0, count: count)
                _ = aligned.withUnsafeMutableBytes { memcpy($0.baseAddress!, base, count * 2) }
                vDSP_vflt16(aligned, 1, &floats, 1, vDSP_Length(count))
            }
            floats.withUnsafeMutableBufferPointer { buf in
                vDSP_vsmul(buf.baseAddress!, 1, &scale, buf.baseAddress!, 1, vDSP_Length(count))
            }
            return floats
        }
        return (Double(sr), samples)
    }

    private static func replayClip(
        label: String,
        category: String,
        samples: [Float],
        sampleRate: Double,
        partialAtPause: (pauseSampleIndex: Int, text: String)? = nil
    ) -> ClipResult {
        let meter = VoiceActivityMeter()
        let lead = [Float](repeating: 0, count: Int(sampleRate * 0.4))
        let tail = [Float](repeating: 0, count: Int(sampleRate * 2.0))
        let all = lead + samples + tail
        let step = Int(sampleRate * 0.02)
        let pauseIndex = partialAtPause.map { lead.count + $0.pauseSampleIndex }

        var turns = 0
        var lastEndMS: Int?
        var appliedPartial = false

        for start in stride(from: 0, to: all.count, by: step) {
            if let pauseIndex, !appliedPartial, start >= pauseIndex, let text = partialAtPause?.text {
                meter.transcriptLooksUnfinished = SpeechEndpointer.looksUnfinished(text)
                appliedPartial = true
            }
            let chunk = Array(all[start..<min(all.count, start + step)])
            let res = meter.analyze(samples: chunk, sampleRate: sampleRate)
            if res.speechEnd {
                turns += 1
                lastEndMS = meter.lastEndSilenceMS
            }
        }
        return ClipResult(label: label, category: category, turns: turns, endpointMS: lastEndMS)
    }

    /// Speaks every phrase. Starting `say` costs far more than a phrase, so each voice and rate runs once with a
    /// long silence between phrases, and the recording is split there. Speaking is several times slower than the
    /// test itself, so recordings are kept in the user's caches; new words, voices or a macOS update record again.
    private static func synthesizeBatch(_ specs: [(voice: String, rate: Int, text: String)]) throws -> [[Float]] {
        let folder = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("clanker-test-voices")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let groups = Dictionary(grouping: specs.indices) { "\(specs[$0].voice) \(specs[$0].rate)" }.values
        let recordings = try groups.map { ids -> (ids: [Int], url: URL, take: (process: Process, url: URL)?) in
            let arguments = ["-v", specs[ids[0]].voice, "-r", String(specs[ids[0]].rate), "--file-format=WAVE", "--data-format=LEI16@24000",
                             ids.map { specs[$0].text }.joined(separator: " [[slnc 3000]] ")]
            let name = SHA256.hash(data: Data((arguments + [ProcessInfo.processInfo.operatingSystemVersionString]).joined(separator: "\n").utf8))
            let kept = folder.appendingPathComponent(name.map { String(format: "%02x", $0) }.joined() + ".wav")
            guard !FileManager.default.fileExists(atPath: kept.path) else { return (ids, kept, nil) }
            let take = folder.appendingPathComponent("take-\(UUID().uuidString).wav")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-o", take.path] + arguments
            try p.run()
            return (ids, kept, (p, take))
        }
        var out = Array(repeating: [Float](), count: specs.count)
        for (ids, kept, take) in recordings {
            if let take {
                take.process.waitUntilExit()
                XCTAssertEqual(take.process.terminationStatus, 0)
            }
            let clips = split(try loadWAV(take?.url ?? kept).samples, atSilenceOf: 2 * 24_000)
            guard clips.count == ids.count else {
                XCTFail("\(clips.count) recordings for \(ids.count) phrases")
                try? FileManager.default.removeItem(at: take?.url ?? kept)
                continue
            }
            if let take { _ = try? FileManager.default.replaceItemAt(kept, withItemAt: take.url) }
            for (id, clip) in zip(ids, clips) { out[id] = clip }
        }
        return out
    }

    private static func split(_ samples: [Float], atSilenceOf gap: Int) -> [[Float]] {
        var clips: [[Float]] = [], start: Int?, last = 0
        samples.withUnsafeBufferPointer { s in
            var i = 0
            while i < s.count {
                if abs(s[i]) > 0.002 {
                    if let from = start, i - last > gap { clips.append(Array(s[from...last])); start = i }
                    if start == nil { start = i }
                    last = i
                }
                i += 1
            }
            if let from = start { clips.append(Array(s[from...last])) }
        }
        return clips
    }

    private static func percentile(_ values: [Int], p: Double) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    func testClipReplayEndOfSpeechLatencyAndZeroSplits() throws {
        var results: [ClipResult] = []

        // 1. Recorded assets (only when CLIP_REPLAY_ASSETS_DIR names a folder of them)
        if let folder = ProcessInfo.processInfo.environment["CLIP_REPLAY_ASSETS_DIR"],
           let files = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil) {
            for url in files.filter({ $0.pathExtension == "wav" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let (sr, samples) = try Self.loadWAV(url)
                results.append(Self.replayClip(label: url.lastPathComponent, category: "recorded", samples: samples, sampleRate: sr))
            }
        }

        let fullSweep = ProcessInfo.processInfo.environment["RUN_CLIP_REPLAY_BENCH"] == "1"

        // 2. Regular & multi-clause synthetic clips
        let regularPhrases = fullSweep ? [
            "scroll down",
            "open Safari",
            "show me the ticket prices",
            "Click the blue button in the top right corner of the window.",
            "Open Safari, go to the weather page, and tell me if it will rain tomorrow.",
            "Find the email from Sarah about the budget, then reply that I agree.",
            "Draw a circle around the export button, and label it with the word export.",
            "Hmm, okay, so, close this window, and then open the calendar.",
            "Scroll down to the bottom of the page and click on the link that says terms.",
            "Move this file to the documents folder, then rename it to report final."
        ] : [
            "scroll down",
            "Click the blue button in the top right corner of the window.",
            "Open Safari, go to the weather page, and tell me if it will rain tomorrow.",
            "Hmm, okay, so, close this window, and then open the calendar."
        ]
        var regularSpecs: [(voice: String, rate: Int, text: String)] = []
        let regularVoices = fullSweep ? [(150, "Samantha"), (175, "Samantha"), (190, "Daniel")] : [(150, "Samantha"), (190, "Daniel")]
        for (rate, voice) in regularVoices {
            for phrase in regularPhrases { regularSpecs.append((voice, rate, phrase)) }
        }
        let regularAudio = try Self.synthesizeBatch(regularSpecs)
        for (spec, samples) in zip(regularSpecs, regularAudio) {
            results.append(Self.replayClip(label: "\(spec.voice)@\(spec.rate): \(spec.text.prefix(36))", category: "regular", samples: samples, sampleRate: 24_000))
        }

        // 3. Correction clips (must never split into two turns)
        let correctionPhrases = fullSweep ? [
            "actually, Saturday",
            "find two seats for Friday, actually Saturday",
            "scroll down, wait, actually scroll up",
            "open my browser and find train tickets for tomorrow, no, I meant next Tuesday",
            "find a flight to Boston, actually I meant Austin, and keep it below three hundred dollars",
            "next tab, no, go back to the previous one",
            "scroll up a bit, actually don't move anything",
            "I said fifteen dollars, not fifty, keep the first option"
        ] : [
            "find two seats for Friday, actually Saturday",
            "scroll down, wait, actually scroll up",
            "find a flight to Boston, actually I meant Austin, and keep it below three hundred dollars"
        ]
        var corrSpecs: [(voice: String, rate: Int, text: String)] = []
        for rate in [145, 175] {
            for phrase in correctionPhrases { corrSpecs.append(("Samantha", rate, phrase)) }
        }
        let corrAudio = try Self.synthesizeBatch(corrSpecs)
        for (spec, samples) in zip(corrSpecs, corrAudio) {
            results.append(Self.replayClip(label: "corr@\(spec.rate): \(spec.text.prefix(36))", category: "correction", samples: samples, sampleRate: 24_000))
        }

        // 4. Deliberately paused mid-sentence / paused correction clips (700–850 ms pause)
        let pausedClauses: [(String, String, Int, String)] = [
            ("actually,", "Saturday", 700, "actually,"),
            ("open the", "settings window", 850, "open the"),
            ("click on", "the export button", 850, "click on"),
            ("scroll down and", "click the blue button", 850, "scroll down and")
        ]
        let pausedSpecs = pausedClauses.flatMap { [("Samantha", 165, $0.0), ("Samantha", 165, $0.1)] }
        let pausedAudio = try Self.synthesizeBatch(pausedSpecs)
        for (i, clause) in pausedClauses.enumerated() {
            let a = pausedAudio[i * 2]
            let b = pausedAudio[i * 2 + 1]
            let gap = [Float](repeating: 0, count: 24 * clause.2)
            results.append(Self.replayClip(
                label: "paused(\(clause.2)ms): \(clause.0) ... \(clause.1)",
                category: "paused_clause",
                samples: a + gap + b,
                sampleRate: 24_000,
                partialAtPause: (a.count, clause.3)
            ))
        }

        let splits = results.filter { $0.turns != 1 }
        let correctionSplits = results.filter { $0.category == "correction" && $0.turns != 1 }
        let pausedSplits = results.filter { $0.category == "paused_clause" && $0.turns != 1 }
        let latencies = results.filter { $0.category != "paused_clause" }.compactMap(\.endpointMS)
        let p50 = Self.percentile(latencies, p: 0.50)
        let p95 = Self.percentile(latencies, p: 0.95)
        let minMS = latencies.min() ?? 0
        let maxMS = latencies.max() ?? 0

        print("CLIP_REPLAY n=\(results.count) splits=\(splits.count) correction_splits=\(correctionSplits.count) paused_splits=\(pausedSplits.count) endpoint_p50=\(p50)ms endpoint_p95=\(p95)ms min=\(minMS)ms max=\(maxMS)ms")
        for s in splits {
            print("  SPLIT: [\(s.category)] \(s.label) -> turns=\(s.turns)")
        }

        XCTAssertEqual(splits.count, 0, "Zero clips should split into multiple turns or drop")
        XCTAssertEqual(correctionSplits.count, 0, "Corrections must stay in one turn")
        XCTAssertEqual(pausedSplits.count, 0, "Unfinished paused clauses must stay in one turn")
        XCTAssertLessThanOrEqual(p50, 560, "Median end-of-speech wait should drop substantially below 960 ms")
        XCTAssertLessThanOrEqual(p95, 700, "p95 end-of-speech wait should drop substantially below 960 ms")
    }

    func testLocalCommandRecognition() {
        let english = AppleOnDeviceTranscriber.recognitionRequest(for: Locale(identifier: "en-US"))
        XCTAssertTrue(english.requiresOnDeviceRecognition)
        XCTAssertTrue(english.shouldReportPartialResults)
        XCTAssertTrue(english.contextualStrings.contains { $0.contains("window") && $0.hasSuffix("and then") })
        XCTAssertTrue(english.contextualStrings.contains("no wait"))

        let turkish = AppleOnDeviceTranscriber.recognitionRequest(for: Locale(identifier: "tr-TR"))
        XCTAssertTrue(turkish.requiresOnDeviceRecognition)
        XCTAssertTrue(turkish.contextualStrings.isEmpty)
    }

    /// Mic audio at 48 kHz stereo reaches transcription as 24 kHz mono at the same pitch.
    func testMicAudioIsResampledToTwentyFourKilohertzMono() throws {
        let hw = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let converter = try XCTUnwrap(AVAudioConverter(from: hw, to: AudioVoicePipeline.speechFormat))
        var all: [Float] = []
        for block in 0..<10 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hw, frameCapacity: 960))
            buffer.frameLength = 960
            for ch in 0..<2 {
                let data = try XCTUnwrap(buffer.floatChannelData?[ch])
                for i in 0..<960 { data[i] = 0.5 * sin(2 * .pi * 440 * Float(block * 960 + i) / 48_000) }
            }
            all += AudioVoicePipeline.convert(buffer, with: converter)
        }
        XCTAssertEqual(Double(all.count), 4_800, accuracy: 120, "200 ms at 24 kHz")
        let crossings = zip(all.dropFirst(), all).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings), 2 * 440 * 0.2, accuracy: 12, "pitch preserved")
    }
}

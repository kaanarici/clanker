import Foundation
import XCTest
@testable import ClankerCore

private func tone(_ hz: Double, amplitude: Float, ms: Double, rate: Double = 24_000) -> [Float] {
    (0..<Int(rate * ms / 1000)).map { amplitude * Float(sin(2 * .pi * hz * Double($0) / rate)) }
}

private func hiss(_ ms: Double, amplitude: Float = 0.001, rate: Double = 24_000) -> [Float] {
    (0..<Int(rate * ms / 1000)).map { _ in Float.random(in: -amplitude...amplitude) }
}

final class MockWakeBackend: WakeWordSpeechBackend {
    var onTranscript: ((String) -> Void)?
    var begins = 0, cancels = 0
    var appended = 0
    var contextual: [String] = []

    func begin(contextualStrings: [String]) { begins += 1; contextual = contextualStrings }
    func append(_ samples: [Float], sampleRate: Double) { appended += samples.count }
    func end() {}
    func cancel() { cancels += 1 }
}

final class MockWakeSource: AudioSource {
    let sampleRate: Double = 24_000
    var onSamples: (([Float]) -> Void)?
    var onConfigurationChange: (() -> Void)?
    private(set) var isRunning = false
    var starts = 0
    /// How many of the next starts fail, as while a new device settles.
    var failures = 0

    func start() throws {
        starts += 1
        if failures > 0 { failures -= 1; throw Microphone.NoInput() }
        isRunning = true
    }
    func stop() { isRunning = false }
    func feed(_ samples: [Float]) { onSamples?(samples) }
}

final class WakeWordGateTests: XCTestCase {
    func testSilenceSkipsRecognitionAndOnsetReplaysPreRoll() {
        var gate = WakeWordGate()
        let quiet = gate.process(hiss(1000))
        XCTAssertTrue(quiet.samples.isEmpty, "silence never reaches the recognizer")
        XCTAssertFalse(quiet.onset)
        XCTAssertEqual(gate.bufferedSampleCount, gate.preRollCapacity, "only the last 540 ms are kept")

        let loud = gate.process(tone(1000, amplitude: 0.1, ms: 20))
        XCTAssertTrue(loud.onset)
        XCTAssertEqual(loud.samples.count, gate.preRollCapacity + gate.frameSize, "540 ms pre-roll plus the loud frame")
        XCTAssertEqual(gate.bufferedSampleCount, 0)
        gate.reset()
        XCTAssertFalse(gate.isOpen)
        _ = gate.process(hiss(300) + [0.01, 0.02])
        XCTAssertGreaterThan(gate.bufferedSampleCount, 0)
        gate.reset()
        XCTAssertEqual(gate.bufferedSampleCount, 0)
        XCTAssertFalse(gate.isOpen)
    }

    func testTailKeepsDecodingForOneSecondThenCloses() {
        var gate = WakeWordGate()
        _ = gate.process(hiss(200))
        _ = gate.process(tone(800, amplitude: 0.1, ms: 200))
        let early = gate.process(hiss(900))
        XCTAssertEqual(early.samples.count, 21_600, "quiet tail still goes to the recognizer")
        XCTAssertFalse(early.ended)
        let late = gate.process(hiss(200))
        XCTAssertTrue(late.ended)
        XCTAssertFalse(gate.isOpen)
        XCTAssertTrue(gate.process(hiss(100)).samples.isEmpty)
    }

    func testRoomModeRejectsDCAndRumbleButHearsSpeechBand() {
        var balanced = WakeWordGate(sensitivity: .balanced)
        XCTAssertTrue(balanced.process(tone(50, amplitude: 0.03, ms: 100)).onset, "balanced hears low rumble")

        var rumble = WakeWordGate(sensitivity: .room)
        XCTAssertFalse(rumble.process(tone(50, amplitude: 0.03, ms: 500)).onset, "room filters 50 Hz rumble")
        XCTAssertTrue(rumble.process(tone(1000, amplitude: 0.05, ms: 60)).onset, "and still hears the speech band")

        var offset = WakeWordGate(sensitivity: .room)
        XCTAssertFalse(offset.process([Float](repeating: 0.1, count: 12_000)).onset, "room filters a DC offset")
    }

    func testSameChunkEndAndImmediateOnsetStaySeparateOrderedSegmentsAndNaNSamplesStaySafe() {
        var gate = WakeWordGate()
        _ = gate.processSegments(hiss(200))
        _ = gate.processSegments(tone(800, amplitude: 0.1, ms: 60))
        // Consume 980 ms of the 1000 ms quiet tail (1 frame left before close).
        _ = gate.processSegments(hiss(980))
        XCTAssertTrue(gate.isOpen)
        // One buffer holds the final 20 ms closing frame AND an immediate 40 ms new utterance.
        let boundary = hiss(20) + tone(800, amplitude: 0.1, ms: 40)
        let segments = gate.processSegments(boundary)
        XCTAssertEqual(segments.count, 2, "end and immediate onset in one chunk must split into ordered segments")
        XCTAssertTrue(segments[0].ended)
        XCTAssertFalse(segments[0].onset)
        XCTAssertTrue(segments[1].onset)
        XCTAssertFalse(segments[1].ended)
        XCTAssertTrue(gate.isOpen)

        // Tiny sampleRate and NaN samples in room mode must never trap, hang, or poison the high-pass filter.
        var tiny = WakeWordGate(sampleRate: 1, sensitivity: .room)
        _ = tiny.processSegments([.nan, .infinity, -.infinity, 0.0, 0.0])
        var room = WakeWordGate(sensitivity: .room)
        var poison = tone(1000, amplitude: 0.05, ms: 20)
        poison[0] = .nan
        _ = room.processSegments(poison)
        let after = room.processSegments(tone(1000, amplitude: 0.05, ms: 60))
        XCTAssertTrue(after.contains { $0.onset || !$0.samples.isEmpty })
        XCTAssertTrue(room.noiseFloor.isFinite)
    }
}

final class WakeWordMatcherTests: XCTestCase {
    func testTalkingAboutAComputerDoesNotConsumeTheNextWake() {
        var m = WakeWordMatcher()
        let now = Date()
        for mention in ["My computer", "Is the computer on?", "Use this computer to open Notes"] {
            XCTAssertNil(m.consider(mention, at: now))
        }
        for address in ["Yeah, hey computer, open Notes", "Oh, computer", "Well, computer", "Please, computer"] {
            XCTAssertEqual(m.match(address), "computer", address)
        }
        XCTAssertEqual(m.consider("Okay, hey computer, open Notes", at: now), "computer")
        XCTAssertEqual(WakeWordMatcher(phrases: ["hey computer"]).match("hey computer"), "hey computer")
    }

    func testMatcherWholeWordsPhrasesParseAndCooldown() {
        var m = WakeWordMatcher()
        for yes in ["computer", "Hey, computer!", "COMPUTER.", "computer, open Safari"] { XCTAssertEqual(m.match(yes), "computer", yes) }
        for no in ["commuter", "compute", "supercomputer", "recomputer", "computers", ""] { XCTAssertNil(m.match(no), no) }

        let multi = WakeWordMatcher(phrases: ["Hey Computer", "jarvis"])
        XCTAssertEqual(multi.match("ok, hey computer open safari"), "hey computer")
        XCTAssertNil(multi.match("computer hey"))
        XCTAssertEqual(WakeWordMatcher.parse(" Computer , hey  Jarvis!, computer,, "), ["computer", "hey jarvis"])
        XCTAssertEqual(WakeWordMatcher.parse(" , "), ["computer"])

        let t0 = Date()
        XCTAssertNotNil(m.consider("computer", at: t0))
        XCTAssertNil(m.consider("computer", at: t0.addingTimeInterval(0.3)))
        XCTAssertNil(m.consider("computer open", at: t0.addingTimeInterval(2.4)))
        XCTAssertNotNil(m.consider("computer", at: t0.addingTimeInterval(2.6)))
        XCTAssertNotNil(m.consider("computer", at: t0.addingTimeInterval(-60)), "backward NTP clock jump must not freeze matching")
    }
}

@MainActor
final class WakeWordEngineTests: XCTestCase {
    private func makeEngine() -> (WakeWordEngine, MockWakeBackend, MockWakeSource) {
        let backend = MockWakeBackend(), source = MockWakeSource()
        let engine = WakeWordEngine(backend: backend, source: source)
        engine.permissionProblem = { nil }
        return (engine, backend, source)
    }

    func testArmsOnlyWhenEnabledAndPermitted() {
        let (engine, _, source) = makeEngine()
        XCTAssertEqual(engine.state, .off)
        XCTAssertFalse(source.isRunning)
        engine.permissionProblem = { "Needs Mic & Speech permission" }
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
        XCTAssertEqual(engine.state, .unavailable("Needs Mic & Speech permission"))
        XCTAssertFalse(source.isRunning)
        engine.permissionProblem = { nil }
        engine.refresh()
        XCTAssertEqual(engine.state, .armed)
        XCTAssertTrue(source.isRunning)
    }

    func testGateKeepsRecognizerAsleepUntilSound() {
        let (engine, backend, source) = makeEngine()
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
        source.feed(hiss(800))
        XCTAssertEqual(backend.begins, 0)
        XCTAssertEqual(backend.appended, 0)
        source.feed(tone(500, amplitude: 0.1, ms: 20))
        XCTAssertEqual(backend.begins, 1)
        XCTAssertEqual(backend.contextual, ["computer"])
        XCTAssertEqual(backend.appended, 12_960 + 480)
    }

    func testTriggerFiresOnceAndSuspendsBeforeCallback() {
        let (engine, backend, source) = makeEngine()
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
        var fired: [String] = []
        var runningAtCallback = true
        engine.onWakeTriggered = { phrase in
            fired.append(phrase)
            runningAtCallback = source.isRunning
        }
        source.feed(hiss(300) + tone(500, amplitude: 0.1, ms: 40))
        backend.onTranscript?("Comp")
        backend.onTranscript?("Computer")
        backend.onTranscript?("Computer open")
        XCTAssertEqual(fired, ["computer"])
        XCTAssertFalse(runningAtCallback, "the mic tap is closed before the voice session starts")
        XCTAssertEqual(engine.state, .suspendedForSession)
        XCTAssertEqual(engine.bufferedSampleCount, 0)
        XCTAssertGreaterThan(backend.cancels, 0)
    }

    func testLockAndSleepSuspendAndClearBuffers() {
        let (engine, _, source) = makeEngine()
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .room)
        source.feed(hiss(300))
        XCTAssertGreaterThan(engine.bufferedSampleCount, 0)
        engine.setScreenLocked(true)
        XCTAssertEqual(engine.state, .suspendedLocked)
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(engine.bufferedSampleCount, 0)
        engine.setScreenLocked(false)
        XCTAssertEqual(engine.state, .armed)
        source.feed(hiss(300))
        engine.setSleeping(true)
        XCTAssertEqual(engine.state, .suspendedLocked)
        XCTAssertEqual(engine.bufferedSampleCount, 0)
        engine.setSleeping(false)
        XCTAssertEqual(engine.state, .armed)
    }

    func testDeviceChangeRestartsWithEmptyBuffers() {
        let (engine, _, source) = makeEngine()
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
        source.feed(hiss(300))
        source.onConfigurationChange?()
        XCTAssertEqual(source.starts, 2)
        XCTAssertTrue(source.isRunning)
        XCTAssertEqual(engine.bufferedSampleCount, 0)
        XCTAssertEqual(engine.state, .armed)
    }

    /// Just after a headset change or waking from sleep the microphone often refuses the first try.
    func testAMicrophoneThatIsNotReadyYetIsTriedAgain() async {
        let (engine, _, source) = makeEngine()
        XCTAssertEqual(engine.retryDelays, WakeWordEngine.defaultRetryDelays)
        engine.retryDelays = [.milliseconds(10), .milliseconds(20)]
        engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
        source.failures = 2
        source.onConfigurationChange?()
        XCTAssertFalse(source.isRunning)
        let back = await waitUntil(3) { engine.state == .armed }
        XCTAssertTrue(back, "deaf to its name until something else wakes it")
        XCTAssertTrue(source.isRunning)
        // Turned off meanwhile, it stays off.
        source.failures = 1
        source.onConfigurationChange?()
        engine.configure(enabled: false, wakeWords: ["computer"], sensitivity: .balanced)
        try? await Task.sleep(for: .milliseconds(35))
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(engine.state, .off)
    }

    func testControllerSuspendsForVoiceAndRearmsAfter() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        let source = MockWakeSource(), backend = MockWakeBackend()
        ctrl.wakeWordEngine.permissionProblem = { nil }
        ctrl.wakeWordEngine.backend = backend
        ctrl.wakeWordEngine.source = source
        ctrl.wakeRearmDelay = 0
        XCTAssertEqual(ctrl.wakeWordState, .off)

        ctrl.preferences.wakeWordEnabled = true
        XCTAssertEqual(ctrl.wakeWordState, .armed)
        source.feed(hiss(300))
        XCTAssertGreaterThan(ctrl.wakeWordEngine.bufferedSampleCount, 0)

        ctrl.voiceState = .listening
        XCTAssertEqual(ctrl.wakeWordState, .suspendedForSession)
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(ctrl.wakeWordEngine.bufferedSampleCount, 0)

        ctrl.voiceState = .off
        XCTAssertEqual(ctrl.wakeWordState, .armed)
        XCTAssertTrue(source.isRunning)

        ctrl.preferences.wakeWords = ["hey computer"]
        ctrl.preferences.wakeWordSensitivity = .room
        XCTAssertEqual(ctrl.wakeWordEngine.wakeWords, ["hey computer"])

        ctrl.preferences.wakeWordEnabled = false
        XCTAssertEqual(ctrl.wakeWordState, .off)
        XCTAssertFalse(source.isRunning)
    }

    func testWakePostsSummonAndRearmsIfVoiceNeverStarts() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        let source = MockWakeSource(), backend = MockWakeBackend()
        ctrl.wakeWordEngine.permissionProblem = { nil }
        ctrl.wakeWordEngine.backend = backend
        ctrl.wakeWordEngine.source = source
        ctrl.wakeRearmDelay = 0
        ctrl.preferences.wakeWordEnabled = true

        var phrases: [String] = []
        let token = NotificationCenter.default.addObserver(forName: .wakeWordSummonVoice, object: ctrl, queue: nil) {
            phrases.append($0.userInfo?["phrase"] as? String ?? "")
        }
        defer { NotificationCenter.default.removeObserver(token) }
        source.feed(tone(500, amplitude: 0.1, ms: 40))
        backend.onTranscript?("hey computer")
        XCTAssertEqual(phrases, ["computer"])
        XCTAssertEqual(ctrl.wakeWordState, .armed, "nothing started a voice session, so it listens again")
    }

    func testAudioConfigurationChangedRecoversFromUnavailableMicrophone() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        let source = MockWakeSource(), backend = MockWakeBackend()
        source.failures = 10
        ctrl.wakeWordEngine.permissionProblem = { nil }
        ctrl.wakeWordEngine.backend = backend
        ctrl.wakeWordEngine.source = source
        ctrl.preferences.wakeWordEnabled = true
        guard case .unavailable = ctrl.wakeWordState else {
            return XCTFail("expected unavailable state when mic start fails, got \(ctrl.wakeWordState)")
        }

        // Plugging in a healthy input device triggers audioConfigurationChanged and re-arms immediately.
        source.failures = 0
        ctrl.wakeWordEngine.audioConfigurationChanged()
        XCTAssertEqual(ctrl.wakeWordState, .armed)
        XCTAssertTrue(source.isRunning)
        ctrl.preferences.wakeWordEnabled = false
    }

    func testDeinitStopsRunningSource() {
        let source = MockWakeSource(), backend = MockWakeBackend()
        do {
            let engine = WakeWordEngine(backend: backend, source: source)
            engine.permissionProblem = { nil }
            engine.configure(enabled: true, wakeWords: ["computer"], sensitivity: .balanced)
            XCTAssertTrue(source.isRunning)
        }
        XCTAssertFalse(source.isRunning, "WakeWordEngine deinit must stop its running AudioSource")
    }
}

final class WakeWordPreferencesTests: XCTestCase {

    func testOldFileWithoutWakeFieldsLoads() throws {
        let url = tempURL("wake.json")
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(CompanionPreferences())) as? [String: Any])
        for key in ["wakeWordEnabled", "wakeWords", "wakeWordSensitivity"] { old.removeValue(forKey: key) }
        old["spendCapUSD"] = 9
        try JSONSerialization.data(withJSONObject: old).write(to: url)

        let loaded = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertEqual(loaded.spendCapUSD, 9)
        XCTAssertFalse(loaded.wakeWordEnabled)
        XCTAssertEqual(loaded.wakeWords, ["computer"])
        XCTAssertEqual(loaded.wakeWordSensitivity, .balanced)

        var saved = loaded
        saved.wakeWordEnabled = true
        saved.wakeWords = ["hey computer", "jarvis"]
        saved.wakeWordSensitivity = .room
        PreferencesStore.save(saved, to: url)
        let back = try XCTUnwrap(PreferencesStore.load(from: url))
        XCTAssertTrue(back.wakeWordEnabled)
        XCTAssertEqual(back.wakeWords, ["hey computer", "jarvis"])
        XCTAssertEqual(back.wakeWordSensitivity, .room)
    }
}

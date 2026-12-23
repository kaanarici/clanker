import AppKit
import AVFoundation
import Foundation
import Speech

// Local wake word ("computer"): a cheap sound gate keeps the on-device recognizer asleep in silence,
// and a pre-roll buffer replays the start of the word once sound arrives. Nothing leaves the Mac.

public enum WakeWordState: Equatable, Sendable {
    case off
    case armed
    case suspendedForSession
    case suspendedLocked
    case unavailable(String)

    /// A short status line for Settings.
    public var caption: String {
        switch self {
        case .off: return "Off"
        case .armed: return "Armed"
        case .suspendedForSession: return "Paused while talking"
        case .suspendedLocked: return "Paused while the screen is locked"
        case .unavailable(let reason): return reason
        }
    }
}

public extension Notification.Name {
    /// Posted on the main thread when the wake word is heard; `userInfo["phrase"]` holds what matched.
    static let wakeWordSummonVoice = Notification.Name("ComputahLive.wakeWordSummonVoice")
}

// MARK: - Sound gate

public struct WakeWordGateOutput: Equatable, Sendable {
    /// Audio for the recognizer; empty while the room is quiet.
    public var samples: [Float] = []
    /// Sound just started; `samples` begins with the pre-roll.
    public var onset = false
    /// The post-sound tail ran out; the utterance is over.
    public var ended = false
}

/// 20 ms RMS gate with an adaptive noise floor. While quiet it only keeps the last 540 ms of audio;
/// on sound it hands that pre-roll plus live audio to the recognizer until a 1 s quiet tail passes.
public struct WakeWordGate: Sendable {
    public static let frameMS = 20.0
    public static let preRollMS = 540.0
    public static let tailMS = 1000.0
    static let roomCutoffHz: Float = 180
    static let roomBoost: Float = 1.5

    public let sampleRate: Double
    public var sensitivity: WakeWordSensitivity {
        didSet { if sensitivity != oldValue { reset() } }
    }
    public private(set) var isOpen = false
    public private(set) var noiseFloor: Float = 0.002

    private var ring: [Float]
    private var ringWrite = 0
    private var ringCount = 0
    private var pending: [Float] = []
    private var tailFramesLeft = 0
    private var hpPrimed = false
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0

    public init(sampleRate: Double = 24_000, sensitivity: WakeWordSensitivity = .balanced) {
        self.sampleRate = sampleRate
        self.sensitivity = sensitivity
        self.ring = Array(repeating: 0, count: Int(sampleRate * Self.preRollMS / 1000))
    }

    public var frameSize: Int { Int(sampleRate * Self.frameMS / 1000) }
    public var preRollCapacity: Int { ring.count }
    /// Audio held in memory right now (pre-roll plus an unfinished frame).
    public var bufferedSampleCount: Int { ringCount + pending.count }

    private var tailFrames: Int { Int(Self.tailMS / Self.frameMS) }
    private var minimumRMS: Float { sensitivity == .room ? 0.015 : 0.008 }
    private var floorRatio: Float { sensitivity == .room ? 4 : 3 }

    /// Drops every buffered sample and filter state.
    public mutating func reset() {
        ringWrite = 0
        ringCount = 0
        pending.removeAll()
        isOpen = false
        tailFramesLeft = 0
        hpPrimed = false
        hpPrevIn = 0
        hpPrevOut = 0
    }

    public mutating func process(_ samples: [Float]) -> WakeWordGateOutput {
        pending.append(contentsOf: samples)
        var out = WakeWordGateOutput()
        let size = frameSize
        var start = 0
        while pending.count - start >= size {
            let frame = conditioned(Array(pending[start..<start + size]))
            start += size
            processFrame(frame, into: &out)
        }
        pending.removeFirst(start)
        return out
    }

    private mutating func processFrame(_ frame: [Float], into out: inout WakeWordGateOutput) {
        let rms = (frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, frame.count))).squareRoot()
        let loud = rms > max(minimumRMS, noiseFloor * floorRatio)
        if isOpen {
            out.samples += frame
            if loud {
                tailFramesLeft = tailFrames
            } else {
                tailFramesLeft -= 1
                if tailFramesLeft <= 0 { isOpen = false; out.ended = true }
            }
        } else if loud {
            out.onset = true
            out.samples += preRoll() + frame
            ringWrite = 0
            ringCount = 0
            isOpen = true
            tailFramesLeft = tailFrames
        } else {
            for s in frame {
                ring[ringWrite] = s
                ringWrite = (ringWrite + 1) % ring.count
            }
            ringCount = min(ring.count, ringCount + frame.count)
            // Falls fast, rises slowly, so a steady hum raises the bar but a voice doesn't.
            noiseFloor = max(0.0001, rms < noiseFloor ? noiseFloor * 0.8 + rms * 0.2 : noiseFloor * 0.98 + rms * 0.02)
        }
    }

    private func preRoll() -> [Float] {
        let start = (ringWrite - ringCount + ring.count) % ring.count
        return (0..<ringCount).map { ring[(start + $0) % ring.count] }
    }

    /// Room mode: first-order high-pass near 180 Hz plus a mild boost, to drop desk thumps and AC rumble.
    private mutating func conditioned(_ frame: [Float]) -> [Float] {
        guard sensitivity == .room, let first = frame.first else { return frame }
        if !hpPrimed { hpPrevIn = first; hpPrevOut = 0; hpPrimed = true }
        let rc = 1 / (2 * Float.pi * Self.roomCutoffHz)
        let a = rc / (rc + 1 / Float(sampleRate))
        return frame.map { x in
            hpPrevOut = a * (hpPrevOut + x - hpPrevIn)
            hpPrevIn = x
            return hpPrevOut * Self.roomBoost
        }
    }
}

// MARK: - Phrase matcher

public struct WakeWordMatch: Equatable, Sendable {
    public let phrase: String
    /// Words said after the wake phrase in the same breath ("computer, open Safari" → "open safari").
    public let command: String
}

/// Whole-word match of any wake phrase in a transcript, with a cooldown so repeated partial results
/// for one utterance fire once.
public struct WakeWordMatcher: Sendable {
    public static let defaultPhrases = ["computer"]

    public private(set) var phrases: [String]
    public var cooldown: TimeInterval
    private var tokenized: [[String]]
    private var lastFiredAt: Date?

    public init(phrases: [String] = defaultPhrases, cooldown: TimeInterval = 2.5) {
        self.cooldown = cooldown
        self.phrases = []
        self.tokenized = []
        setPhrases(phrases)
    }

    public mutating func setPhrases(_ list: [String]) {
        let cleaned = Self.parse(list.joined(separator: ","))
        phrases = cleaned
        tokenized = cleaned.map { Self.tokens($0) }.sorted { $0.count > $1.count }
    }

    public static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    /// Comma-separated wake phrases, normalized and deduplicated; empty falls back to "computer".
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        let list = text.split(separator: ",")
            .map { tokens(String($0)).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return list.isEmpty ? defaultPhrases : list
    }

    public func match(_ transcript: String) -> WakeWordMatch? {
        let words = Self.tokens(transcript)
        for phrase in tokenized where phrase.count <= words.count {
            for i in 0...(words.count - phrase.count) where Array(words[i..<i + phrase.count]) == phrase {
                return WakeWordMatch(phrase: phrase.joined(separator: " "),
                                     command: words[(i + phrase.count)...].joined(separator: " "))
            }
        }
        return nil
    }

    /// A match, unless one already fired within the cooldown.
    public mutating func consider(_ transcript: String, at now: Date) -> WakeWordMatch? {
        if let last = lastFiredAt, now.timeIntervalSince(last) < cooldown { return nil }
        guard let found = match(transcript) else { return nil }
        lastFiredAt = now
        return found
    }
}

// MARK: - Speech and audio seams

/// Turns gated audio into text. Implementations may call `onTranscript` on any thread.
public protocol WakeWordSpeechBackend: AnyObject {
    var onTranscript: ((String) -> Void)? { get set }
    func begin(contextualStrings: [String])
    func append(_ samples: [Float], sampleRate: Double)
    func end()
    func cancel()
}

/// Microphone audio as mono floats at `sampleRate`. Callbacks may arrive on any thread.
public protocol AudioSource: AnyObject {
    var sampleRate: Double { get }
    var onSamples: (([Float]) -> Void)? { get set }
    var onConfigurationChange: (() -> Void)? { get set }
    var isRunning: Bool { get }
    func start() throws
    func stop()
}

/// Apple's on-device recognizer, kept warm between utterances; one request per gated utterance.
public final class AppleOnDeviceWakeRecognizer: WakeWordSpeechBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let localeIdentifier: String
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var handler: ((String) -> Void)?

    public var onTranscript: ((String) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    public init(localeIdentifier: String = "en-US") {
        self.localeIdentifier = localeIdentifier
    }

    public func begin(contextualStrings: [String]) {
        cancel()
        lock.withLock {
            if recognizer == nil { recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) }
            guard let rec = recognizer, rec.supportsOnDeviceRecognition else { return }
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.requiresOnDeviceRecognition = true
            req.shouldReportPartialResults = true
            req.contextualStrings = contextualStrings
            generation += 1
            let mine = generation
            request = req
            task = rec.recognitionTask(with: req) { [weak self] result, _ in
                guard let self, let text = result?.bestTranscription.formattedString else { return }
                let deliver = self.lock.withLock { self.generation == mine ? self.handler : nil }
                deliver?(text)
            }
        }
    }

    public func append(_ samples: [Float], sampleRate: Double) {
        guard let req = lock.withLock({ request }), !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: samples.count) }
        req.append(buffer)
    }

    public func end() {
        lock.withLock { request }?.endAudio()
    }

    public func cancel() {
        let (req, t) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            generation += 1
            defer { request = nil; task = nil }
            return (request, task)
        }
        req?.endAudio()
        t?.cancel()
    }
}

/// The default microphone tap, resampled to 24 kHz mono. Restarts are left to the engine.
public final class Microphone: AudioSource, @unchecked Sendable {
    struct NoInput: Error {}

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    public var onSamples: (([Float]) -> Void)?
    public var onConfigurationChange: (() -> Void)?
    public var sampleRate: Double { AudioVoicePipeline.speechFormat.sampleRate }
    public var isRunning: Bool { lock.withLock { engine != nil } }

    public init() {}

    public func start() throws {
        stop()
        let audioEngine = AVAudioEngine()
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0,
              let converter = AVAudioConverter(from: format, to: AudioVoicePipeline.speechFormat) else { throw NoInput() }
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.02), format: format) { [weak self] buffer, _ in
            let samples = AudioVoicePipeline.convert(buffer, with: converter)
            if !samples.isEmpty { self?.onSamples?(samples) }
        }
        do {
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
        ) { [weak self] _ in self?.onConfigurationChange?() }
        lock.withLock { engine = audioEngine }
    }

    public func stop() {
        let active = lock.withLock { () -> AVAudioEngine? in defer { engine = nil }; return engine }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        active?.inputNode.removeTap(onBus: 0)
        active?.stop()
    }
}

/// Audio-thread half of the engine: gate then recognizer, under one lock.
final class WakeWordListenPath: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var gate = WakeWordGate()
    private var live = false
    private var contextual: [String] = []
    private var speech: WakeWordSpeechBackend

    init(backend: WakeWordSpeechBackend) { speech = backend }

    var backend: WakeWordSpeechBackend {
        get { lock.withLock { speech } }
        set { lock.withLock { speech.cancel(); speech = newValue } }
    }

    var bufferedSampleCount: Int { lock.withLock { gate.bufferedSampleCount } }

    func configure(sampleRate: Double, sensitivity: WakeWordSensitivity, contextual: [String]) {
        lock.withLock {
            if gate.sampleRate != sampleRate { gate = WakeWordGate(sampleRate: sampleRate, sensitivity: sensitivity) }
            gate.sensitivity = sensitivity
            self.contextual = contextual
        }
    }

    /// Wipes buffered audio and drops any recognition in flight.
    func reset(live: Bool) {
        lock.withLock {
            self.live = live
            gate.reset()
            speech.cancel()
        }
    }

    func ingest(_ samples: [Float]) {
        lock.withLock {
            guard live else { return }
            let out = gate.process(samples)
            if out.onset { speech.begin(contextualStrings: contextual) }
            if live, !out.samples.isEmpty { speech.append(out.samples, sampleRate: gate.sampleRate) }
            if live, out.ended { speech.end() }
        }
    }
}

// MARK: - Engine

/// Listens for the wake word only while enabled, permitted, unlocked, awake and not already in a voice
/// session. On a match it closes its microphone tap and wipes its audio before telling anyone, so the
/// voice pipeline never shares the microphone with it.
@MainActor
public final class WakeWordEngine: ObservableObject {
    @Published public private(set) var state: WakeWordState = .off
    @Published public private(set) var armedSince: Date?
    @Published public private(set) var lastTriggeredPhrase: String?

    public var onWakeTriggered: ((String) -> Void)?
    /// A reason the engine can't listen (permissions, no on-device speech), or nil.
    public var permissionProblem: () -> String? = WakeWordEngine.systemPermissionProblem
    public var now: () -> Date = Date.init

    public var backend: WakeWordSpeechBackend {
        get { path.backend }
        set { path.backend = newValue; wireBackend() }
    }
    public var source: AudioSource {
        didSet { oldValue.stop(); wireSource(); reconcile() }
    }

    private let path: WakeWordListenPath
    private var matcher = WakeWordMatcher()
    private var enabled = false
    private var sensitivity: WakeWordSensitivity = .balanced
    private var voiceActive = false
    private var screenLocked = false
    private var sleeping = false
    private var observing = false
    /// A device that just changed, or a Mac that just woke, may refuse the microphone at first.
    private static let retryDelays: [Duration] = [.milliseconds(100), .milliseconds(400), .seconds(1), .seconds(2), .seconds(5)]
    private var retry: Task<Void, Never>?

    public init(backend: WakeWordSpeechBackend = AppleOnDeviceWakeRecognizer(),
                source: AudioSource = Microphone()) {
        self.path = WakeWordListenPath(backend: backend)
        self.source = source
        wireBackend()
        wireSource()
    }

    public var wakeWords: [String] { matcher.phrases }
    /// Audio the gate holds right now; zero whenever the engine isn't armed.
    public var bufferedSampleCount: Int { path.bufferedSampleCount }

    public func configure(enabled: Bool, wakeWords: [String], sensitivity: WakeWordSensitivity) {
        self.enabled = enabled
        self.sensitivity = sensitivity
        matcher.setPhrases(wakeWords)
        if enabled { observeSystem() }
        reconcile()
    }

    public func setVoiceSessionActive(_ active: Bool) { voiceActive = active; reconcile() }
    public func setScreenLocked(_ locked: Bool) { screenLocked = locked; reconcile() }
    public func setSleeping(_ asleep: Bool) { sleeping = asleep; reconcile() }
    /// Re-checks permissions, e.g. after the person grants them.
    public func refresh() { reconcile() }

    /// The input device changed: drop what was buffered and reopen the tap on the new device.
    public func audioConfigurationChanged() {
        guard source.isRunning else { return }
        stopListening()
        reconcile()
    }

    /// Feeds microphone audio; safe from any thread.
    public nonisolated func ingest(_ samples: [Float]) { path.ingest(samples) }

    /// Asks for microphone and speech access the first time the person turns the wake word on.
    public func requestPermissionsIfNeeded() {
        let done: @Sendable () -> Void = { DispatchQueue.main.async { MainActor.assumeIsolated { self.refresh() } } }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                done()
                if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in done() } }
            }
        } else if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in done() }
        }
    }

    public nonisolated static func systemPermissionProblem() -> String? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized
        else { return "Needs Mic & Speech permission" }
        guard SFSpeechRecognizer(locale: Locale(identifier: "en-US"))?.supportsOnDeviceRecognition == true
        else { return "On-device speech isn't available on this Mac" }
        return nil
    }

    func heard(_ transcript: String) {
        guard state == .armed, let found = matcher.consider(transcript, at: now()) else { return }
        lastTriggeredPhrase = found.phrase
        voiceActive = true
        reconcile()
        onWakeTriggered?(found.phrase)
    }

    private func reconcile(attempt: Int = 0) {
        retry?.cancel()
        retry = nil
        let next: WakeWordState
        if !enabled { next = .off }
        else if screenLocked || sleeping { next = .suspendedLocked }
        else if voiceActive { next = .suspendedForSession }
        else if let problem = permissionProblem() { next = .unavailable(problem) }
        else { next = .armed }

        guard next == .armed else { stopListening(); setState(next); return }
        path.configure(sampleRate: source.sampleRate, sensitivity: sensitivity, contextual: matcher.phrases)
        if !source.isRunning {
            path.reset(live: true)
            do {
                try source.start()
            } catch {
                stopListening()
                setState(.unavailable("Microphone isn't available"))
                guard attempt < Self.retryDelays.count else { return }
                retry = Task { [weak self] in
                    try? await Task.sleep(for: Self.retryDelays[attempt])
                    guard !Task.isCancelled else { return }
                    self?.reconcile(attempt: attempt + 1)
                }
                return
            }
        }
        setState(next)
    }

    private func setState(_ next: WakeWordState) {
        guard next != state else { return }
        state = next
        armedSince = next == .armed ? now() : nil
    }

    private func stopListening() {
        if source.isRunning { source.stop() }
        path.reset(live: false)
    }

    private func wireBackend() {
        path.backend.onTranscript = { [weak self] text in
            Self.onMain { self?.heard(text) }
        }
    }

    private func wireSource() {
        source.onSamples = { [path] samples in path.ingest(samples) }
        source.onConfigurationChange = { [weak self] in
            Self.onMain { self?.audioConfigurationChanged() }
        }
    }

    private nonisolated static func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    private func observeSystem() {
        guard !observing else { return }
        observing = true
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setScreenLocked(true) }
        }
        distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setScreenLocked(false) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSleeping(true) }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSleeping(false) }
        }
    }
}

import AVFoundation

public struct AudioChunk: Sendable {
    public let sequence: UInt64
    public let captureMonotonicNS: UInt64
    public let sampleRate: Double
    public let pcm16Data: Data
    public let isSpeech: Bool
}

/// Independent microphone capture & voice state pipeline.
public final class AudioVoicePipeline: @unchecked Sendable {
    public let meter = VoiceActivityMeter()
    private let cueSynth = VoiceCueSynthesizer()
    private let lock = NSLock()

    public var voiceState: VoiceState { lock.withLock { state } }
    private var state = VoiceState.off
    private var source: AudioSource?
    private var startingSource: AudioSource?
    /// Tests bring their own microphone.
    var makeSource: () -> AudioSource = { Microphone() }
    var mayListen: () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    /// How long a new device gets to settle, try by try.
    var restartDelays = [0.1, 0.4, 1, 2]
    /// A microphone that delivers nothing for this long has died without a word. A quiet room still delivers.
    var silentDeathSec = 2.0
    private var lastDeliveryNS: UInt64 = 0
    private var restartGeneration: UInt64 = 0
    private var restarting = false
    /// The microphone went away and none took its place.
    public var onLost: (@Sendable () -> Void)?
    private var sequence: UInt64 = 0

    public var onAudioChunk: (@Sendable (AudioChunk, Bool) -> Void)?
    public var onSpeechEnd: (@Sendable (UInt64) -> Void)?
    public var onMeterUpdate: (@Sendable (Float, [Float], Bool) -> Void)?

    public init() {}

    deinit {
        stopMicrophone(playCue: false)
    }

    public func startMicrophone(playCue: Bool = true) throws {
        guard mayListen() else {
            lock.withLock { state = .unavailable }
            return
        }
        let replaced = lock.withLock { () -> AudioSource? in
            let prev = source
            source = nil
            startingSource = nil
            restartGeneration &+= 1
            restarting = false
            state = .starting
            return prev
        }
        replaced?.stop()
        let mic = makeSource()
        lock.withLock {
            if state == .starting { startingSource = mic }
        }
        mic.onSamples = { [weak self] samples in
            self?.lock.withLock { self?.lastDeliveryNS = LiveClock.monotonicNanoseconds() }
            // macOS delivers 100 ms or longer buffers; 20 ms slices keep the end-of-speech timer fine-grained.
            for start in stride(from: 0, to: samples.count, by: 480) {
                self?.ingestFloatSamples(Array(samples[start..<min(samples.count, start + 480)]), sampleRate: Self.speechFormat.sampleRate)
            }
        }
        mic.onConfigurationChange = { [weak self, weak mic] in mic.map { self?.restart($0, attempt: 0) } }
        do { try mic.start() } catch {
            lock.withLock {
                if startingSource === mic { startingSource = nil }
                if state == .starting { state = .unavailable }
            }
            throw error
        }
        let installed: (Bool, AudioSource?) = lock.withLock {
            guard state == .starting, startingSource === mic else { return (false, nil) }
            startingSource = nil
            let prev = source
            source = mic
            state = .listening
            return (true, prev)
        }
        installed.1?.stop()
        guard installed.0 else {
            mic.stop()
            return
        }
        watch(mic, deaths: 0)
        if playCue { cueSynth.playCue(isStart: true) }
    }

    /// Opens the microphone again when it stops delivering, and gives up after three such deaths in a row.
    private func watch(_ mic: AudioSource, deaths: Int) {
        nonisolated(unsafe) let mic = mic
        let since = LiveClock.monotonicNanoseconds()
        Self.restarts.asyncAfter(deadline: .now() + silentDeathSec) { [weak self] in
            guard let self else { return }
            let status: (alive: Bool, quiet: Bool, busyRestarting: Bool) = self.lock.withLock {
                (self.source === mic, self.lastDeliveryNS < since, self.restarting)
            }
            guard status.alive else { return }
            guard !status.busyRestarting, status.quiet else { return self.watch(mic, deaths: 0) }
            LiveCompanionController.log("voice: microphone went silent")
            guard deaths < 2 else { self.onLost?(); return }
            try? self.reopen(mic)
            self.watch(mic, deaths: deaths + 1)
        }
    }

    /// Opening takes a moment. Turned off meanwhile, it must not stay open.
    private func reopen(_ mic: AudioSource) throws {
        try mic.start()
        if lock.withLock({ source !== mic }) { mic.stop() }
    }

    private static let restarts = DispatchQueue(label: "clanker.microphone")

    /// A headset came or went. The system has stopped the engine by then and says nothing more, so it is opened again
    /// on what is there now. Never from inside the notification: tearing the engine down there deadlocks.
    private func restart(_ mic: AudioSource, attempt: Int, expectedGen: UInt64? = nil) {
        let gen: UInt64? = lock.withLock {
            if attempt == 0 {
                guard source === mic || (state == .starting && startingSource === mic), !restarting else { return nil }
                restarting = true
                restartGeneration &+= 1
                return restartGeneration
            }
            guard source === mic || (state == .starting && startingSource === mic), restartGeneration == expectedGen else { return nil }
            return restartGeneration
        }
        guard let gen else { return }
        guard attempt < restartDelays.count else {
            lock.withLock { if restartGeneration == gen { restarting = false } }
            LiveCompanionController.log("voice: microphone lost")
            onLost?()
            return
        }
        nonisolated(unsafe) let mic = mic
        Self.restarts.asyncAfter(deadline: .now() + restartDelays[attempt]) { [weak self] in
            guard let self else { return }
            let shouldReopen = self.lock.withLock { () -> Bool in
                guard (self.source === mic || (self.state == .starting && self.startingSource === mic))
                        && self.restartGeneration == gen else {
                    if self.restartGeneration == gen { self.restarting = false }
                    return false
                }
                return true
            }
            guard shouldReopen else { return }
            do {
                try self.reopen(mic)
                self.lock.withLock { if self.restartGeneration == gen { self.restarting = false } }
                LiveCompanionController.log("voice: microphone changed")
            } catch { self.restart(mic, attempt: attempt + 1, expectedGen: gen) }
        }
    }

    /// While a reply is spoken aloud the microphone hears nothing, so the reply never answers itself.
    private var playingReply = false
    func setPlayingReply(_ value: Bool) { lock.withLock { playingReply = value } }

    /// Muted, the microphone keeps running but only silence goes out, so nothing can interrupt the model.
    public func setMuted(_ muted: Bool) {
        lock.withLock {
            if muted, state == .listening { state = .muted }
            if !muted, state == .muted { state = .listening }
        }
    }

    public func stopMicrophone(playCue: Bool = true) {
        let active = lock.withLock { () -> AudioSource? in
            defer { source = nil }
            startingSource = nil
            restartGeneration &+= 1
            restarting = false
            state = .off
            return source
        }
        if let active {
            active.stop()
            if playCue { cueSynth.playCue(isStart: false) }
        }
    }

    /// The format every audio chunk uses: 24 kHz mono float, sent on as PCM16.
    public static let speechFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    /// Resamples and downmixes one microphone buffer to `speechFormat`.
    public static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float] {
        let ratio = speechFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return [] }
        // One sample that is no number would stay in the meter's filters, and no word be heard again.
        return UnsafeBufferPointer(start: channel, count: Int(out.frameLength)).map { $0.isFinite ? $0 : 0 }
    }

    /// Feeds PCM float samples (either from live AVAudioEngine tap or synthetic offline rehearsal tests).
    @discardableResult
    public func ingestFloatSamples(_ samples: [Float], sampleRate: Double = 24_000.0) -> AudioChunk {
        let isMuted = lock.withLock { state == .muted || playingReply }
        let effective = isMuted ? Array(repeating: Float(0), count: samples.count) : samples
        let analysis = meter.analyze(samples: effective, sampleRate: sampleRate)

        var pcm16 = Data(capacity: effective.count * 2)
        for s in effective {
            let clamped = max(-1.0, min(1.0, s))
            var int16 = Int16(clamped * 32_767.0).littleEndian
            withUnsafeBytes(of: &int16) { pcm16.append(contentsOf: $0) }
        }

        let seq = lock.withLock { () -> UInt64 in
            sequence += 1
            return sequence
        }

        let chunk = AudioChunk(
            sequence: seq,
            captureMonotonicNS: LiveClock.monotonicNanoseconds(),
            sampleRate: sampleRate,
            pcm16Data: pcm16,
            isSpeech: analysis.isSpeech
        )
        onMeterUpdate?(analysis.smoothed, analysis.bands, analysis.isSpeech)
        onAudioChunk?(chunk, analysis.speechOnset)
        if analysis.speechEnd {
            onSpeechEnd?(chunk.captureMonotonicNS)
        }
        return chunk
    }
}

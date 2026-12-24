import AVFoundation

/// Microphone audio as mono floats at `sampleRate`. Callbacks may arrive on any thread.
public protocol AudioSource: AnyObject {
    var sampleRate: Double { get }
    var onSamples: (([Float]) -> Void)? { get set }
    var onConfigurationChange: (() -> Void)? { get set }
    var isRunning: Bool { get }
    func start() throws
    func stop()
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
        // The device's own format. The node's output format can carry the speaker's rate, and a tap at a rate the
        // microphone doesn't have ends the app.
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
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

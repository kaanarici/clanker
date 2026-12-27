import AVFoundation
import Speech

/// Turns gated audio into text. Implementations may call `onTranscript` on any thread.
public protocol WakeWordSpeechBackend: AnyObject {
    var onTranscript: ((String) -> Void)? { get set }
    func begin(contextualStrings: [String])
    func append(_ samples: [Float], sampleRate: Double)
    func end()
    func cancel()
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
    private var cachedFormat: (sampleRate: Double, format: AVAudioFormat)?

    public var onTranscript: ((String) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    public init(localeIdentifier: String = "en-US") {
        self.localeIdentifier = localeIdentifier
    }

    deinit {
        cancel()
    }

    public func begin(contextualStrings: [String]) {
        cancel()
        let setup: (SFSpeechRecognizer, SFSpeechAudioBufferRecognitionRequest, Int)? = lock.withLock {
            if recognizer == nil { recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) }
            guard let rec = recognizer, rec.supportsOnDeviceRecognition else { return nil }
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.requiresOnDeviceRecognition = true
            req.shouldReportPartialResults = true
            req.contextualStrings = contextualStrings
            generation += 1
            request = req
            return (rec, req, generation)
        }
        guard let (rec, req, mine) = setup else { return }
        let created = rec.recognitionTask(with: req) { [weak self] result, _ in
            guard let self, let text = result?.bestTranscription.formattedString else { return }
            let deliver = self.lock.withLock { self.generation == mine ? self.handler : nil }
            deliver?(text)
        }
        let stale = lock.withLock { () -> Bool in
            guard generation == mine else { return true }
            task = created
            return false
        }
        if stale { created.cancel() }
    }

    public func append(_ samples: [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let pair: (SFSpeechAudioBufferRecognitionRequest, AVAudioFormat)? = lock.withLock {
            guard let req = request else { return nil }
            let format: AVAudioFormat
            if let cached = cachedFormat, cached.sampleRate == sampleRate {
                format = cached.format
            } else if let created = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) {
                cachedFormat = (sampleRate, created)
                format = created
            } else {
                return nil
            }
            return (req, format)
        }
        guard let (req, format) = pair,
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

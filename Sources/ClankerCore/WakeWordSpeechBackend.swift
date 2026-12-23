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

import AVFoundation
import Foundation
import Speech

/// Streams microphone audio through Apple's on-device `SFSpeechRecognizer` when authorized
/// (read-only permission check; never triggers unexpected system prompts).
/// Converts native `SFTranscriptionSegment` timestamps directly into `TimedWord`s.
public final class AppleOnDeviceTranscriber: StreamingTranscriber, @unchecked Sendable {
    enum StartError: Error { case permission, language }
    private let lock = NSLock()
    public let backend: TranscriptionBackendKind = .appleOnDevice
    let localeIdentifier: String

    private var onDelta: (@Sendable (TranscriptUtterance) -> Void)?
    private var onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    // VAD requires sustained voicing. Keep the beginning of words between recognition requests.
    private var preRoll: [AudioChunk] = []
    private var turnCounter: UInt64 = 0
    private var generation: UInt64 = 0
    private var activeTurnID: UInt64?
    private var turnsExpectingFinal: Set<UInt64> = []
    private var finalizedTurns: Set<UInt64> = []

    public init(localeIdentifier: String = "en-US") {
        self.localeIdentifier = localeIdentifier
    }

    deinit {
        cancelActive()
    }

    public func setHandlers(
        onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
        onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    ) {
        lock.withLock {
            self.onDelta = onDelta
            self.onFinal = onFinal
        }
    }

    public func start() async throws {
        // Read-only permission check: never prompt unexpectedly in headless or unauthorized sessions.
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw StartError.permission
        }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              rec.supportsOnDeviceRecognition
        else { throw StartError.language }
        let (previous, started) = lock.withLock { () -> ((SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?), PendingRecognition?) in
            let prev = (request, task)
            generation &+= 1
            request = nil
            task = nil
            activeTurnID = nil
            preRoll.removeAll()
            turnsExpectingFinal.removeAll()
            finalizedTurns.removeAll()
            self.recognizer = rec
            let pending = prepareRecognitionRequestLocked(anchorNS: LiveClock.monotonicNanoseconds())
            return (prev, pending)
        }
        previous.0?.endAudio()
        previous.1?.cancel()
        if let started { startRecognitionTask(started) }
    }

    public func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {
        let work: (req: SFSpeechAudioBufferRecognitionRequest, pending: PendingRecognition?, preRoll: [AudioChunk])? = lock.withLock {
            var pending: PendingRecognition?
            var replay: [AudioChunk] = []
            if request == nil, recognizer != nil {
                let cutoff = chunk.captureMonotonicNS > 400_000_000 ? chunk.captureMonotonicNS - 400_000_000 : 0
                preRoll.removeAll { $0.captureMonotonicNS < cutoff }
                guard speechOnset || chunk.isSpeech else {
                    preRoll.append(chunk)
                    if preRoll.count > 24 { preRoll.removeFirst() }
                    return nil
                }
                pending = prepareRecognitionRequestLocked(anchorNS: preRoll.first?.captureMonotonicNS ?? chunk.captureMonotonicNS)
                replay = preRoll
                preRoll.removeAll()
            }
            if (speechOnset || chunk.isSpeech), let id = activeTurnID {
                turnsExpectingFinal.insert(id)
            }
            guard let req = request else { return nil }
            return (req, pending, replay)
        }
        guard let work else { return }
        if let pending = work.pending { startRecognitionTask(pending) }
        for prior in work.preRoll {
            if let pcm = Self.pcmBuffer(from: prior) { work.req.append(pcm) }
        }
        if let pcmBuffer = Self.pcmBuffer(from: chunk) { work.req.append(pcmBuffer) }
    }

    public func commitTurn(endedAtMonotonicNS: UInt64) async {
        let req = lock.withLock { () -> SFSpeechAudioBufferRecognitionRequest? in
            if let id = activeTurnID { turnsExpectingFinal.insert(id) }
            let current = request
            request = nil
            activeTurnID = nil
            return current
        }
        req?.endAudio()
    }

    public func stop() async {
        cancelActive()
    }

    private func cancelActive() {
        let (req, activeTask) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            generation &+= 1
            let r = request
            let t = task
            request = nil
            task = nil
            recognizer = nil
            activeTurnID = nil
            preRoll.removeAll()
            turnsExpectingFinal.removeAll()
            finalizedTurns.removeAll()
            return (r, t)
        }
        req?.endAudio()
        activeTask?.cancel()
    }

    /// Pure deterministic converter from Apple `SFTranscriptionSegment`-like tuples to `TimedWord`s.
    public static func wordsFromSegments(
        _ segments: [(substring: String, timestamp: TimeInterval, duration: TimeInterval)],
        anchorMonotonicNS: UInt64
    ) -> [TimedWord] {
        segments.map { seg in
            let startNS = anchorMonotonicNS + UInt64(max(0, seg.timestamp) * 1_000_000_000.0)
            let durNS = UInt64(max(0, seg.duration) * 1_000_000_000.0)
            return TimedWord(
                word: seg.substring,
                startMonotonicNS: startNS,
                endMonotonicNS: startNS + durNS
            )
        }
    }

    // On-device recognition can fuse a control name with the start of the next clause.
    // Hint the boundary, leaving both the requested action and the next clause to the speaker.
    private static let navigationContext: [String] = {
        // Favor items people step through, not app names or general dictation.
        let objects = ["tab", "window", "page", "document", "message", "link", "field",
                       "button", "item", "result", "section", "paragraph", "line", "word"]
        let transitions = ["next", "previous"].flatMap { direction in
            objects.map { "\(direction) \($0) and then" }
        }
        return transitions + ["and then", "after that", "no wait", "instead",
                              "go back", "go forward", "scroll down", "scroll up"]
    }()

    static func recognitionRequest(for locale: Locale) -> SFSpeechAudioBufferRecognitionRequest {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        if locale.language.languageCode == .english {
            req.contextualStrings = Self.navigationContext
        }
        return req
    }

    private struct PendingRecognition {
        let recognizer: SFSpeechRecognizer
        let request: SFSpeechAudioBufferRecognitionRequest
        let turnID: UInt64
        let generation: UInt64
        let anchorNS: UInt64
    }

    private func prepareRecognitionRequestLocked(anchorNS: UInt64) -> PendingRecognition? {
        guard let rec = recognizer else { return nil }
        let req = Self.recognitionRequest(for: rec.locale)
        turnCounter += 1
        let turnID = turnCounter
        request = req
        activeTurnID = turnID
        return PendingRecognition(recognizer: rec, request: req, turnID: turnID, generation: generation, anchorNS: anchorNS)
    }

    private func startRecognitionTask(_ pending: PendingRecognition) {
        let rec = pending.recognizer
        let req = pending.request
        let turnID = pending.turnID
        let myGeneration = pending.generation
        let anchorNS = pending.anchorNS
        let itemID = "apple-stt-\(turnID)"

        let created = rec.recognitionTask(with: req) { [weak self, weak rec, weak req] result, error in
            guard let self else { return }
            guard let result else {
                guard error != nil else { return }
                let handler = self.lock.withLock { () -> (@Sendable (TranscriptUtterance) -> Void)? in
                    guard self.generation == myGeneration, let rec, self.recognizer === rec else { return nil }
                    if let req, self.request === req {
                        self.request = nil
                        self.activeTurnID = nil
                    }
                    guard self.turnsExpectingFinal.remove(turnID) != nil else { return nil }
                    guard self.finalizedTurns.insert(turnID).inserted else { return nil }
                    if self.finalizedTurns.count > 64 { self.finalizedTurns = self.finalizedTurns.filter { $0 + 32 > turnID } }
                    return self.onFinal
                }
                handler?(TranscriptUtterance(
                    itemID: itemID,
                    text: "",
                    words: [],
                    isFinal: true,
                    speechOnsetNS: anchorNS,
                    completedNS: LiveClock.monotonicNanoseconds(),
                    recognitionIncomplete: true
                ))
                return
            }
            let tuples = result.bestTranscription.segments.map {
                ($0.substring, $0.timestamp, $0.duration)
            }
            // Its own start: an earlier request may finish after the following one has begun.
            let words = Self.wordsFromSegments(tuples, anchorMonotonicNS: anchorNS)
            let endNS = words.last?.endMonotonicNS ?? LiveClock.monotonicNanoseconds()
            let utterance = TranscriptUtterance(
                itemID: itemID,
                text: result.bestTranscription.formattedString,
                words: words,
                isFinal: result.isFinal,
                speechOnsetNS: anchorNS,
                completedNS: endNS
            )
            let handler = self.lock.withLock { () -> (@Sendable (TranscriptUtterance) -> Void)? in
                guard self.generation == myGeneration, let rec, self.recognizer === rec else { return nil }
                if result.isFinal {
                    if let req, self.request === req {
                        self.request = nil
                        self.activeTurnID = nil
                    }
                    self.turnsExpectingFinal.remove(turnID)
                    guard self.finalizedTurns.insert(turnID).inserted else { return nil }
                    if self.finalizedTurns.count > 64 { self.finalizedTurns = self.finalizedTurns.filter { $0 + 32 > turnID } }
                    return self.onFinal
                }
                if !utterance.text.isEmpty { self.turnsExpectingFinal.insert(turnID) }
                return self.onDelta
            }
            handler?(utterance)
        }
        let shouldCancel = lock.withLock { () -> Bool in
            guard generation == myGeneration else { return true }
            if activeTurnID == turnID, request === req { task = created }
            return false
        }
        if shouldCancel { created.cancel() }
    }

    private static let formatLock = NSLock()
    nonisolated(unsafe) private static var cachedFormats: [Double: AVAudioFormat] = [:]

    private static func pcmFormat(sampleRate: Double) -> AVAudioFormat? {
        formatLock.withLock {
            if let existing = cachedFormats[sampleRate] { return existing }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else {
                return nil
            }
            if cachedFormats.count > 16 { cachedFormats.removeAll() }
            cachedFormats[sampleRate] = format
            return format
        }
    }

    private static func pcmBuffer(from chunk: AudioChunk) -> AVAudioPCMBuffer? {
        let frameCount = chunk.pcm16Data.count / 2
        guard frameCount > 0,
              let format = pcmFormat(sampleRate: chunk.sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard let dst = buffer.int16ChannelData?[0] else { return nil }
        chunk.pcm16Data.withUnsafeBytes { raw in
            if let src = raw.bindMemory(to: Int16.self).baseAddress {
                dst.update(from: src, count: frameCount)
            }
        }
        return buffer
    }
}

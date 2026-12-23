import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Speech

// MARK: - Injectable WebSocket Transport (Offline-Testable, Zero Network by Default)

public protocol LiveWebSocketTransport: AnyObject, Sendable {
    func connect(url: URL, headers: [String: String]) async throws
    func send(text: String) async throws
    func receiveText() async throws -> String
    func close()
    /// The HTTP status of the opening handshake once known (401 means the key was rejected).
    var handshakeStatus: Int? { get }
}

public extension LiveWebSocketTransport {
    var handshakeStatus: Int? { nil }
}

public enum LiveWebSocketTransportError: Error, LocalizedError, Equatable {
    case notConnected
    case closed
    case nonTextFrame

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "WebSocket transport is not connected."
        case .closed: return "WebSocket transport closed."
        case .nonTextFrame: return "Received non-text WebSocket frame."
        }
    }
}

public final class URLSessionLiveWebSocketTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        var req = URLRequest(url: url)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let wsTask = session.webSocketTask(with: req)
        lock.withLock {
            task?.cancel(with: .normalClosure, reason: nil)
            task = wsTask
        }
        wsTask.resume()
    }

    public func send(text: String) async throws {
        guard let ws = lock.withLock({ task }) else {
            throw LiveWebSocketTransportError.notConnected
        }
        try await ws.send(.string(text))
    }

    public func receiveText() async throws -> String {
        guard let ws = lock.withLock({ task }) else {
            throw LiveWebSocketTransportError.notConnected
        }
        let msg = try await ws.receive()
        switch msg {
        case .string(let s):
            return s
        case .data(let d):
            guard let s = String(data: d, encoding: .utf8) else {
                throw LiveWebSocketTransportError.nonTextFrame
            }
            return s
        @unknown default:
            throw LiveWebSocketTransportError.nonTextFrame
        }
    }

    public var handshakeStatus: Int? {
        (lock.withLock { task }?.response as? HTTPURLResponse)?.statusCode
    }

    public func close() {
        let ws = lock.withLock { () -> URLSessionWebSocketTask? in
            let current = task
            task = nil
            return current
        }
        ws?.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Word Timings & Cursor Log (Deictic "this one" Resolution)

public struct TimedWord: Equatable, Codable, Sendable {
    public let word: String
    public let startMonotonicNS: UInt64
    public let endMonotonicNS: UInt64
    public let confidence: Float?

    public init(word: String, startMonotonicNS: UInt64, endMonotonicNS: UInt64, confidence: Float? = nil) {
        self.word = word
        self.startMonotonicNS = startMonotonicNS
        self.endMonotonicNS = max(startMonotonicNS, endMonotonicNS)
        self.confidence = confidence
    }
}

public struct TranscriptUtterance: Equatable, Codable, Sendable {
    public let itemID: String
    public let text: String
    public let words: [TimedWord]
    public let isFinal: Bool
    public let speechOnsetNS: UInt64
    public let completedNS: UInt64

    public init(
        itemID: String,
        text: String,
        words: [TimedWord],
        isFinal: Bool,
        speechOnsetNS: UInt64,
        completedNS: UInt64
    ) {
        self.itemID = itemID
        self.text = text
        self.words = words
        self.isFinal = isFinal
        self.speechOnsetNS = speechOnsetNS
        self.completedNS = completedNS
    }
}

public struct CursorSample: Equatable, Codable, Sendable {
    public let monotonicNS: UInt64
    public let pointCG: CGPoint
    public let displayID: UInt32

    public init(monotonicNS: UInt64, pointCG: CGPoint, displayID: UInt32 = CGMainDisplayID()) {
        self.monotonicNS = monotonicNS
        self.pointCG = pointCG
        self.displayID = displayID
    }
}

/// Bounded ring buffer of physical mouse positions stamped with monotonic nanoseconds
/// so spoken deictic references ("this one", "right here") resolve to what the user
/// pointed at while speaking those exact words.
public final class CursorTrajectoryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [CursorSample] = []
    private let maxSamples: Int
    private let retentionNS: UInt64

    public init(maxSamples: Int = 2048, retentionSeconds: Double = 30.0) {
        self.maxSamples = max(16, maxSamples)
        self.retentionNS = UInt64(max(1.0, retentionSeconds) * 1_000_000_000.0)
    }

    public func record(
        pointCG: CGPoint,
        displayID: UInt32 = CGMainDisplayID(),
        atMonotonicNS timestampNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        lock.withLock {
            if let last = samples.last, timestampNS < last.monotonicNS {
                // Keep chronological ordering if out-of-order test sample arrives
                let idx = samples.firstIndex { $0.monotonicNS > timestampNS } ?? samples.endIndex
                samples.insert(CursorSample(monotonicNS: timestampNS, pointCG: pointCG, displayID: displayID), at: idx)
            } else {
                samples.append(CursorSample(monotonicNS: timestampNS, pointCG: pointCG, displayID: displayID))
            }

            if let newest = samples.last?.monotonicNS, newest > retentionNS {
                let cutoff = newest - retentionNS
                if let firstValid = samples.firstIndex(where: { $0.monotonicNS >= cutoff }), firstValid > 0 {
                    samples.removeFirst(firstValid)
                }
            }
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }
        }
    }

    public func count() -> Int {
        lock.withLock { samples.count }
    }

    public func latestPointCG() -> CGPoint? {
        lock.withLock { samples.last?.pointCG }
    }

    public func clear() {
        lock.withLock { samples.removeAll() }
    }

    /// Returns an interpolated (or nearest within `maxToleranceNS`) cursor sample at `targetNS`.
    public func sample(atMonotonicNS targetNS: UInt64, maxToleranceNS: UInt64 = 500_000_000) -> CursorSample? {
        lock.withLock {
            guard !samples.isEmpty else { return nil }
            if samples.count == 1 {
                let only = samples[0]
                let diff = targetNS >= only.monotonicNS ? (targetNS - only.monotonicNS) : (only.monotonicNS - targetNS)
                return diff <= maxToleranceNS ? only : nil
            }

            if targetNS <= samples[0].monotonicNS {
                let diff = samples[0].monotonicNS - targetNS
                return diff <= maxToleranceNS ? samples[0] : nil
            }
            if targetNS >= samples[samples.count - 1].monotonicNS {
                let diff = targetNS - samples[samples.count - 1].monotonicNS
                return diff <= maxToleranceNS ? samples[samples.count - 1] : nil
            }

            // Binary search for bracketing pair
            var lo = 0
            var hi = samples.count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if samples[mid].monotonicNS <= targetNS {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let a = samples[lo]
            let b = samples[hi]
            if a.monotonicNS == b.monotonicNS {
                return a
            }
            let span = Double(b.monotonicNS - a.monotonicNS)
            let t = CGFloat(Double(targetNS - a.monotonicNS) / span)
            let pt = CGPoint(
                x: a.pointCG.x + (b.pointCG.x - a.pointCG.x) * t,
                y: a.pointCG.y + (b.pointCG.y - a.pointCG.y) * t
            )
            return CursorSample(monotonicNS: targetNS, pointCG: pt, displayID: t < 0.5 ? a.displayID : b.displayID)
        }
    }

    /// Computes the cursor centroid across `[startNS, endNS]` shifted earlier by optional `leadOffsetNS`.
    public func centroid(
        from startNS: UInt64,
        to endNS: UInt64,
        leadOffsetNS: UInt64 = 0,
        maxToleranceNS: UInt64 = 500_000_000
    ) -> CGPoint? {
        let adjStart = startNS > leadOffsetNS ? (startNS - leadOffsetNS) : 0
        let adjEnd = max(adjStart, endNS > leadOffsetNS ? (endNS - leadOffsetNS) : 0)

        let inWindow: [CursorSample] = lock.withLock {
            samples.filter { $0.monotonicNS >= adjStart && $0.monotonicNS <= adjEnd }
        }
        if !inWindow.isEmpty {
            let sumX = inWindow.reduce(CGFloat(0)) { $0 + $1.pointCG.x }
            let sumY = inWindow.reduce(CGFloat(0)) { $0 + $1.pointCG.y }
            let inv = 1.0 / CGFloat(inWindow.count)
            return CGPoint(x: sumX * inv, y: sumY * inv)
        }
        let midpoint = adjStart + (adjEnd - adjStart) / 2
        return sample(atMonotonicNS: midpoint, maxToleranceNS: maxToleranceNS)?.pointCG
    }
}

// MARK: - Deictic Crop Attachment & Resolver

public struct DeicticCropAttachment: Equatable, Sendable {
    public let phrase: String
    public let wordStartNS: UInt64
    public let wordEndNS: UInt64
    public let cursorPointCG: CGPoint
    public let normalizedPoint: CGPoint
    public let normalizedCropRect: CGRect
    public let cropJPEGData: Data?

    public init(
        phrase: String,
        wordStartNS: UInt64,
        wordEndNS: UInt64,
        cursorPointCG: CGPoint,
        normalizedPoint: CGPoint,
        normalizedCropRect: CGRect,
        cropJPEGData: Data?
    ) {
        self.phrase = phrase
        self.wordStartNS = wordStartNS
        self.wordEndNS = wordEndNS
        self.cursorPointCG = cursorPointCG
        self.normalizedPoint = normalizedPoint
        self.normalizedCropRect = normalizedCropRect
        self.cropJPEGData = cropJPEGData
    }
}

public struct DeicticPointerResolver: Sendable {
    /// Ordered longest-first so multi-word phrases ("this one", "right here") match before single words.
    public static let deicticPhrases: [[String]] = [
        ["the", "one", "right", "here"],
        ["right", "here"],
        ["over", "here"],
        ["right", "there"],
        ["this", "one"],
        ["that", "one"],
        ["this", "button"],
        ["that", "button"],
        ["this", "item"],
        ["that", "item"],
        ["this", "box"],
        ["this", "tab"],
        ["this", "link"],
        ["this"],
        ["that"],
        ["here"]
    ]

    public let cropNormalizedSize: CGSize
    public let leadOffsetNS: UInt64

    public init(
        cropNormalizedSize: CGSize = CGSize(width: 0.26, height: 0.26),
        leadOffsetMS: Double = 0
    ) {
        self.cropNormalizedSize = cropNormalizedSize
        self.leadOffsetNS = UInt64(max(0, leadOffsetMS) * 1_000_000.0)
    }

    public func findDeicticSpan(in words: [TimedWord]) -> (phrase: String, startNS: UInt64, endNS: UInt64)? {
        guard !words.isEmpty else { return nil }
        let normalized = words.map { Self.normalizeToken($0.word) }

        for phraseTokens in Self.deicticPhrases {
            let plen = phraseTokens.count
            guard normalized.count >= plen else { continue }
            for i in 0...(normalized.count - plen) {
                var matched = true
                for j in 0..<plen {
                    if normalized[i + j] != phraseTokens[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    return (
                        phraseTokens.joined(separator: " "),
                        words[i].startMonotonicNS,
                        words[i + plen - 1].endMonotonicNS
                    )
                }
            }
        }
        return nil
    }

    public func resolve(
        utterance: TranscriptUtterance,
        cursorLog: CursorTrajectoryLog,
        observation: Observation,
        frameImage: CGImage? = nil
    ) -> DeicticCropAttachment? {
        guard let span = findDeicticSpan(in: utterance.words) else {
            return nil
        }
        guard let cursorCG = cursorLog.centroid(
            from: span.startNS,
            to: span.endNS,
            leadOffsetNS: leadOffsetNS
        ) else {
            return nil
        }

        let bounds = observation.transform.targetBoundsCG
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let rawNormX = (cursorCG.x - bounds.origin.x) / bounds.width
        let rawNormY = (cursorCG.y - bounds.origin.y) / bounds.height
        let normPt = CGPoint(
            x: max(0.0, min(1.0, rawNormX)),
            y: max(0.0, min(1.0, rawNormY))
        )

        let cw = min(1.0, max(0.08, cropNormalizedSize.width))
        let ch = min(1.0, max(0.08, cropNormalizedSize.height))
        let cx = max(0.0, min(1.0 - cw, normPt.x - cw * 0.5))
        let cy = max(0.0, min(1.0 - ch, normPt.y - ch * 0.5))
        let cropRect = CGRect(x: cx, y: cy, width: cw, height: ch)

        let cropJPEG = frameImage.flatMap {
            FrameChangeDetector.encodeJPEG(cgImage: $0, normalizedCrop: cropRect, maxSide: 512, quality: 0.82)
        }

        return DeicticCropAttachment(
            phrase: span.phrase,
            wordStartNS: span.startNS,
            wordEndNS: span.endNS,
            cursorPointCG: cursorCG,
            normalizedPoint: normPt,
            normalizedCropRect: cropRect,
            cropJPEGData: cropJPEG
        )
    }

    private static func normalizeToken(_ raw: String) -> String {
        raw.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

// MARK: - Streaming Transcription Protocol (Mic Input Only, Zero Speech Output)

public protocol StreamingTranscriber: AnyObject, Sendable {
    var backend: TranscriptionBackendKind { get }
    func setHandlers(
        onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
        onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    )
    func start() async throws
    func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async
    func commitTurn(endedAtMonotonicNS: UInt64) async
    func stop() async
}

/// What helps a transcriber hear right: the languages someone speaks, and names that sound like other words.
public struct SpeechContext: Sendable {
    public var languages: [String]
    public var keywords: [String]
    public var prompt = "Short spoken requests to a Mac assistant called Clanker about apps, files, windows and web pages."

    /// The chosen voice language, then the Mac's other languages; and the names of open apps.
    public static func current(locale: String) -> SpeechContext {
        let languages = ([locale] + Locale.preferredLanguages).compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        var seen = Set<String>()
        return SpeechContext(languages: Array(languages.filter { seen.insert($0).inserted }.prefix(3)),
                             keywords: Array((["Clanker"] + apps.filter { $0 != "Clanker" }).prefix(30)))
    }
}

// MARK: - OpenAI gpt-live-transcribe WebSocket Client (Input-Only Transcription)

/// Streams 24 kHz mono PCM16 mic audio to `wss://api.openai.com/v1/realtime?intent=transcription`
/// using `gpt-live-transcribe` with client-side VAD (`turn_detection: null`).
/// Because `gpt-live-transcribe` does not return server-side word timestamps, this client records
/// local monotonic timestamps as delta tokens arrive and interpolates any untimed final words
/// across `[speechOnsetNS, speechEndNS]`.
public final class GPTLiveTranscribeClient: StreamingTranscriber, @unchecked Sendable {
    public static let defaultEndpointURL = "wss://api.openai.com/v1/realtime?intent=transcription"
    public static let transcriptionModelID = "gpt-live-transcribe"

    private let lock = NSLock()
    public let backend: TranscriptionBackendKind = .gptLiveTranscribe
    public let endpointURL: String
    public let allowNetworkTransmission: Bool
    public let estimatedStreamingLatencyNS: UInt64

    private let runtimeAPIKey: String?
    private let transport: LiveWebSocketTransport
    private let usesCustomTransport: Bool

    /// Languages, names and setting that help it hear right, read at each connection.
    public var context: (@Sendable () -> SpeechContext)?

    private var onDelta: (@Sendable (TranscriptUtterance) -> Void)?
    private var onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    private var receiveTask: Task<Void, Never>?
    private var isConnected: Bool = false
    /// Started and not stopped: a socket that closes now is reopened.
    private var wanted = false
    /// The turn being said, then turns waiting for their words. Said again if the connection drops.
    private var turns: [(audio: [Data], window: (onsetNS: UInt64, endNS: UInt64)?)] = []
    private static let maxTurnChunks = 3_000
    var reconnectDelayNS: UInt64 = 250_000_000

    // Active utterance timing state
    private var activeSpeechOnsetNS: UInt64 = 0
    private var activeSpeechEndNS: UInt64 = 0
    private var accumulatedTextByItem: [String: String] = [:]
    private var timedWordsByItem: [String: [TimedWord]] = [:]
    private var pendingWordFragmentByItem: [String: (text: String, startNS: UInt64)] = [:]
    private var pendingCommittedItemQueue: [(onsetNS: UInt64, endNS: UInt64)] = []
    private var itemWindows: [String: (onsetNS: UInt64, endNS: UInt64)] = [:]

    public init(
        endpointURL: String = GPTLiveTranscribeClient.defaultEndpointURL,
        allowNetworkTransmission: Bool = false,
        runtimeAPIKey: String? = nil,
        estimatedStreamingLatencyMS: Double = 160.0,
        transport: LiveWebSocketTransport? = nil
    ) {
        self.endpointURL = endpointURL
        self.allowNetworkTransmission = allowNetworkTransmission
        self.runtimeAPIKey = runtimeAPIKey
        self.estimatedStreamingLatencyNS = UInt64(max(0, estimatedStreamingLatencyMS) * 1_000_000.0)
        if let transport {
            self.transport = transport
            self.usesCustomTransport = true
        } else {
            self.transport = URLSessionLiveWebSocketTransport()
            self.usesCustomTransport = false
        }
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

    /// Exact `session.update` payload per OpenAI Realtime Transcription guide:
    /// `session.type = "transcription"`, 24 kHz PCM16, `model = "gpt-live-transcribe"`,
    /// and `turn_detection = null` (client-side VAD commits turns).
    public func buildSessionUpdatePayload() -> [String: Any] {
        var transcription: [String: Any] = ["model": Self.transcriptionModelID]
        if let hints = context?() {
            transcription["languages"] = hints.languages
            transcription["keywords"] = hints.keywords
            transcription["prompt"] = hints.prompt
        }
        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24000
                        ],
                        "transcription": transcription,
                        "turn_detection": NSNull()
                    ]
                ]
            ]
        ]
    }

    public func buildAudioAppendPayload(pcm16Data: Data) -> [String: Any] {
        [
            "type": "input_audio_buffer.append",
            "audio": pcm16Data.base64EncodedString()
        ]
    }

    public func buildAudioCommitPayload() -> [String: Any] {
        ["type": "input_audio_buffer.commit"]
    }

    public func buildAudioClearPayload() -> [String: Any] {
        ["type": "input_audio_buffer.clear"]
    }

    public func start() async throws {
        if !usesCustomTransport {
            guard allowNetworkTransmission else {
                throw ModelAdapterError.networkTransmissionDisabled
            }
            guard let key = runtimeAPIKey, !key.isEmpty else {
                throw ModelAdapterError.missingRuntimeAPIKey
            }
        }
        guard let url = URL(string: endpointURL) else {
            throw ModelAdapterError.invalidEndpointURL(endpointURL)
        }

        var headers: [String: String] = [:]
        if let key = runtimeAPIKey, !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        // Audio waits its turn behind this, so what is left here belongs to an earlier session.
        lock.withLock { wanted = true; turns.removeAll(); pendingCommittedItemQueue.removeAll() }
        guard try await open(url, headers) else { return }
        let reader = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let text = try await self.transport.receiveText()
                    self.handleServerEventJSON(text, receivedAtMonotonicNS: LiveClock.monotonicNanoseconds())
                } catch {
                    guard await self.reopen(url, headers) else { return }
                }
            }
        }
        lock.withLock { receiveTask = reader }
    }

    /// False when voice was turned off while this was opening.
    private func open(_ url: URL, _ headers: [String: String]) async throws -> Bool {
        try await transport.connect(url: url, headers: headers)
        try await send(buildSessionUpdatePayload())
        let connected = lock.withLock { isConnected = wanted; return wanted }
        if !connected { transport.close() }
        return connected
    }

    private func send(_ payload: [String: Any]) async throws {
        try await transport.send(text: String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self))
    }

    /// The socket closed under us (they last an hour at most). Opens another, however long the network is away,
    /// and says again whatever has no words yet.
    private func reopen(_ url: URL, _ headers: [String: String]) async -> Bool {
        lock.withLock { isConnected = false }
        var attempt = 0
        while lock.withLock({ wanted }), !Task.isCancelled, transport.handshakeStatus != 401 {
            try? await Task.sleep(nanoseconds: reconnectDelayNS << UInt64(min(attempt, 4)))
            guard lock.withLock({ wanted }), !Task.isCancelled else { break }
            attempt += 1
            do {
                try await transport.connect(url: url, headers: headers)
                try await send(buildSessionUpdatePayload())
                lock.withLock {
                    pendingCommittedItemQueue = turns.compactMap(\.window)
                    itemWindows.removeAll(); accumulatedTextByItem.removeAll(); timedWordsByItem.removeAll(); pendingWordFragmentByItem.removeAll()
                }
                // Someone may go on talking meanwhile: it is connected only once nothing is left to say again.
                var turn = 0, piece = 0
                while let next = lock.withLock({ nextUnsaidLocked(&turn, &piece) }) { try await send(next) }
                guard lock.withLock({ isConnected }) else { break }
                LiveCompanionController.log("voice: reconnected after \(attempt)")
                return true
            } catch {
                // About 20 seconds by now: acting on what was said before that would come out of nowhere.
                if attempt >= 8 { lock.withLock { turns.removeAll { $0.window != nil } } }
            }
        }
        // Opened just as voice was turned off. If it is on again already, the connection is the new one's.
        if !lock.withLock({ wanted }) { transport.close() }
        LiveCompanionController.log("voice: connection closed")
        return false
    }

    private func nextUnsaidLocked(_ turn: inout Int, _ piece: inout Int) -> [String: Any]? {
        if turn < turns.count, piece < turns[turn].audio.count {
            piece += 1
            return buildAudioAppendPayload(pcm16Data: turns[turn].audio[piece - 1])
        }
        if turn < turns.count, turns[turn].window != nil {
            (turn, piece) = (turn + 1, 0)
            return buildAudioCommitPayload()
        }
        isConnected = wanted
        return nil
    }

    /// Audio kept from just before someone starts to speak, so the first sound of a sentence is never missing.
    public var prerollMS: Double = 1_000
    /// Maximum idle non-speech audio kept in the server's input buffer before clearing stale silence.
    public var maxIdleBufferMS: Double = 2_000
    private var preroll: [AudioChunk] = []
    private var inUtterance = false
    private var appendedAudioBytes = 0
    private var bufferedIdleMS: Double = 0
    /// Quiet this long and audio stops going out until someone speaks: silence is billed like speech. The moment before
    /// they speak is kept, so nothing is cut off. Not sooner, because the words come a little later after a gap.
    public var quietAfterMS: Double = 10_000
    private var quietMS: Double = 0
    public var budget: LiveBudget?
    private var unbilledSeconds = 0.0

    private static func chunkDurationMS(_ chunk: AudioChunk) -> Double {
        guard chunk.sampleRate > 0 else { return 0 }
        return Double(chunk.pcm16Data.count / 2) / chunk.sampleRate * 1000.0
    }

    private func appendPrerollLocked(_ chunk: AudioChunk) {
        preroll.append(chunk)
        var kept = preroll.reduce(0.0) { $0 + Self.chunkDurationMS($1) }
        while kept > prerollMS, let first = preroll.first {
            kept -= Self.chunkDurationMS(first)
            preroll.removeFirst()
        }
    }

    public func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {
        let (connected, shouldClear, toSend): (Bool, Bool, [AudioChunk]) = lock.withLock {
            if speechOnset || activeSpeechOnsetNS == 0 {
                activeSpeechOnsetNS = chunk.captureMonotonicNS
            }
            // Continuous streaming mode: bound idle silence in the server buffer so long pauses
            // never bloat post-VAD decode time or trigger empty hallucinations.
            if speechOnset {
                inUtterance = true
                bufferedIdleMS = 0
                let held = quietMS >= quietAfterMS ? preroll : []
                quietMS = 0
                turns.removeAll { $0.window == nil }
                turns.append((preroll.map(\.pcm16Data) + [chunk.pcm16Data], nil))
                preroll.removeAll()
                appendedAudioBytes += chunk.pcm16Data.count
                return (isConnected, !held.isEmpty, held + [chunk])
            }
            if inUtterance || chunk.isSpeech {
                bufferedIdleMS = 0
                quietMS = 0
                if !turns.isEmpty, turns[turns.count - 1].window == nil, turns[turns.count - 1].audio.count < Self.maxTurnChunks {
                    turns[turns.count - 1].audio.append(chunk.pcm16Data)
                }
                appendedAudioBytes += chunk.pcm16Data.count
                return (isConnected, false, [chunk])
            }

            let durMS = Self.chunkDurationMS(chunk)
            quietMS += durMS
            if quietMS >= quietAfterMS {
                appendPrerollLocked(chunk)
                return (isConnected, false, [])
            }
            if bufferedIdleMS >= maxIdleBufferMS {
                let batch = preroll + [chunk]
                preroll.removeAll()
                appendPrerollLocked(chunk)
                bufferedIdleMS = batch.reduce(0.0) { $0 + Self.chunkDurationMS($1) }
                appendedAudioBytes = batch.reduce(0) { $0 + $1.pcm16Data.count }
                return (isConnected, true, batch)
            }
            appendPrerollLocked(chunk)
            bufferedIdleMS += durMS
            appendedAudioBytes += chunk.pcm16Data.count
            return (isConnected, false, [chunk])
        }
        guard connected else { return }
        if shouldClear,
           let clearData = try? JSONSerialization.data(withJSONObject: buildAudioClearPayload()),
           let clearStr = String(data: clearData, encoding: .utf8) {
            try? await transport.send(text: clearStr)
        }
        bill(toSend.reduce(0.0) { $0 + Self.chunkDurationMS($1) } / 1_000)
        for c in toSend {
            if let data = try? JSONSerialization.data(withJSONObject: buildAudioAppendPayload(pcm16Data: c.pcm16Data)),
               let str = String(data: data, encoding: .utf8) {
                try? await transport.send(text: str)
            }
        }
    }

    /// In steps of a few seconds: the total is saved to disk each time.
    private func bill(_ seconds: Double, all: Bool = false) {
        let due = lock.withLock { () -> Double in
            unbilledSeconds += seconds
            guard all || unbilledSeconds >= 5 else { return 0 }
            defer { unbilledSeconds = 0 }
            return unbilledSeconds
        }
        if due > 0 { budget?.add(due * LiveBudget.transcriptionUSDPerSecond) }
    }

    public func commitTurn(endedAtMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds()) async {
        let shouldCommit: Bool = lock.withLock {
            inUtterance = false
            bufferedIdleMS = 0
            preroll.removeAll()
            guard appendedAudioBytes > 0 else {
                activeSpeechOnsetNS = 0
                return false
            }
            appendedAudioBytes = 0
            let onset = activeSpeechOnsetNS > 0 ? activeSpeechOnsetNS : endedAtMonotonicNS
            activeSpeechEndNS = max(onset, endedAtMonotonicNS)
            pendingCommittedItemQueue.append((onsetNS: onset, endNS: activeSpeechEndNS))
            if !turns.isEmpty, turns[turns.count - 1].window == nil { turns[turns.count - 1].window = (onset, activeSpeechEndNS) }
            activeSpeechOnsetNS = 0
            return isConnected
        }
        guard shouldCommit else { return }
        if let data = try? JSONSerialization.data(withJSONObject: buildAudioCommitPayload()),
           let str = String(data: data, encoding: .utf8) {
            try? await transport.send(text: str)
        }
    }

    public func stop() async {
        bill(0, all: true)
        let reader = lock.withLock { () -> Task<Void, Never>? in
            isConnected = false
            wanted = false
            quietMS = 0
            turns.removeAll()
            inUtterance = false
            appendedAudioBytes = 0
            bufferedIdleMS = 0
            preroll.removeAll()
            let t = receiveTask
            receiveTask = nil
            return t
        }
        reader?.cancel()
        transport.close()
    }

    /// Parses a transcription server event and records application-level monotonic word timings.
    @discardableResult
    public func handleServerEventJSON(
        _ jsonString: String,
        receivedAtMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) -> TranscriptUtterance? {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return nil }

        switch type {
        case "input_audio_buffer.committed":
            if let itemID = obj["item_id"] as? String {
                lock.withLock {
                    if !pendingCommittedItemQueue.isEmpty {
                        itemWindows[itemID] = pendingCommittedItemQueue.removeFirst()
                    } else if activeSpeechOnsetNS > 0 {
                        itemWindows[itemID] = (onsetNS: activeSpeechOnsetNS, endNS: receivedAtMonotonicNS)
                    }
                }
            }
            return nil

        case "conversation.item.input_audio_transcription.delta":
            guard let itemID = obj["item_id"] as? String,
                  let delta = obj["delta"] as? String
            else { return nil }

            let (utterance, handler): (TranscriptUtterance, (@Sendable (TranscriptUtterance) -> Void)?) = lock.withLock {
                let window = itemWindows[itemID] ?? (
                    onsetNS: activeSpeechOnsetNS > 0 ? activeSpeechOnsetNS : receivedAtMonotonicNS,
                    endNS: receivedAtMonotonicNS
                )
                let adjustedNS: UInt64 = receivedAtMonotonicNS > estimatedStreamingLatencyNS
                    ? max(window.onsetNS, receivedAtMonotonicNS - estimatedStreamingLatencyNS)
                    : window.onsetNS

                let fullText = (accumulatedTextByItem[itemID] ?? "") + delta
                accumulatedTextByItem[itemID] = fullText

                var words = timedWordsByItem[itemID] ?? []
                var frag = pendingWordFragmentByItem[itemID] ?? (text: "", startNS: adjustedNS)

                for ch in delta {
                    if ch.isWhitespace {
                        if !frag.text.isEmpty {
                            words.append(TimedWord(word: frag.text, startMonotonicNS: frag.startNS, endMonotonicNS: adjustedNS))
                            frag = (text: "", startNS: adjustedNS)
                        }
                    } else {
                        if frag.text.isEmpty {
                            frag.startNS = adjustedNS
                        }
                        frag.text.append(ch)
                    }
                }
                timedWordsByItem[itemID] = words
                pendingWordFragmentByItem[itemID] = frag

                var previewWords = words
                if !frag.text.isEmpty {
                    previewWords.append(TimedWord(word: frag.text, startMonotonicNS: frag.startNS, endMonotonicNS: adjustedNS))
                }
                let u = TranscriptUtterance(
                    itemID: itemID,
                    text: fullText,
                    words: previewWords,
                    isFinal: false,
                    speechOnsetNS: window.onsetNS,
                    completedNS: adjustedNS
                )
                return (u, onDelta)
            }
            handler?(utterance)
            return utterance

        case "conversation.item.input_audio_transcription.completed":
            guard let itemID = obj["item_id"] as? String,
                  let transcript = obj["transcript"] as? String
            else { return nil }

            let (utterance, handler): (TranscriptUtterance, (@Sendable (TranscriptUtterance) -> Void)?) = lock.withLock {
                let window = itemWindows.removeValue(forKey: itemID) ?? (
                    onsetNS: activeSpeechOnsetNS > 0 ? activeSpeechOnsetNS : receivedAtMonotonicNS,
                    endNS: activeSpeechEndNS > 0 ? activeSpeechEndNS : receivedAtMonotonicNS
                )
                let adjustedEnd: UInt64 = receivedAtMonotonicNS > estimatedStreamingLatencyNS
                    ? max(window.onsetNS, min(window.endNS, receivedAtMonotonicNS - estimatedStreamingLatencyNS))
                    : window.endNS

                var streamedWords = timedWordsByItem.removeValue(forKey: itemID) ?? []
                if let frag = pendingWordFragmentByItem.removeValue(forKey: itemID), !frag.text.isEmpty {
                    streamedWords.append(TimedWord(word: frag.text, startMonotonicNS: frag.startNS, endMonotonicNS: adjustedEnd))
                }
                // An empty result after words already came through keeps the words.
                let heard = accumulatedTextByItem.removeValue(forKey: itemID) ?? ""
                let transcript = transcript.allSatisfy(\.isWhitespace) ? heard : transcript
                if turns.first?.window != nil { turns.removeFirst() }

                let finalTokens = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
                let alignedWords = Self.alignFinalWords(
                    finalTokens: finalTokens,
                    streamedWords: streamedWords,
                    speechOnsetNS: window.onsetNS,
                    speechEndNS: max(window.onsetNS, window.endNS)
                )

                let u = TranscriptUtterance(
                    itemID: itemID,
                    text: transcript,
                    words: alignedWords,
                    isFinal: true,
                    speechOnsetNS: window.onsetNS,
                    completedNS: max(window.onsetNS, window.endNS)
                )
                return (u, onFinal)
            }
            handler?(utterance)
            return utterance

        case "conversation.item.input_audio_transcription.failed":
            // Ends the turn with whatever words did arrive, never in silence.
            LiveCompanionController.log("voice: transcription failed \((obj["error"] as? [String: Any])?["code"] as? String ?? "")")
            guard let itemID = obj["item_id"] as? String else { return nil }
            return handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(itemID)","transcript":""}"#,
                                         receivedAtMonotonicNS: receivedAtMonotonicNS)

        case "error":
            LiveCompanionController.log("voice: error \((obj["error"] as? [String: Any])?["code"] as? String ?? "unknown")")
            return nil

        default:
            return nil
        }
    }

    /// Preserves delta-captured timestamps for matching words and interpolates any missing words
    /// across `[speechOnsetNS, speechEndNS]` when a completed transcript arrives.
    public static func alignFinalWords(
        finalTokens: [String],
        streamedWords: [TimedWord],
        speechOnsetNS: UInt64,
        speechEndNS: UInt64
    ) -> [TimedWord] {
        guard !finalTokens.isEmpty else { return [] }
        if streamedWords.count == finalTokens.count {
            return zip(finalTokens, streamedWords).map { token, sw in
                TimedWord(word: token, startMonotonicNS: sw.startMonotonicNS, endMonotonicNS: sw.endMonotonicNS, confidence: sw.confidence)
            }
        }

        // Match sequentially where normalized words agree, interpolating gaps linearly
        var matched: [TimedWord?] = Array(repeating: nil, count: finalTokens.count)
        var sIdx = 0
        for (i, token) in finalTokens.enumerated() {
            let norm = token.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            for j in sIdx..<streamedWords.count {
                let sNorm = streamedWords[j].word.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                if !norm.isEmpty && norm == sNorm {
                    matched[i] = TimedWord(
                        word: token,
                        startMonotonicNS: streamedWords[j].startMonotonicNS,
                        endMonotonicNS: streamedWords[j].endMonotonicNS
                    )
                    sIdx = j + 1
                    break
                }
            }
        }

        let totalSpan = speechEndNS >= speechOnsetNS ? (speechEndNS - speechOnsetNS) : 0
        let count = UInt64(finalTokens.count)
        var out: [TimedWord] = []
        out.reserveCapacity(finalTokens.count)
        for i in 0..<finalTokens.count {
            if let existing = matched[i] {
                out.append(existing)
            } else {
                let start = speechOnsetNS + (totalSpan * UInt64(i)) / count
                let end = speechOnsetNS + (totalSpan * UInt64(i + 1)) / count
                out.append(TimedWord(word: finalTokens[i], startMonotonicNS: start, endMonotonicNS: end))
            }
        }
        return out
    }
}

// MARK: - Apple On-Device Speech Transcriber (SFSpeechRecognizer, Zero Network)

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

    public init(localeIdentifier: String = "en-US") {
        self.localeIdentifier = localeIdentifier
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
        lock.withLock {
            preRoll.removeAll()
            self.recognizer = rec
            beginRecognitionRequestLocked(anchorNS: LiveClock.monotonicNanoseconds())
        }
    }

    public func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {
        let req: SFSpeechAudioBufferRecognitionRequest? = lock.withLock {
            if request == nil, recognizer != nil {
                let cutoff = chunk.captureMonotonicNS > 400_000_000 ? chunk.captureMonotonicNS - 400_000_000 : 0
                preRoll.removeAll { $0.captureMonotonicNS < cutoff }
                guard speechOnset else {
                    preRoll.append(chunk)
                    if preRoll.count > 24 { preRoll.removeFirst() }
                    return nil
                }
                beginRecognitionRequestLocked(anchorNS: preRoll.first?.captureMonotonicNS ?? chunk.captureMonotonicNS)
                for prior in preRoll {
                    if let pcm = Self.pcmBuffer(from: prior) { request?.append(pcm) }
                }
                preRoll.removeAll()
            }
            return request
        }
        guard let req, let pcmBuffer = Self.pcmBuffer(from: chunk) else { return }
        req.append(pcmBuffer)
    }

    public func commitTurn(endedAtMonotonicNS: UInt64) async {
        let req = lock.withLock { () -> SFSpeechAudioBufferRecognitionRequest? in
            let current = request
            request = nil
            return current
        }
        req?.endAudio()
    }

    public func stop() async {
        let (req, activeTask) = lock.withLock { () -> (SFSpeechAudioBufferRecognitionRequest?, SFSpeechRecognitionTask?) in
            let r = request
            let t = task
            request = nil
            task = nil
            recognizer = nil
            preRoll.removeAll()
            return (r, t)
        }
        req?.endAudio()
        activeTask?.cancel()
    }

    /// Pure deterministic converter from Apple `SFTranscriptionSegment`-like tuples to `TimedWord`s.
    public static func wordsFromSegments(
        _ segments: [(substring: String, timestamp: TimeInterval, duration: TimeInterval, confidence: Float)],
        anchorMonotonicNS: UInt64
    ) -> [TimedWord] {
        segments.map { seg in
            let startNS = anchorMonotonicNS + UInt64(max(0, seg.timestamp) * 1_000_000_000.0)
            let durNS = UInt64(max(0, seg.duration) * 1_000_000_000.0)
            return TimedWord(
                word: seg.substring,
                startMonotonicNS: startNS,
                endMonotonicNS: startNS + durNS,
                confidence: seg.confidence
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

    private func beginRecognitionRequestLocked(anchorNS: UInt64) {
        guard let rec = recognizer else { return }
        let req = Self.recognitionRequest(for: rec.locale)
        turnCounter += 1
        let itemID = "apple-stt-\(turnCounter)"
        request = req

        task = rec.recognitionTask(with: req) { [weak self, weak rec] result, _ in
            guard let self, let result else { return }
            let tuples = result.bestTranscription.segments.map {
                ($0.substring, $0.timestamp, $0.duration, $0.confidence)
            }
            // An earlier request may finish after the following one has begun.
            let anchor = anchorNS
            let words = Self.wordsFromSegments(tuples, anchorMonotonicNS: anchor)
            let endNS = words.last?.endMonotonicNS ?? LiveClock.monotonicNanoseconds()
            let utterance = TranscriptUtterance(
                itemID: itemID,
                text: result.bestTranscription.formattedString,
                words: words,
                isFinal: result.isFinal,
                speechOnsetNS: anchor,
                completedNS: endNS
            )
            let handler = self.lock.withLock {
                guard let rec, self.recognizer === rec else { return nil as (@Sendable (TranscriptUtterance) -> Void)? }
                return result.isFinal ? self.onFinal : self.onDelta
            }
            handler?(utterance)
        }
    }

    private static func pcmBuffer(from chunk: AudioChunk) -> AVAudioPCMBuffer? {
        let frameCount = chunk.pcm16Data.count / 2
        guard frameCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: chunk.sampleRate, channels: 1, interleaved: true),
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

// MARK: - Offline Deterministic Stub Transcriber

public final class OfflineStubTranscriber: StreamingTranscriber, @unchecked Sendable {
    private let lock = NSLock()
    public let backend: TranscriptionBackendKind = .offlineStub
    private var onDelta: (@Sendable (TranscriptUtterance) -> Void)?
    private var onFinal: (@Sendable (TranscriptUtterance) -> Void)?

    public init() {}

    public func setHandlers(
        onDelta: (@Sendable (TranscriptUtterance) -> Void)?,
        onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    ) {
        lock.withLock {
            self.onDelta = onDelta
            self.onFinal = onFinal
        }
    }

    public func start() async throws {}
    public func appendAudioChunk(_ chunk: AudioChunk, speechOnset: Bool) async {}
    public func commitTurn(endedAtMonotonicNS: UInt64) async {}
    public func stop() async {}

}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

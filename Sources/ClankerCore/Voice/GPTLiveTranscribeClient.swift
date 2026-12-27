import Foundation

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

    public enum StartError: Error, Equatable {
        case authRejected
    }

    /// Languages, names and setting that help it hear right, read at each connection.
    public var context: (@Sendable () -> SpeechContext)?
    /// Called when the server rejects the API key (HTTP 401) during reconnect.
    public var onAuthRejected: (@Sendable () -> Void)?

    private var onDelta: (@Sendable (TranscriptUtterance) -> Void)?
    private var onFinal: (@Sendable (TranscriptUtterance) -> Void)?
    private var receiveTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var isConnected: Bool = false
    /// Started and not stopped: a socket that closes now is reopened.
    private var wanted = false
    /// The turn being said, then turns waiting for their words. Said again if the connection drops.
    private var nextTurnID = 1
    private var turns: [(id: Int, audio: [Data], window: (onsetNS: UInt64, endNS: UInt64)?, itemID: String?)] = []
    private var uncommittedTurnVersion: UInt64 = 0
    private static let maxTurnChunks = 3_000
    private static let maxBufferedTurns = 8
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
        let (priorReader, myGeneration) = lock.withLock { () -> (Task<Void, Never>?, UInt64) in
            wanted = true
            sessionGeneration &+= 1
            resetSessionStateLocked()
            let prev = receiveTask
            receiveTask = nil
            return (prev, sessionGeneration)
        }
        priorReader?.cancel()
        guard try await open(url, headers, generation: myGeneration) else { return }
        let reader = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let text = try await self.transport.receiveText()
                    self.handleServerEventJSON(text, receivedAtMonotonicNS: LiveClock.monotonicNanoseconds())
                } catch {
                    guard !Task.isCancelled, await self.reopen(url, headers, generation: myGeneration) else { return }
                }
            }
        }
        let (keep, staleReader) = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard wanted, sessionGeneration == myGeneration else { return (false, nil) }
            let prev = receiveTask
            receiveTask = reader
            return (true, prev)
        }
        staleReader?.cancel()
        if !keep {
            reader.cancel()
            if !lock.withLock({ wanted }) { transport.close() }
        }
    }

    private func resetSessionStateLocked() {
        turns.removeAll()
        uncommittedTurnVersion &+= 1
        pendingCommittedItemQueue.removeAll()
        itemWindows.removeAll()
        accumulatedTextByItem.removeAll()
        timedWordsByItem.removeAll()
        pendingWordFragmentByItem.removeAll()
        preroll.removeAll()
        inUtterance = false
        appendedAudioBytes = 0
        bufferedIdleMS = 0
        quietMS = 0
        activeSpeechOnsetNS = 0
        activeSpeechEndNS = 0
    }

    /// False when voice was turned off or superseded while this was opening.
    private func open(_ url: URL, _ headers: [String: String], generation: UInt64) async throws -> Bool {
        do {
            try await transport.connect(url: url, headers: headers)
            try await send(buildSessionUpdatePayload())
        } catch {
            if transport.handshakeStatus == 401 { throw StartError.authRejected }
            throw error
        }
        let (connected, shouldClose) = lock.withLock { () -> (Bool, Bool) in
            let ok = wanted && sessionGeneration == generation
            if ok { isConnected = true }
            return (ok, !wanted)
        }
        if shouldClose { transport.close() }
        return connected
    }

    private func send(_ payload: [String: Any]) async throws {
        guard let data = SafeJSON.data(payload) else {
            throw ModelAdapterError.invalidPayload("Transcription payload could not be serialized to JSON.")
        }
        try await transport.send(text: String(decoding: data, as: UTF8.self))
    }

    /// The socket closed under us (they last an hour at most). Opens another, however long the network is away,
    /// and says again whatever has no words yet.
    private func reopen(_ url: URL, _ headers: [String: String], generation: UInt64) async -> Bool {
        guard !Task.isCancelled else { return false }
        let stillCurrent = lock.withLock { () -> Bool in
            guard sessionGeneration == generation else { return false }
            isConnected = false
            return wanted
        }
        guard stillCurrent else { return false }
        var attempt = 0
        while lock.withLock({ wanted && sessionGeneration == generation }), !Task.isCancelled, transport.handshakeStatus != 401 {
            try? await Task.sleep(nanoseconds: reconnectDelayNS << UInt64(min(attempt, 4)))
            guard lock.withLock({ wanted && sessionGeneration == generation }), !Task.isCancelled else { break }
            attempt += 1
            do {
                try await transport.connect(url: url, headers: headers)
                try await send(buildSessionUpdatePayload())
                guard let startVersion = lock.withLock({ () -> UInt64? in
                    guard wanted && sessionGeneration == generation else { return nil }
                    for i in turns.indices { turns[i].itemID = nil }
                    pendingCommittedItemQueue = turns.compactMap(\.window)
                    itemWindows.removeAll(); accumulatedTextByItem.removeAll(); timedWordsByItem.removeAll(); pendingWordFragmentByItem.removeAll()
                    return uncommittedTurnVersion
                }) else { break }
                // Someone may go on talking meanwhile: it is connected only once nothing is left to say again.
                var turn = 0, piece = 0, version = startVersion
                var startedUncommittedAt: Int?
                while let next = lock.withLock({ nextUnsaidLocked(&turn, &piece, version: &version, startedUncommittedAt: &startedUncommittedAt, generation: generation) }) { try await send(next) }
                guard lock.withLock({ isConnected && sessionGeneration == generation }) else { break }
                LiveCompanionController.log("voice: reconnected after \(attempt)")
                return true
            } catch {
                // About 20 seconds by now: acting on what was said before that would come out of nowhere.
                if attempt >= 8 { lock.withLock { turns.removeAll { $0.window != nil } } }
            }
        }
        // Opened just as voice was turned off. If it is on again already, the connection is the new one's.
        if !lock.withLock({ wanted }) { transport.close() }
        if transport.handshakeStatus == 401, lock.withLock({ wanted && sessionGeneration == generation }) {
            onAuthRejected?()
        }
        LiveCompanionController.log("voice: connection closed")
        return false
    }

    private func nextUnsaidLocked(
        _ turn: inout Int,
        _ piece: inout Int,
        version: inout UInt64,
        startedUncommittedAt: inout Int?,
        generation: UInt64
    ) -> [String: Any]? {
        guard wanted, sessionGeneration == generation else { return nil }
        if version != uncommittedTurnVersion {
            version = uncommittedTurnVersion
            if let rewind = startedUncommittedAt {
                turn = max(0, rewind - 1)
                piece = 0
                startedUncommittedAt = nil
                return ["type": "input_audio_buffer.clear"]
            }
        }
        if let current = turns.first(where: { $0.id > turn }) {
            if piece < current.audio.count {
                if current.window == nil, startedUncommittedAt == nil { startedUncommittedAt = current.id }
                piece += 1
                return buildAudioAppendPayload(pcm16Data: current.audio[piece - 1])
            }
            if current.window != nil {
                if startedUncommittedAt == current.id { startedUncommittedAt = nil }
                (turn, piece) = (current.id, 0)
                return buildAudioCommitPayload()
            }
        }
        isConnected = true
        return nil
    }

    /// Audio kept from just before someone starts to speak, so the first sound of a sentence is never missing.
    private let prerollMS: Double = 1_000
    /// Maximum idle non-speech audio kept in the server's input buffer before clearing stale silence.
    private let maxIdleBufferMS: Double = 2_000
    private var preroll: [AudioChunk] = []
    private var inUtterance = false
    private var appendedAudioBytes = 0
    private var bufferedIdleMS: Double = 0
    /// Quiet this long and audio stops going out until someone speaks: silence is billed like speech. The moment before
    /// they speak is kept, so nothing is cut off. Not sooner, because the words come a little later after a gap.
    private let quietAfterMS: Double = 10_000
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
                uncommittedTurnVersion &+= 1
                let turnID = nextTurnID
                nextTurnID += 1
                turns.append((id: turnID, audio: preroll.map(\.pcm16Data) + [chunk.pcm16Data], window: nil, itemID: nil))
                while turns.count > Self.maxBufferedTurns {
                    let evicted = turns.removeFirst()
                    if let win = evicted.window, evicted.itemID == nil,
                       let qIdx = pendingCommittedItemQueue.firstIndex(where: { $0.onsetNS == win.onsetNS && $0.endNS == win.endNS }) {
                        pendingCommittedItemQueue.remove(at: qIdx)
                    }
                }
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
        if shouldClear { try? await send(["type": "input_audio_buffer.clear"]) }
        var sentSeconds = 0.0
        for c in toSend {
            do {
                try await send(buildAudioAppendPayload(pcm16Data: c.pcm16Data))
                sentSeconds += Self.chunkDurationMS(c) / 1_000
            } catch {
                break
            }
        }
        if sentSeconds > 0 { bill(sentSeconds) }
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
        if shouldCommit { try? await send(buildAudioCommitPayload()) }
    }

    public func stop() async {
        bill(0, all: true)
        let reader = lock.withLock { () -> Task<Void, Never>? in
            sessionGeneration &+= 1
            isConnected = false
            wanted = false
            resetSessionStateLocked()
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
                    let matchedWindow: (onsetNS: UInt64, endNS: UInt64)?
                    if !pendingCommittedItemQueue.isEmpty {
                        let win = pendingCommittedItemQueue.removeFirst()
                        itemWindows[itemID] = win
                        matchedWindow = win
                    } else if activeSpeechOnsetNS > 0 {
                        itemWindows[itemID] = (onsetNS: activeSpeechOnsetNS, endNS: receivedAtMonotonicNS)
                        matchedWindow = nil
                    } else {
                        matchedWindow = nil
                    }
                    if let win = matchedWindow,
                       let idx = turns.firstIndex(where: { $0.window?.onsetNS == win.onsetNS && $0.window?.endNS == win.endNS && $0.itemID == nil }) {
                        turns[idx].itemID = itemID
                    } else if matchedWindow == nil,
                              let idx = turns.firstIndex(where: { $0.window != nil && $0.itemID == nil }) {
                        turns[idx].itemID = itemID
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
                if let idx = turns.firstIndex(where: { $0.itemID == itemID }) {
                    turns.remove(at: idx)
                } else if let idx = turns.firstIndex(where: { $0.window != nil && $0.itemID == nil }) {
                    turns.remove(at: idx)
                }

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
            let ended = ["type": "conversation.item.input_audio_transcription.completed", "item_id": itemID, "transcript": ""]
            return SafeJSON.data(ended).flatMap { handleServerEventJSON(String(decoding: $0, as: UTF8.self), receivedAtMonotonicNS: receivedAtMonotonicNS) }

        case "error":
            let code = (obj["error"] as? [String: Any])?["code"] as? String ?? "unknown"
            LiveCompanionController.log("voice: error \(code)")
            if code == "input_audio_buffer_commit_empty" {
                lock.withLock {
                    let popped = pendingCommittedItemQueue.isEmpty ? nil : pendingCommittedItemQueue.removeFirst()
                    if let win = popped,
                       let idx = turns.firstIndex(where: { $0.window?.onsetNS == win.onsetNS && $0.window?.endNS == win.endNS && $0.itemID == nil }) {
                        turns.remove(at: idx)
                    } else if popped == nil,
                              let idx = turns.firstIndex(where: { $0.window != nil && $0.itemID == nil }) {
                        turns.remove(at: idx)
                    }
                }
            }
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
                TimedWord(word: token, startMonotonicNS: sw.startMonotonicNS, endMonotonicNS: sw.endMonotonicNS)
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

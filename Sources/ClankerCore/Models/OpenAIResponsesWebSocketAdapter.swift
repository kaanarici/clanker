import CoreGraphics
import Foundation

/// One persistent Responses WebSocket to Terra. Warms up with `generate: false`, chains turns with
/// `previous_response_id`, streams tool arguments into `CommandUpdate`s, and steers with `response.steer`.
/// Terra never sees frame ids: every call is stamped with the screenshot it was grounded on.
public final class OpenAIResponsesWebSocketAdapter: LiveModelLifecycle, @unchecked Sendable {
    /// One response's function calls. Their outputs go back together in one `response.create`.
    typealias Batch = ToolCallBatch<[String: Any]>

    /// The instructions this adapter sends: Terra's, plus the native-audio note for the Realtime model.
    public let instructions: String

    let lock = NSLock()
    public let configuration: ModelConfiguration
    public let allowHelpers: Bool
    /// The model writes `act` scripts and gives positions in pixels.
    private let scripted: Bool

    let runtimeAPIKey: String?
    private let transport: LiveWebSocketTransport
    private let usesCustomTransport: Bool

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    public var onConnectionReset: (@Sendable (String) -> Void)?
    /// Terra finished a reply without asking for any action: the task is done.
    public var onTaskFinished: (@Sendable () -> Void)?
    /// The server refused the API key (handshake 401 or an invalid_api_key error).
    public var onAuthRejected: (@Sendable () -> Void)?
    /// The socket dropped without us closing it.
    public var onDisconnected: (@Sendable () -> Void)?
    /// A server error event or failed reply, with its code and message.
    public var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)?
    /// Milliseconds from sending a turn to the model's first output.
    public var onReplyLatency: (@Sendable (Double) -> Void)?
    /// A turn that couldn't be sent (spend cap reached); `resendUnsent()` sends it later.
    public private(set) var unsentPayload: [String: Any]?
    public var hasUnsentTurn: Bool { lock.withLock { unsentPayload != nil } }
    private var closingOnPurpose = false
    var turnSentNS: UInt64?
    var lastServerEventNS: UInt64 = 0
    /// Observes every raw server event (for latency measurement and cost accounting).
    public var onRawEvent: (@Sendable (String, [String: Any]) -> Void)?
    public var budget: LiveBudget?

    private var isConnected = false
    private var connecting: Task<Void, Error>?
    var isWarmedUp = false
    private var warmupToken: UUID?
    private var receiveTask: Task<Void, Never>?
    /// A stopped create without a response ID cannot be distinguished from
    /// the next create. Never guess from arrival order or discard a new reply.
    private var replaceSocketBeforeSend = false
    private var contextLostAfterStop = false
    /// Replies in the current conversation, beyond warming up and pictures sent ahead.
    var repliesSoFar = 0
    private static let contextReset = "The previous request was stopped and earlier context is gone. Use the new request and current screen only. Ask if the target is unclear."
    var unattributedItems: Set<String> = []

    public internal(set) var previousResponseID: String?
    public internal(set) var activeResponseID: String?
    var supersededResponses: Set<String> = []
    var steeredResponses: [String: Int] = [:]

    /// Context of the last thing we sent; a newly created response (including a steered successor) adopts it.
    var lastSent = TurnContext()
    var active = TurnContext()
    var batches: [(responseID: String, batch: Batch)] = []
    /// User messages that arrived while tool outputs were pending; they go out with those outputs,
    /// or steer the next reply if it was already requested.
    var queuedUserItems: [[String: Any]] = []
    /// Queued steers handed off from `response.created` whose async `steer(...)` task has not started yet.
    var pendingSteers = 0
    /// A turn was requested and its `response.created` hasn't arrived yet.
    var awaitingResponse = false
    /// Function calls Terra issued whose outputs have not been sent yet.
    var unansweredCallIDs: Set<String> = []
    /// Set by Stop: drop the rest of the current reply and send nothing back until the next task.
    var stoppedByUser = false
    var stream = ToolCallStream()

    /// `generate: false` requests sent and not created yet, oldest first, with the frame each one carries.
    var pendingPreloads: [(token: UUID, frameID: UInt64?)] = []
    /// Created `generate: false` responses not completed yet, with their frame.
    var openPreloads: [String: UInt64?] = [:]
    /// The screenshot the model already has from the latest preload; a turn on it sends just the words.
    public internal(set) var preloadedFrameID: UInt64?
    /// A tool call started streaming, its arguments are complete, or tool outputs went out (latency timing).
    public var onToolCallStarted: (@Sendable () -> Void)?
    public var onToolCallReady: (@Sendable (String) -> Void)?
    public var onOutputsSent: (@Sendable () -> Void)?
    /// Native audio: chunks kept from just before speech onset, and whether an utterance is streaming.
    private var audioPreroll: [Data] = []
    private var audioStreaming = false
    private var audioSender: Task<Void, Never>?

    /// True while Terra is replying or waiting on tool outputs: a new user message then steers the task.
    public var isBusy: Bool {
        lock.withLock { isBusyLocked }
    }

    /// A turn is out and the model hasn't started its answer.
    var isAwaitingFirstWord: Bool { lock.withLock { turnSentNS != nil } }

    public init(
        configuration: ModelConfiguration = .preferredTerraFast,
        runtimeAPIKey: String? = nil,
        transport: LiveWebSocketTransport? = nil,
        instructions custom: String? = nil,
        allowHelpers: Bool = true,
        scripted: Bool = true
    ) {
        self.configuration = configuration
        self.allowHelpers = allowHelpers
        self.scripted = scripted && !configuration.isRealtime
        self.runtimeAPIKey = runtimeAPIKey
        let base = transport ?? URLSessionLiveWebSocketTransport()
        let terra = custom ?? TerraToolCatalog.opening + TerraToolCatalog.desktopInstructions(scripted: self.scripted)
        stream.pixels = self.scripted
        let instructions = configuration.isRealtime ? terra + "\n" + TerraToolCatalog.nativeAudioInstructions : terra
        self.instructions = instructions
        if configuration.isRealtime {
            var session: [String: Any] = ["model": configuration.modelID, "instructions": instructions, "tools": TerraToolCatalog.toolSchemas(includeHelpers: allowHelpers), "parallel_tool_calls": true]
            if configuration.reasoningEffort != .none { session["reasoning"] = ["effort": configuration.reasoningEffort.rawValue] }
            self.transport = RealtimeDialectTransport(inner: base, sessionSource: session)
        } else {
            self.transport = base
        }
        self.usesCustomTransport = transport != nil
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    // MARK: - Wire Payloads

    /// Envelope shared by warmup and every turn so the prompt prefix caches. No `stream` or `background` over WebSocket.
    public func buildTurnPayload(input: [[String: Any]], previousResponseID prevID: String?) -> [String: Any] {
        var payload: [String: Any] = [
            "type": "response.create",
            "stream_id": configuration.streamID,
            "model": configuration.modelID,
            "store": false,
            "instructions": instructions,
            "tools": TerraToolCatalog.toolSchemas(includeHelpers: allowHelpers, scripted: scripted),
            "parallel_tool_calls": true,
            "prompt_cache_key": configuration.promptCacheKey
        ]
        // Sent even for none: leaving it out means the model's default (medium for Terra).
        payload["reasoning"] = ["effort": configuration.reasoningEffort.rawValue]
        if configuration.speedTier != .default {
            payload["service_tier"] = configuration.speedTier.rawValue
        }
        if let prevID, !prevID.isEmpty {
            payload["previous_response_id"] = prevID
        }
        payload["input"] = input
        return payload
    }

    /// `response.create` with `generate: false`: warms the connection and prompt prefix without generating.
    public func buildWarmupPayload() -> [String: Any] {
        var payload = buildTurnPayload(input: [], previousResponseID: nil)
        payload["generate"] = false
        return payload
    }

    /// `response.steer` accepts only `type`, `previous_response_id` and `input`.
    public static func buildSteerPayload(previousResponseID: String, input: [[String: Any]]) -> [String: Any] {
        ["type": "response.steer", "previous_response_id": previousResponseID, "input": input]
    }

    /// Image detail for screenshots ("high", "auto" or "low").
    nonisolated(unsafe) public static var imageDetail = "high"

    private static func image(_ jpeg: Data, detail: String = imageDetail) -> [String: Any] {
        ["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())", "detail": detail]
    }

    /// The desk map that rides along with every screenshot.
    private static func screenContext(_ observation: Observation?, pixels: Bool) -> String {
        guard let observation else { return "" }
        let size = observation.transform.imagePixelSize
        return (pixels ? String(format: "\nScreenshot: %.0f x %.0f pixels.", size.width, size.height) : "") + (observation.desktopContext.map { "\n" + $0 } ?? "")
    }

    /// Tool result. Actions carry a fresh screenshot and the desk map; drawing results are plain text.
    public static func buildFunctionCallOutputItem(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation? = nil,
        pixels: Bool = false
    ) -> [String: Any] {
        guard let jpeg = postActionFrame?.jpegData else {
            return ["type": "function_call_output", "call_id": callID, "output": outputJSON]
        }
        return [
            "type": "function_call_output",
            "call_id": callID,
            "output": [["type": "input_text", "text": outputJSON + screenContext(observation, pixels: pixels)], image(jpeg)]
        ]
    }

    public static func buildUserMessageItem(
        instruction: String,
        observation: Observation?,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        pixels: Bool = false,
        imageSize: CGSize? = nil
    ) -> [String: Any] {
        let text = instruction + deicticPromptSuffix(deicticCrop, pixels: pixels, imageSize: imageSize, observation: observation)
        var content: [[String: Any]] = [["type": "input_text", "text": text + screenContext(observation, pixels: pixels)]]
        if let crop = deicticCrop?.cropJPEGData { content.append(image(crop)) }
        if let jpeg = frame?.jpegData { content.append(image(jpeg)) }
        return ["type": "message", "role": "user", "content": content]
    }

    // MARK: - Connection

    public func validateConnectionPreconditions() throws -> (url: URL, headers: [String: String]) {
        if !usesCustomTransport {
            guard configuration.allowNetworkTransmission else { throw ModelAdapterError.networkTransmissionDisabled }
            guard let key = runtimeAPIKey, !key.isEmpty else { throw ModelAdapterError.missingRuntimeAPIKey }
        }
        guard let url = URL(string: configuration.endpointURL), url.scheme == "wss" || url.scheme == "ws" else {
            throw ModelAdapterError.invalidEndpointURL(configuration.endpointURL)
        }
        var headers: [String: String] = [:]
        if let key = runtimeAPIKey, !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        return (url, headers)
    }

    public func ensureConnected() async throws {
        // Speech onset, screen preload and the turn commit share a handshake.
        let pending: Task<Void, Error>? = lock.withLock {
            if let connecting { return connecting }
            guard !isConnected || replaceSocketBeforeSend else { return nil }
            let task = Task {
                defer { lock.withLock { connecting = nil } }
                if lock.withLock({ replaceSocketBeforeSend }) { closeConnection(keepingAudio: true) }
                try Task.checkCancellation()
                try await openConnection()
            }
            connecting = task
            return task
        }
        try await pending?.value
    }

    private func openConnection() async throws {
        let (url, headers) = try validateConnectionPreconditions()
        let started = LiveClock.monotonicNanoseconds()
        try await transport.connect(url: url, headers: headers)
        let took = LiveClock.elapsedMilliseconds(since: started)
        if took > 1_500 { LiveCompanionController.log(String(format: "slow connection: opened in %.0fms", took)) }
        if Task.isCancelled {
            transport.close()
            throw CancellationError()
        }
        lock.withLock {
            isConnected = true
            closingOnPurpose = false
        }
        let reader = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let event = try await self.transport.receiveText()
                    guard !Task.isCancelled else { return }
                    self.handleServerEventJSON(event)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.lock.withLock { self.isConnected = false }
                    let onPurpose = self.lock.withLock { self.closingOnPurpose }
                    if self.transport.handshakeStatus == 401 { self.onAuthRejected?() }
                    else if !onPurpose { self.onDisconnected?() }
                    break
                }
            }
        }
        lock.withLock { receiveTask = reader }
    }

    public func warmUp() async {
        let myToken = UUID()
        let shouldStart = lock.withLock { () -> Bool in
            guard warmupToken == nil, !(isWarmedUp && isConnected), !isBusyLocked, activeResponseID == nil,
                  !awaitingResponse, pendingPreloads.isEmpty else { return false }
            warmupToken = myToken
            return true
        }
        guard shouldStart else { return }
        defer { lock.withLock { if warmupToken == myToken { warmupToken = nil } } }
        do {
            try await ensureConnected()
            let token = UUID()
            let armed = lock.withLock { () -> Bool in
                guard !(isWarmedUp && isConnected), !isBusyLocked, activeResponseID == nil,
                      !awaitingResponse, pendingPreloads.isEmpty else { return false }
                pendingPreloads.append((token, nil))
                return true
            }
            guard armed else { return }
            do { try await sendJSON(buildWarmupPayload()) } catch {
                lock.withLock { pendingPreloads.removeAll { $0.token == token } }
                throw error
            }
            lock.withLock { isWarmedUp = true }
        } catch {
            // Network stays off until the user opts in.
        }
    }

    /// Sends the screenshot and desk map ahead of the words (`generate: false`, chained on the conversation)
    /// so the model has read the screen by the time the user finishes. Only while idle. Returns whether it went out.
    @discardableResult
    public func preload(observation: Observation, frame: CapturedFrame?) async -> Bool {
        guard frame?.jpegData != nil, (try? await ensureConnected()) != nil else { return false }
        let token = UUID()
        let prepared: (payload: [String: Any], clearedCallIDs: Set<String>)? = lock.withLock {
            guard !isBusyLocked, activeResponseID == nil, !awaitingResponse, preloadedFrameID != observation.frameID else { return nil }
            // Calls left open by a Stop need outputs before the chain can continue.
            let cleared = unansweredCallIDs
            let outputs = cleared.sorted().map { Self.output($0, "{\"ok\":false,\"stopped_by_user\":true}") }
            unansweredCallIDs.removeAll()
            let screen = Self.buildUserMessageItem(instruction: "The screen now.", observation: observation, frame: frame, deicticCrop: nil, pixels: stream.pixels)
            var p = buildTurnPayload(input: outputs + [screen], previousResponseID: previousResponseID)
            // `prompt_cache_options.prewarm` is refused on this request (live check), so the screenshot is
            // uploaded and prepared here, and written to the prompt cache by the turn itself.
            p["generate"] = false
            pendingPreloads.append((token, observation.frameID))
            return (p, cleared)
        }
        guard let prepared else { return false }
        do { try await sendJSON(prepared.payload) } catch {
            lock.withLock {
                pendingPreloads.removeAll { $0.token == token }
                unansweredCallIDs.formUnion(prepared.clearedCallIDs)
            }
            return false
        }
        return true
    }

    private var isBusyLocked: Bool {
        !stoppedByUser && (activeResponseID != nil || awaitingResponse || !batches.isEmpty)
    }

    /// Max wait for in-flight preloads to settle before sending a new turn (tests lower this).
    public var preloadWaitTimeoutMS: Int = 1_500

    /// Waits until every preload sent has completed, so the next turn chains on it.
    private func awaitPreloads() async {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(preloadWaitTimeoutMS) * 1_000_000
        while lock.withLock({ !pendingPreloads.isEmpty || !openPreloads.isEmpty }) {
            guard LiveClock.monotonicNanoseconds() < deadline else {
                lock.withLock { pendingPreloads.removeAll(); openPreloads.removeAll(); preloadedFrameID = nil }
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - Native Audio (Realtime)

    /// Streams mic audio to the Realtime session from just before speech onset until the turn is committed.
    /// Call in capture order; chunks go out in that order on one sender.
    public func streamAudio(_ chunk: AudioChunk, speechOnset: Bool) {
        guard configuration.isRealtime, lock.withLock({ isConnected || connecting != nil }) else { return }
        let toSend: [Data] = lock.withLock {
            if speechOnset && !audioStreaming {
                audioStreaming = true
                defer { audioPreroll.removeAll() }
                return audioPreroll + [chunk.pcm16Data]
            }
            if audioStreaming { return [chunk.pcm16Data] }
            audioPreroll.append(chunk.pcm16Data)
            if audioPreroll.count > 15 { audioPreroll.removeFirst() }
            return []
        }
        guard !toSend.isEmpty else { return }
        lock.withLock {
            let previous = audioSender
            audioSender = Task { [weak self] in
                await previous?.value
                // An interrupted native request can require a fresh socket.
                // Reconnect before the next utterance's first buffered samples.
                guard let self, !Task.isCancelled else { return }
                if self.lock.withLock({ self.replaceSocketBeforeSend || self.connecting != nil }) {
                    guard (try? await self.ensureConnected()) != nil else { return }
                }
                for pcm in toSend {
                    try? await self.sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
                }
            }
        }
    }

    /// Ends a spoken turn: commits the audio and asks for a reply (or, while busy, leaves it for the next reply).
    public func submitAudioTurn(observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        guard configuration.isRealtime else { return }
        // The first chunk may need to reopen the session. Finish sending every
        // buffered sample before committing, even on a short utterance.
        await lock.withLock { audioSender }?.value
        guard (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        let (payload, expectsReply, cancelled): ([String: Any], Bool, [CommandUpdate]) = lock.withLock {
            audioStreaming = false
            lastSent = ctx
            if !stoppedByUser && isBusyLocked { return (["type": "input_audio_buffer.commit"], false, []) }
            let lostContext = contextLostAfterStop
            let (outputs, cancelled) = startTurnLocked(ctx, audio: true)
            var p = buildTurnPayload(input: outputs, previousResponseID: previousResponseID)
            if lostContext { p["instructions"] = instructions + "\n" + Self.contextReset }
            p["commit_audio"] = true
            return (p, true, cancelled)
        }
        cancelled.forEach(emit)
        if expectsReply {
            await sendTurn(payload)
        } else {
            try? await sendJSON(payload)
        }
    }

    // MARK: - LiveModelAdapter

    static func output(_ callID: String, _ json: String) -> [String: Any] {
        ["type": "function_call_output", "call_id": callID, "output": json]
    }

    /// Start a typed or spoken request. While its creation is pending, corrections
    /// must queue here, never steer a stopped response that is still draining.
    private func startTurnLocked(_ ctx: TurnContext, audio: Bool = false) -> (outputs: [[String: Any]], cancelled: [CommandUpdate]) {
        let reason = stoppedByUser ? "{\"ok\":false,\"stopped_by_user\":true}" : "{\"ok\":false,\"interrupted\":true}"
        let outputs = unansweredCallIDs.sorted().map { Self.output($0, reason) }
        let cancelled = stream.cancel(responseID: nil)
        stoppedByUser = false
        unansweredCallIDs.removeAll()
        batches.removeAll()
        queuedUserItems.removeAll()
        active = ctx
        if let activeResponseID { supersededResponses.insert(activeResponseID) }
        activeResponseID = nil
        awaitingResponse = true
        guard contextLostAfterStop else { return (outputs, cancelled) }
        contextLostAfterStop = false
        guard !audio else { return (outputs, cancelled) }
        let reset = Self.buildUserMessageItem(instruction: Self.contextReset, observation: nil, frame: nil, deicticCrop: nil)
        return (outputs + [reset], cancelled)
    }

    public func submitInstruction(
        _ instruction: String,
        observation: Observation,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        guard (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        // Only a completed preload on the current connection can stand in for an upload.
        let uploaded = lock.withLock { preloadedFrameID }
        let sameFrame = uploaded == observation.frameID
        let samePixels = uploaded != nil && frame?.identicalPreloadID == uploaded
        let message = Self.buildUserMessageItem(instruction: instruction,
            observation: sameFrame ? nil : observation, frame: sameFrame || samePixels ? nil : frame, deicticCrop: deicticCrop,
            pixels: stream.pixels, imageSize: observation.transform.imagePixelSize)
        enum Route { case steer(String), queued, create([[String: Any]], [CommandUpdate]) }
        let route = lock.withLock { () -> Route in
            lastSent = ctx
            if !stoppedByUser, let inFlight = activeResponseID { return .steer(inFlight) }
            if !stoppedByUser, !batches.isEmpty || awaitingResponse {
                queuedUserItems.append(message)
                return .queued
            }
            let (outputs, cancelled) = startTurnLocked(ctx)
            return .create(outputs, cancelled)
        }
        switch route {
        case .steer(let responseID):
            await steer(responseID, input: [message])
        case .queued:
            break
        case .create(let outputs, let cancelled):
            cancelled.forEach(emit)
            await sendTurn(buildTurnPayload(input: outputs + [message], previousResponseID: lock.withLock { previousResponseID }))
        }
    }

    public func submitToolOutput(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        guard (try? await ensureConnected()) != nil else { return }
        let item = Self.buildFunctionCallOutputItem(callID: callID, outputJSON: outputJSON, postActionFrame: postActionFrame, observation: observation, pixels: stream.pixels)
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser, let i = batches.firstIndex(where: { $0.batch.callIDs.contains(callID) }) else { return nil }
            batches[i].batch.outputs[callID] = item
            // The next response is grounded on the latest screenshot we report.
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    func steer(_ responseID: String, input: [[String: Any]], tracked: Bool = false) async {
        enum SteerAction { case drop, send, requeue }
        let action: SteerAction = lock.withLock {
            if tracked { pendingSteers = max(0, pendingSteers - 1) }
            guard !stoppedByUser else { return .drop }
            return activeResponseID == responseID ? .send : .requeue
        }
        switch action {
        case .drop: return
        case .requeue: sayAgain(input)
        case .send:
            lock.withLock { steeredResponses[responseID, default: 0] += 1 }
            do { try await sendJSON(Self.buildSteerPayload(previousResponseID: responseID, input: input)) } catch {
                lock.withLock { decrementSteerCountLocked(for: responseID) }
                sayAgain(input)
            }
        }
    }

    func decrementSteerCountLocked(for responseID: String) {
        guard let count = steeredResponses[responseID] else { return }
        if count <= 1 { steeredResponses.removeValue(forKey: responseID) } else { steeredResponses[responseID] = count - 1 }
    }

    /// Words the running reply couldn't take in go with the next turn, or start one if nothing is running. Queued at once:
    /// the reply may end with the very next event.
    func sayAgain(_ input: [[String: Any]]) {
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser else { return nil }
            queuedUserItems += input
            return activeResponseID == nil && batches.isEmpty && !awaitingResponse ? queuedTurnLocked() : nil
        }
        if let payload { Task { await sendTurn(payload) } }
    }

    /// The words still waiting, as a turn of their own.
    func queuedTurnLocked() -> [String: Any]? {
        guard !queuedUserItems.isEmpty else { return nil }
        defer { queuedUserItems.removeAll() }
        active = lastSent
        awaitingResponse = true
        return buildTurnPayload(input: queuedUserItems, previousResponseID: previousResponseID)
    }

    private func sendOutputs(_ payload: [String: Any]) async {
        guard await sendTurn(payload) else { return }
        onOutputsSent?()
    }

    /// Sends a turn that asks for a reply. If it can't go out, it's kept for `resendUnsent()` and the
    /// adapter stops waiting for a reply that will never come.
    @discardableResult
    func sendTurn(_ payload: [String: Any]) async -> Bool {
        lock.withLock { turnSentNS = LiveClock.monotonicNanoseconds() }
        do {
            try await sendJSON(payload)
            lock.withLock { unsentPayload = nil }
            return true
        } catch {
            lock.withLock {
                unsentPayload = payload
                awaitingResponse = false
                turnSentNS = nil
            }
            return false
        }
    }

    /// Sends the turn that was held back (after the spend cap was raised). Returns whether it went out.
    public func resendUnsent() async -> Bool {
        guard let payload = lock.withLock({ () -> [String: Any]? in
            guard let p = unsentPayload else { return nil }
            awaitingResponse = true
            return p
        }) else { return false }
        do {
            try await ensureConnected()
        } catch {
            lock.withLock {
                unsentPayload = payload
                awaitingResponse = false
            }
            return false
        }
        let stillAllowed = lock.withLock { () -> Bool in
            guard !stoppedByUser else {
                awaitingResponse = false
                return false
            }
            awaitingResponse = true
            return true
        }
        guard stillAllowed else { return false }
        return await sendTurn(payload)
    }

    /// Drops the socket and opens a new one, then checks the server answers within `timeoutMS`.
    /// The conversation starts over: the old chain lived only on the old socket.
    public func reconnect(timeoutMS: Int = 5_000) async -> Bool {
        await disconnect()
        let start = LiveClock.monotonicNanoseconds()
        await warmUp()
        let deadline = start + UInt64(timeoutMS) * 1_000_000
        while LiveClock.monotonicNanoseconds() < deadline {
            let (connected, heard) = lock.withLock { (isConnected, lastServerEventNS > start) }
            if heard { return true }
            if !connected { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    public func forgetConversation() -> Bool {
        lock.withLock {
            defer { repliesSoFar = 0 }
            previousResponseID = nil
            preloadedFrameID = nil
            unansweredCallIDs.removeAll()
            batches.removeAll()
            contextLostAfterStop = true
            return repliesSoFar > 0
        }
    }

    public func laterActions(after callID: String, all: Bool, timeoutMS: Int) async -> [String] {
        await Batch.laterActions(after: callID, all: all, timeoutMS: timeoutMS) { id in
            lock.withLock { batches.first(where: { $0.batch.callIDs.contains(id) })?.batch }
        }
    }

    /// Answers every call still waiting for an output (its action was dropped, e.g. by a display change),
    /// grounding the next reply on `observation`.
    public func answerPendingCalls(_ json: String, observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser else { return nil }
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            for i in batches.indices {
                for id in batches[i].batch.callIDs where batches[i].batch.outputs[id] == nil {
                    batches[i].batch.outputs[id] = Self.output(id, json)
                }
            }
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    /// The oldest finished response whose calls all have outputs, as one `response.create`.
    private func readyBatchPayloadLocked() -> [String: Any]? {
        guard let first = batches.first, first.batch.isReady else { return nil }
        batches.removeFirst()
        unansweredCallIDs.subtract(first.batch.callIDs)
        unansweredCallIDs.subtract(first.batch.lines.keys)
        let payload = buildTurnPayload(input: Self.answers(first.batch) + queuedUserItems,
                                       previousResponseID: first.responseID)
        queuedUserItems.removeAll()
        awaitingResponse = true
        return payload
    }

    /// One output per call the model made: the results of a script go back together, with the last screenshot.
    static func answers(_ batch: Batch) -> [[String: Any]] {
        let owner = Dictionary(batch.lines.flatMap { outer, ids in ids.map { ($0, outer) } }) { $1 }   // A server can use a call ID twice.
        var done: Set<String> = []
        return batch.callIDs.compactMap { id in
            guard let outer = owner[id] else { return batch.outputs[id] }
            guard done.insert(outer).inserted else { return nil }
            var texts: [String] = [], screen: [String: Any]?
            for (n, step) in batch.lines[outer]!.enumerated() {
                let out = batch.outputs[step]?["output"]
                let parts = out as? [[String: Any]] ?? []
                texts.append("\(n + 1): " + (out as? String ?? parts.first?["text"] as? String ?? "{}"))
                screen = parts.first { $0["type"] as? String == "input_image" } ?? screen
            }
            let text: [String: Any] = ["type": "input_text", "text": texts.joined(separator: "\n")]
            return ["type": "function_call_output", "call_id": outer, "output": [text] + (screen.map { [$0] } ?? [])]
        }
    }

    func finishBatch(responseID: String) {
        let payload: [String: Any]? = lock.withLock {
            if let i = batches.firstIndex(where: { $0.responseID == responseID }) {
                batches[i].batch.finished = true
            }
            return stoppedByUser ? nil : readyBatchPayloadLocked()
        }
        if let payload {
            Task { await self.sendOutputs(payload) }
        }
    }

    public func silenceImmediately() {
        lock.withLock { silenceImmediatelyLocked() }
    }

    private func silenceImmediatelyLocked() {
        if awaitingResponse { replaceSocketBeforeSend = true }
        stoppedByUser = true
        awaitingResponse = false
        batches.removeAll()
        queuedUserItems.removeAll()
        pendingSteers = 0
    }

    public func cancelInFlight(steeringRevision: UInt64) async {
        let cancelled: [CommandUpdate]? = lock.withLock {
            if steeringRevision > 0, lastSent.rev > steeringRevision { return nil }
            silenceImmediatelyLocked()
            return stream.cancel(responseID: nil)
        }
        cancelled?.forEach(emit)
    }

    public func disconnect() async {
        let opening = lock.withLock { connecting }
        opening?.cancel()
        if let opening {
            transport.close()
            _ = await opening.result
        }
        closeConnection(keepingAudio: false)
    }

    private func closeConnection(keepingAudio: Bool) {
        let reader = lock.withLock { () -> Task<Void, Never>? in
            closingOnPurpose = true
            replaceSocketBeforeSend = false
            isConnected = false
            isWarmedUp = false
            warmupToken = nil
            activeResponseID = nil
            supersededResponses.removeAll()
            steeredResponses.removeAll()
            unattributedItems.removeAll()
            pendingSteers = 0
            contextLostAfterStop = keepingAudio
            previousResponseID = nil
            repliesSoFar = 0
            stream.reset()
            unansweredCallIDs.removeAll()
            batches.removeAll()
            queuedUserItems.removeAll()
            awaitingResponse = false
            pendingPreloads.removeAll()
            openPreloads.removeAll()
            preloadedFrameID = nil
            if !keepingAudio {
                audioStreaming = false
                audioPreroll.removeAll()
                audioSender?.cancel()
                audioSender = nil
            }
            defer { receiveTask = nil }
            return receiveTask
        }
        reader?.cancel()
        transport.close()
    }

    func sendJSON(_ obj: [String: Any]) async throws {
        if let budget, !budget.allowsMore {
            throw ModelAdapterError.budgetExhausted(spentUSD: budget.spentUSD, capUSD: budget.capUSD)
        }
        guard let data = SafeJSON.data(obj, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else {
            throw ModelAdapterError.invalidPayload("WebSocket payload could not be serialized to JSON.")
        }
        try await transport.send(text: str)
    }

    func emit(_ update: CommandUpdate) {
        lock.withLock { onUpdate }?(update)
    }
}

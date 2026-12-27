import CoreGraphics
import Foundation

/// Drives Anthropic Messages, Google Gemini, OpenRouter, and local OpenAI-compatible servers
/// (Ollama, LM Studio, vLLM) over streaming HTTP/SSE using the same tool schema, live ink/widget
/// previews, spend tracking, and action coordinator as the default OpenAI WebSocket adapter.
public final class HTTPStreamingModelAdapter: LiveModelLifecycle, @unchecked Sendable {
    struct CompletedToolCall {
        let callID: String
        let tool: TerraToolName
        let rawArguments: String
        let parsedArguments: [String: Any]
        let thoughtSignature: String?
    }

    struct ToolOutputRecord {
        let callID: String
        let tool: TerraToolName
        let outputJSON: String
        var postActionJPEG: Data?
        var omittedImage = false
        let desktopContext: String?
    }

    typealias Batch = ToolCallBatch<ToolOutputRecord>

    enum HistoryTurn {
        case user(text: String, images: [Data], omitted: Bool = false)
        case assistant(text: String?, calls: [CompletedToolCall])
        case toolResults([ToolOutputRecord])
    }

    let lock = NSLock()
    public let configuration: ModelConfiguration
    public let dialect: HTTPProviderDialect
    public let allowHelpers: Bool
    public let instructions: String

    let runtimeAPIKey: String?
    private let transport: LiveHTTPStreamTransport
    private let usesCustomTransport: Bool
    /// Keeps recent screenshots in HTTP history while dropping older raw JPEGs to bound context & cost.
    public var maxRetainedImageTurns: Int = 3

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    public var onConnectionReset: (@Sendable (String) -> Void)?
    var onTextReply: (@Sendable (String, TurnContext) -> Void)?
    public var onTaskFinished: (@Sendable () -> Void)?
    public var onAuthRejected: (@Sendable () -> Void)?
    public var onDisconnected: (@Sendable () -> Void)?
    public var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)?
    public var onReplyLatency: (@Sendable (Double) -> Void)?
    public var onToolCallStarted: (@Sendable () -> Void)?
    public var onToolCallReady: (@Sendable (String) -> Void)?
    public var onOutputsSent: (@Sendable () -> Void)?
    public var budget: LiveBudget?

    private var nextResponseSeq: UInt64 = 1
    private var turnGeneration: UInt64 = 0
    private var history = HTTPConversation()
    private var activeTask: Task<Void, Never>?
    var activeResponseID: String?
    private var activeContext = TurnContext()
    private var lastSentContext = TurnContext()
    var awaitingResponse = false
    var stoppedByUser = false
    private var unsentNeedsRetry = false
    private var unsentWasToolOutputFollowUp = false
    var batches: [(responseID: String, batch: Batch)] = []
    private var queuedUserTurns: [(text: String, images: [Data])] = []
    var stream = ToolCallStream()

    public var isBusy: Bool {
        lock.withLock { !stoppedByUser && (activeResponseID != nil || awaitingResponse || !batches.isEmpty) }
    }

    public var hasUnsentTurn: Bool {
        lock.withLock { unsentNeedsRetry }
    }

    public init(
        configuration: ModelConfiguration,
        runtimeAPIKey: String? = nil,
        transport: LiveHTTPStreamTransport? = nil,
        instructions custom: String? = nil,
        allowHelpers: Bool = true
    ) {
        self.configuration = configuration
        self.dialect = HTTPProviderDialect.dialect(for: configuration.provider)
        self.allowHelpers = allowHelpers
        self.runtimeAPIKey = runtimeAPIKey
        self.instructions = custom ?? """
        You are Clanker, a macOS assistant. Use tools for actions. Never claim an action without a result.
        Answer questions briefly. After a successful action, if the request is fully satisfied, reply only OK.
        \(TerraToolCatalog.desktopInstructions(scripted: false))
        """
        self.transport = transport ?? URLSessionLiveHTTPStreamTransport()
        self.usesCustomTransport = transport != nil
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    public func warmUp() async {}

    // MARK: - Validation & Request Building

    public func validateRequestPreconditions() throws -> URL {
        if !usesCustomTransport {
            guard configuration.allowNetworkTransmission else {
                throw ModelAdapterError.networkTransmissionDisabled
            }
            if configuration.requiresAPIKey {
                guard let key = runtimeAPIKey, !key.isEmpty else {
                    throw ModelAdapterError.missingRuntimeAPIKey
                }
            }
        }
        guard !configuration.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelAdapterError.invalidEndpointURL("Missing model ID for \(configuration.provider.shortName)")
        }
        guard let url = HTTPProviderDialect.resolvedEndpointURL(for: configuration, dialect: dialect),
              url.scheme == "https" || url.scheme == "http"
        else {
            throw ModelAdapterError.invalidEndpointURL(configuration.endpointURL)
        }
        return url
    }

    public func buildHTTPRequest(url: URL) throws -> URLRequest {
        let body = buildRequestBody()
        guard let data = SafeJSON.data(body, options: [.sortedKeys]) else {
            throw ModelAdapterError.invalidPayload("HTTP request body could not be serialized to JSON.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        switch dialect {
        case .anthropicMessages:
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let key = runtimeAPIKey, !key.isEmpty {
                req.setValue(key, forHTTPHeaderField: "x-api-key")
            }
        case .geminiGenerateContent:
            if let key = runtimeAPIKey, !key.isEmpty {
                req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            }
        case .openAIChatCompletions:
            if let key = runtimeAPIKey, !key.isEmpty {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if configuration.provider == .openRouter {
                req.setValue("https://github.com/kaanarici/clanker", forHTTPHeaderField: "HTTP-Referer")
                req.setValue("Clanker", forHTTPHeaderField: "X-Title")
            }
        }
        return req
    }

    func buildRequestBody() -> [String: Any] {
        let turns = lock.withLock { history.snapshot(keepingImagesIn: maxRetainedImageTurns) }
        return HTTPRequestBody(configuration: configuration, instructions: instructions, allowHelpers: allowHelpers)
            .encode(turns)
    }

    // MARK: - LiveModelAdapter

    private static func formatUserTurn(
        instruction: String,
        observation: Observation?,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?
    ) -> (text: String, images: [Data]) {
        var text = instruction + deicticPromptSuffix(deicticCrop, observation: observation)
        if let ctx = observation?.desktopContext, !ctx.isEmpty {
            text += "\n" + ctx
        }
        var images: [Data] = []
        if let crop = deicticCrop?.cropJPEGData { images.append(crop) }
        if let jpeg = frame?.jpegData { images.append(jpeg) }
        return (text, images)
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
        let userTurn = Self.formatUserTurn(instruction: instruction, observation: observation, frame: frame, deicticCrop: deicticCrop)
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)

        enum Action { case queued, launch(Task<Void, Never>?, [CommandUpdate], UInt64) }
        let action: Action = lock.withLock {
            lastSentContext = ctx
            if !stoppedByUser, !batches.isEmpty {
                queuedUserTurns.append(userTurn)
                return .queued
            }
            let prevTask = activeTask
            activeTask = nil
            activeResponseID = nil
            turnGeneration &+= 1
            let gen = turnGeneration
            let cancelled = cancelOpenCallsLocked(responseID: nil)
            let preserveQueued = !stoppedByUser
            stoppedByUser = false
            batches.removeAll()
            let priorQueued = preserveQueued ? queuedUserTurns : []
            queuedUserTurns.removeAll()
            activeContext = ctx
            awaitingResponse = true
            for queued in priorQueued {
                history.append(.user(text: queued.text, images: queued.images))
            }
            history.append(.user(text: userTurn.text, images: userTurn.images))
            return .launch(prevTask, cancelled, gen)
        }

        switch action {
        case .queued:
            break
        case .launch(let prevTask, let cancelled, let gen):
            prevTask?.cancel()
            cancelled.forEach(emit)
            await startStreamingTurn(expectedGeneration: gen)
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
        let launchGen: UInt64? = lock.withLock {
            guard !stoppedByUser, let i = batches.firstIndex(where: { $0.batch.callIDs.contains(callID) }) else { return nil }
            guard let tool = batches[i].batch.tools[callID] else { return nil }
            batches[i].batch.outputs[callID] = ToolOutputRecord(
                callID: callID,
                tool: tool,
                outputJSON: outputJSON,
                postActionJPEG: postActionFrame?.jpegData,
                desktopContext: postActionFrame?.jpegData != nil ? observation.desktopContext : nil
            )
            lastSentContext = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            return flushReadyBatchLocked() ? turnGeneration : nil
        }
        if let launchGen {
            await startStreamingTurn(expectedGeneration: launchGen, isToolOutputFollowUp: true)
        }
    }

    public func forgetConversation() -> Bool {
        lock.withLock { defer { history.removeAll() }; return !history.isNew }
    }

    public func laterActions(after callID: String, all: Bool, timeoutMS: Int) async -> [String] {
        await Batch.laterActions(after: callID, all: all, timeoutMS: timeoutMS) { id in
            lock.withLock { batches.first(where: { $0.batch.callIDs.contains(id) })?.batch }
        }
    }

    public func answerPendingCalls(
        _ json: String,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        let launchGen: UInt64? = lock.withLock {
            guard !stoppedByUser else { return nil }
            lastSentContext = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            for i in batches.indices {
                for id in batches[i].batch.callIDs where batches[i].batch.outputs[id] == nil {
                    let tool = batches[i].batch.tools[id] ?? .click
                    batches[i].batch.outputs[id] = ToolOutputRecord(callID: id, tool: tool, outputJSON: json, postActionJPEG: nil, desktopContext: nil)
                }
            }
            return flushReadyBatchLocked() ? turnGeneration : nil
        }
        if let launchGen {
            await startStreamingTurn(expectedGeneration: launchGen, isToolOutputFollowUp: true)
        }
    }

    public func resendUnsent() async -> Bool {
        let pending: (followUp: Bool, gen: UInt64)? = lock.withLock {
            guard unsentNeedsRetry else { return nil }
            unsentNeedsRetry = false
            let followUp = unsentWasToolOutputFollowUp
            unsentWasToolOutputFollowUp = false
            awaitingResponse = true
            return (followUp, turnGeneration)
        }
        guard let pending else { return false }
        return await startStreamingTurn(expectedGeneration: pending.gen, isToolOutputFollowUp: pending.followUp)
    }

    public func reconnect(timeoutMS: Int = 5_000) async -> Bool {
        lock.withLock {
            turnGeneration &+= 1
            history.removeAll()
            batches.removeAll()
            queuedUserTurns.removeAll()
            stream.reset()
            activeResponseID = nil
            awaitingResponse = false
        }
        return (try? validateRequestPreconditions()) != nil
    }

    public func silenceImmediately() {
        let task = lock.withLock { silenceImmediatelyLocked() }
        task?.cancel()
    }

    private func silenceImmediatelyLocked() -> Task<Void, Never>? {
        turnGeneration &+= 1
        stoppedByUser = true
        awaitingResponse = false
        activeResponseID = nil
        // Only a completed assistant turn exists in history. A partially
        // streamed tool use must never acquire a standalone tool result.
        if let batch = batches.first?.batch, batch.finished {
            let results = batch.callIDs.compactMap { id -> ToolOutputRecord? in
                if let actual = batch.outputs[id] { return actual }
                guard let tool = batch.tools[id] else { return nil }
                return ToolOutputRecord(callID: id, tool: tool, outputJSON: #"{"ok":false,"stopped_by_user":true}"#,
                                        postActionJPEG: nil, desktopContext: nil)
            }
            history.append(.toolResults(results))
        }
        batches.removeAll()
        queuedUserTurns.removeAll()
        let t = activeTask
        activeTask = nil
        return t
    }

    public func cancelInFlight(steeringRevision: UInt64) async {
        let result: (Task<Void, Never>?, [CommandUpdate])? = lock.withLock {
            if steeringRevision > 0, lastSentContext.rev > steeringRevision { return nil }
            return (silenceImmediatelyLocked(), cancelOpenCallsLocked(responseID: nil))
        }
        guard let (task, cancelled) = result else { return }
        task?.cancel()
        cancelled.forEach(emit)
    }

    public func disconnect() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            turnGeneration &+= 1
            stoppedByUser = true
            awaitingResponse = false
            activeResponseID = nil
            stream.reset()
            batches.removeAll()
            queuedUserTurns.removeAll()
            history.removeAll()
            let t = activeTask
            activeTask = nil
            return t
        }
        task?.cancel()
    }

    // MARK: - Streaming Execution

    private func flushReadyBatchLocked() -> Bool {
        guard let first = batches.first, first.batch.isReady else { return false }
        batches.removeFirst()
        let records = first.batch.callIDs.compactMap { first.batch.outputs[$0] }
        if !records.isEmpty {
            history.append(.toolResults(records))
        }
        for queued in queuedUserTurns {
            history.append(.user(text: queued.text, images: queued.images))
        }
        queuedUserTurns.removeAll()
        activeContext = lastSentContext
        awaitingResponse = true
        return true
    }

    @discardableResult
    private func startStreamingTurn(expectedGeneration: UInt64, isToolOutputFollowUp: Bool = false) async -> Bool {
        if let budget, !budget.allowsMore {
            lock.withLock {
                guard turnGeneration == expectedGeneration else { return }
                unsentNeedsRetry = true
                unsentWasToolOutputFollowUp = isToolOutputFollowUp
                awaitingResponse = false
            }
            return false
        }
        let url: URL
        let request: URLRequest
        do {
            url = try validateRequestPreconditions()
            request = try buildHTTPRequest(url: url)
        } catch ModelAdapterError.missingRuntimeAPIKey {
            let current = lock.withLock { () -> Bool in
                guard turnGeneration == expectedGeneration else { return false }
                awaitingResponse = false
                return true
            }
            if current { onAuthRejected?() }
            return false
        } catch {
            let current = lock.withLock { () -> Bool in
                guard turnGeneration == expectedGeneration else { return false }
                awaitingResponse = false
                return true
            }
            if current {
                let clean = SecretScrubber.scrub(error.localizedDescription, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                onServerError?("invalid_request", clean)
            }
            return false
        }

        let responseID = lock.withLock { () -> String? in
            guard !stoppedByUser, turnGeneration == expectedGeneration else {
                if turnGeneration == expectedGeneration { awaitingResponse = false }
                return nil
            }
            let id = "http_resp_\(nextResponseSeq)"
            nextResponseSeq += 1
            activeResponseID = id
            activeContext = lastSentContext
            unsentNeedsRetry = false
            unsentWasToolOutputFollowUp = false
            return id
        }
        guard let responseID else { return false }
        if isToolOutputFollowUp { onOutputsSent?() }
        let sentNS = LiveClock.monotonicNanoseconds()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runHTTPStream(request: request, responseID: responseID, sentNS: sentNS)
        }
        return lock.withLock {
            if activeResponseID == responseID && turnGeneration == expectedGeneration {
                activeTask = task
                return true
            }
            task.cancel()
            return false
        }
    }

    private func runHTTPStream(request: URLRequest, responseID: String, sentNS: UInt64) async {
        do {
            let response = try await transport.stream(request: request)
            if response.statusCode == 401 || response.statusCode == 403 {
                guard clearActiveResponse(responseID) else { return }
                onAuthRejected?()
                return
            }
            if !(200...299).contains(response.statusCode) {
                var bodyLines: [String] = []
                for try await line in response.lines { bodyLines.append(line) }
                guard clearActiveResponse(responseID) else { return }
                let rawBody = bodyLines.joined(separator: "\n")
                let (code, msg) = Self.extractHTTPError(statusCode: response.statusCode, body: rawBody)
                let clean = SecretScrubber.scrub(msg, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                LiveCompanionController.log("model http_\(response.statusCode): \(code)")
                onServerError?(code, clean)
                return
            }

            switch dialect {
            case .anthropicMessages:
                try await consumeAnthropicStream(response.lines, responseID: responseID, sentNS: sentNS)
            case .geminiGenerateContent:
                try await consumeGeminiStream(response.lines, responseID: responseID, sentNS: sentNS)
            case .openAIChatCompletions:
                try await consumeOpenAIChatStream(response.lines, responseID: responseID, sentNS: sentNS)
            }
        } catch is CancellationError {
            clearActiveResponse(responseID)
        } catch {
            guard clearActiveResponse(responseID) else { return }
            let isStopped = lock.withLock { stoppedByUser }
            if !isStopped {
                let clean = SecretScrubber.scrub(error.localizedDescription, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                LiveCompanionController.log("model transport_error")
                onServerError?("service_unavailable", clean)
            }
        }
    }

    /// A cancelled request can still deliver its final callback after the next turn starts.
    @discardableResult
    func clearActiveResponse(_ responseID: String) -> Bool {
        let cancelled = lock.withLock { () -> [CommandUpdate]? in
            guard activeResponseID == responseID else { return nil }
            activeResponseID = nil
            awaitingResponse = false
            batches.removeAll { $0.responseID == responseID }
            return cancelOpenCallsLocked(responseID: responseID)
        }
        guard let cancelled else { return false }
        cancelled.forEach(emit)
        return !Task.isCancelled
    }

    func completeResponse(responseID: String, assistantText: String, completedCalls: [CompletedToolCall]) async {
        enum NextStep { case ignore, unusable, done(TurnContext, silent: Bool), sendQueuedTurns(TurnContext, silent: Bool, gen: UInt64), sendOutputs(gen: UInt64), waitForOutputs }
        let (cancelled, next): ([CommandUpdate], NextStep) = lock.withLock {
            guard !Task.isCancelled, !stoppedByUser, activeResponseID == responseID else { return ([], .ignore) }
            let leftover = cancelOpenCallsLocked(responseID: responseID)
            activeResponseID = nil
            awaitingResponse = false
            guard !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !completedCalls.isEmpty else {
                return (leftover, .unusable)
            }
            let silent = history.endsInToolResults && assistantText.trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
            history.append(.assistant(text: assistantText.isEmpty ? nil : assistantText, calls: completedCalls))
            guard !completedCalls.isEmpty else {
                if !queuedUserTurns.isEmpty {
                    let replyContext = activeContext
                    for turn in queuedUserTurns { history.append(.user(text: turn.text, images: turn.images)) }
                    queuedUserTurns.removeAll()
                    activeContext = lastSentContext
                    awaitingResponse = true
                    return (leftover, .sendQueuedTurns(replyContext, silent: silent, gen: turnGeneration))
                }
                return (leftover, .done(activeContext, silent: silent))
            }
            if let i = batches.firstIndex(where: { $0.responseID == responseID }) {
                batches[i].batch.finished = true
            }
            if !stoppedByUser && flushReadyBatchLocked() {
                return (leftover, .sendOutputs(gen: turnGeneration))
            }
            return (leftover, .waitForOutputs)
        }
        cancelled.forEach(emit)
        switch next {
        case .ignore: return
        case .unusable:
            onServerError?("unusable_response", "No text or supported tool call was returned.")
        case .done(let context, let silent):
            let reply = SecretScrubber.scrub(assistantText, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
            if !silent { onTextReply?(reply, context) }
            LiveCompanionController.log("turn ended: no more actions")
            onTaskFinished?()
        case .sendQueuedTurns(let context, let silent, let gen):
            let reply = SecretScrubber.scrub(assistantText, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
            if !silent { onTextReply?(reply, context) }
            await startStreamingTurn(expectedGeneration: gen, isToolOutputFollowUp: false)
        case .sendOutputs(let gen):
            await startStreamingTurn(expectedGeneration: gen, isToolOutputFollowUp: true)
        case .waitForOutputs:
            break
        }
    }

    // MARK: - Shared Tool Call Streaming & Decoding

    func beginCall(itemID: String, callID: String, tool: TerraToolName, responseID: String) -> [CommandUpdate] {
        let (updates, startedCB): ([CommandUpdate], (@Sendable () -> Void)?) = lock.withLock {
            guard !stoppedByUser, activeResponseID == responseID else { return ([], nil) }
            let begun = stream.begin(itemID: itemID, callID: callID, tool: tool, responseID: responseID, context: activeContext)
            return (begun, onToolCallStarted)
        }
        startedCB?()
        return updates
    }

    func ingestDelta(itemID: String, delta: String) -> [CommandUpdate] {
        lock.withLock { stream.ingest(itemID: itemID, delta: delta) }
    }

    func finishCall(
        itemID: String,
        callID: String,
        tool: TerraToolName,
        arguments: String,
        thoughtSignature: String? = nil
    ) -> ([CommandUpdate], CompletedToolCall?) {
        let (updates, completed, readyTool, readyCB): (
            [CommandUpdate], CompletedToolCall?, String?, (@Sendable (String) -> Void)?
        ) = lock.withLock {
            guard let call = stream.take(itemID), !stoppedByUser, activeResponseID == call.responseID else {
                return ([], nil, nil, nil)
            }
            let toolName = call.tool.rawValue
            let ready = onToolCallReady
            guard let args = SafeJSON.object(Data(arguments.utf8)) else {
                return ([stream.update(call, .cancelled)], nil, toolName, ready)
            }

            if let i = batches.firstIndex(where: { $0.responseID == call.responseID }) {
                batches[i].batch.callIDs.append(call.callID)
                batches[i].batch.tools[call.callID] = call.tool
            } else {
                batches.append((call.responseID, Batch(callIDs: [call.callID], tools: [call.callID: call.tool])))
            }

            let completed = CompletedToolCall(
                callID: callID,
                tool: tool,
                rawArguments: arguments,
                parsedArguments: args,
                thoughtSignature: thoughtSignature
            )
            return (stream.finish(call, args: args), completed, toolName, ready)
        }
        if let readyTool { readyCB?(readyTool) }
        return (updates, completed)
    }

    private func cancelOpenCallsLocked(responseID: String?) -> [CommandUpdate] {
        stream.cancel(responseID: responseID)
    }

    func emit(_ update: CommandUpdate) {
        lock.withLock { onUpdate }?(update)
    }

}

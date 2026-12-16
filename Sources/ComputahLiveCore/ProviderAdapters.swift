import CoreGraphics
import Foundation

/// Drives Anthropic Messages, Google Gemini, OpenRouter, and local OpenAI-compatible servers
/// (Ollama, LM Studio, vLLM) over streaming HTTP/SSE using the same tool schema, live ink/widget
/// previews, spend tracking, and action coordinator as the default OpenAI WebSocket adapter.
public final class HTTPStreamingModelAdapter: LiveModelLifecycle, @unchecked Sendable {
    struct TurnContext {
        var rev: UInt64 = 0
        var dispGen: UInt64 = 0
        var ns: UInt64 = 1
        var obs: Observation?
    }

    struct OpenCall {
        let callID: String
        let tool: TerraToolName
        let responseID: String
        let ctx: TurnContext
        var kind: CommandKind
        var args = ""
        var emittedPoints = 0
        var emittedText = 0
        var emittedStrokes = 0
    }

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

    struct Batch {
        var callIDs: [String] = []
        var tools: [String: TerraToolName] = [:]
        var outputs: [String: ToolOutputRecord] = [:]
        var finished = false
    }

    enum HistoryTurn {
        case user(text: String, images: [Data], omitted: Bool = false)
        case assistant(text: String?, calls: [CompletedToolCall])
        case toolResults([ToolOutputRecord])
    }

    private let lock = NSLock()
    public let configuration: ModelConfiguration
    public let dialect: HTTPProviderDialect
    public let allowHelpers: Bool
    public let instructions: String
    public private(set) var connectionHealth: ConnectionHealth = .normal

    private let runtimeAPIKey: String?
    private let transport: LiveHTTPStreamTransport
    private let usesCustomTransport: Bool
    /// Keeps recent screenshots in HTTP history while dropping older raw JPEGs to bound context & cost.
    public var maxRetainedImageTurns: Int = 3

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    public var onConnectionReset: (@Sendable (String) -> Void)?
    public var onTaskFinished: (@Sendable () -> Void)?
    public var onAuthRejected: (@Sendable () -> Void)?
    public var onDisconnected: (@Sendable () -> Void)?
    public var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)?
    public var onReplyLatency: (@Sendable (Double) -> Void)?
    public var onToolCallStarted: (@Sendable () -> Void)?
    public var onToolCallReady: (@Sendable (String) -> Void)?
    public var onOutputsSent: (@Sendable () -> Void)?
    public var budget: LiveBudget?

    private var nextSeq: UInt64 = 1
    private var nextResponseSeq: UInt64 = 1
    private var history = HTTPConversation()
    private var activeTask: Task<Void, Never>?
    private var activeResponseID: String?
    private var activeContext = TurnContext()
    private var lastSentContext = TurnContext()
    private var awaitingResponse = false
    private var stoppedByUser = false
    private var unsentNeedsRetry = false
    private var batches: [(responseID: String, batch: Batch)] = []
    private var queuedUserTurns: [(text: String, images: [Data])] = []
    private var unansweredCalls: [String: TerraToolName] = [:]
    private var openCalls: [String: OpenCall] = [:]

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
        self.instructions = custom ?? OpenAIResponsesWebSocketAdapter.instructions
        self.transport = transport ?? URLSessionLiveHTTPStreamTransport()
        self.usesCustomTransport = transport != nil
    }

    public var capabilityReport: ProviderCapabilityReport {
        ProviderCapabilityReport(
            provider: configuration.provider,
            modelID: configuration.modelID,
            supportsLowReasoningEffort: false,
            supportsFastServiceTier: false,
            supportsPersistentWebSocket: false,
            supportsMidTurnSteer: false,
            supportsStreamedToolArguments: dialect != .geminiGenerateContent,
            supportsSpeechOutput: false,
            summary: configuration.provider.capabilityDisclosure
        )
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
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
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
                req.setValue("https://github.com/kaanarici/computah-live", forHTTPHeaderField: "HTTP-Referer")
                req.setValue("Computah Live", forHTTPHeaderField: "X-Title")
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
        var text = instruction
        if let d = deicticCrop {
            text += String(format: "\n(\"%@\" points at x=%.3f y=%.3f; the crop shows that spot.)", d.phrase, d.normalizedPoint.x, d.normalizedPoint.y)
        }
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

        enum Action { case queued, launch(Task<Void, Never>?, [CommandUpdate]) }
        let action: Action = lock.withLock {
            lastSentContext = ctx
            if !stoppedByUser, !batches.isEmpty {
                queuedUserTurns.append(userTurn)
                return .queued
            }
            let prevTask = activeTask
            activeTask = nil
            activeResponseID = nil
            let cancelled = cancelOpenCallsLocked(responseID: nil)
            if !unansweredCalls.isEmpty {
                let reason = stoppedByUser ? "{\"ok\":false,\"stopped_by_user\":true}" : "{\"ok\":false,\"interrupted\":true}"
                let synthetic = unansweredCalls.keys.sorted().compactMap { id -> ToolOutputRecord? in
                    guard let tool = unansweredCalls[id] else { return nil }
                    return ToolOutputRecord(callID: id, tool: tool, outputJSON: reason, postActionJPEG: nil, desktopContext: nil)
                }
                if !synthetic.isEmpty {
                    history.append(.toolResults(synthetic))
                }
                unansweredCalls.removeAll()
            }
            stoppedByUser = false
            batches.removeAll()
            queuedUserTurns.removeAll()
            activeContext = ctx
            awaitingResponse = true
            history.append(.user(text: userTurn.text, images: userTurn.images))
            return .launch(prevTask, cancelled)
        }

        switch action {
        case .queued:
            break
        case .launch(let prevTask, let cancelled):
            prevTask?.cancel()
            cancelled.forEach(emit)
            await startStreamingTurn()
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
        let shouldSend: Bool = lock.withLock {
            guard !stoppedByUser, let i = batches.firstIndex(where: { $0.batch.callIDs.contains(callID) }) else { return false }
            let tool = batches[i].batch.tools[callID] ?? unansweredCalls[callID] ?? .click
            batches[i].batch.outputs[callID] = ToolOutputRecord(
                callID: callID,
                tool: tool,
                outputJSON: outputJSON,
                postActionJPEG: postActionFrame?.jpegData,
                desktopContext: postActionFrame?.jpegData != nil ? observation.desktopContext : nil
            )
            lastSentContext = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            return flushReadyBatchLocked()
        }
        if shouldSend {
            await startStreamingTurn(isToolOutputFollowUp: true)
        }
    }

    public func laterActions(after callID: String, timeoutMS: Int = 2_000) async -> [String] {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(timeoutMS) * 1_000_000
        while true {
            let found: [String]?? = lock.withLock {
                guard let b = batches.first(where: { $0.batch.callIDs.contains(callID) })?.batch else { return .some(nil) }
                guard b.finished else { return nil }
                let after = b.callIDs.drop(while: { $0 != callID }).dropFirst()
                return .some(after.filter { b.tools[$0].map(OpenAIResponsesWebSocketAdapter.screenshotTools.contains) ?? false })
            }
            if let found { return found ?? [] }
            guard LiveClock.monotonicNanoseconds() < deadline else { return [] }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    public func answerPendingCalls(
        _ json: String,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        let shouldSend: Bool = lock.withLock {
            guard !stoppedByUser else { return false }
            lastSentContext = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            for i in batches.indices {
                for id in batches[i].batch.callIDs where batches[i].batch.outputs[id] == nil {
                    let tool = batches[i].batch.tools[id] ?? .click
                    batches[i].batch.outputs[id] = ToolOutputRecord(callID: id, tool: tool, outputJSON: json, postActionJPEG: nil, desktopContext: nil)
                }
            }
            return flushReadyBatchLocked()
        }
        if shouldSend {
            await startStreamingTurn(isToolOutputFollowUp: true)
        }
    }

    public func resendUnsent() async -> Bool {
        let shouldRetry = lock.withLock { () -> Bool in
            guard unsentNeedsRetry else { return false }
            unsentNeedsRetry = false
            awaitingResponse = true
            return true
        }
        guard shouldRetry else { return false }
        await startStreamingTurn()
        return !lock.withLock { unsentNeedsRetry }
    }

    public func reconnect(timeoutMS: Int = 5_000) async -> Bool {
        lock.withLock {
            history.removeAll()
            batches.removeAll()
            queuedUserTurns.removeAll()
            unansweredCalls.removeAll()
            openCalls.removeAll()
            activeResponseID = nil
            awaitingResponse = false
            connectionHealth = .normal
        }
        return (try? validateRequestPreconditions()) != nil
    }

    public func silenceImmediately() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            stoppedByUser = true
            awaitingResponse = false
            activeResponseID = nil
            batches.removeAll()
            queuedUserTurns.removeAll()
            let t = activeTask
            activeTask = nil
            return t
        }
        task?.cancel()
    }

    public func cancelInFlight(steeringRevision: UInt64) async {
        silenceImmediately()
        let cancelled = lock.withLock { cancelOpenCallsLocked(responseID: nil) }
        cancelled.forEach(emit)
    }

    public func disconnect() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            stoppedByUser = true
            awaitingResponse = false
            activeResponseID = nil
            openCalls.removeAll()
            batches.removeAll()
            queuedUserTurns.removeAll()
            unansweredCalls.removeAll()
            history.removeAll()
            let t = activeTask
            activeTask = nil
            return t
        }
        task?.cancel()
    }

    // MARK: - Streaming Execution

    private func flushReadyBatchLocked() -> Bool {
        guard let first = batches.first, first.batch.finished,
              first.batch.callIDs.allSatisfy({ first.batch.outputs[$0] != nil })
        else { return false }
        batches.removeFirst()
        let records = first.batch.callIDs.compactMap { first.batch.outputs[$0] }
        for id in first.batch.callIDs { unansweredCalls.removeValue(forKey: id) }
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

    private func startStreamingTurn(isToolOutputFollowUp: Bool = false) async {
        if let budget, !budget.allowsMore {
            lock.withLock {
                unsentNeedsRetry = true
                awaitingResponse = false
            }
            return
        }
        let url: URL
        let request: URLRequest
        do {
            url = try validateRequestPreconditions()
            request = try buildHTTPRequest(url: url)
        } catch ModelAdapterError.missingRuntimeAPIKey {
            lock.withLock { awaitingResponse = false }
            onAuthRejected?()
            return
        } catch {
            lock.withLock { awaitingResponse = false }
            let clean = SecretScrubber.scrub(error.localizedDescription, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
            onServerError?("invalid_request", clean)
            return
        }

        if isToolOutputFollowUp { onOutputsSent?() }
        let responseID = lock.withLock { () -> String in
            let id = "http_resp_\(nextResponseSeq)"
            nextResponseSeq += 1
            activeResponseID = id
            activeContext = lastSentContext
            unsentNeedsRetry = false
            return id
        }
        let sentNS = LiveClock.monotonicNanoseconds()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runHTTPStream(request: request, responseID: responseID, sentNS: sentNS)
        }
        lock.withLock {
            if activeResponseID == responseID { activeTask = task } else { task.cancel() }
        }
    }

    private func runHTTPStream(request: URLRequest, responseID: String, sentNS: UInt64) async {
        do {
            let response = try await transport.stream(request: request)
            if response.statusCode == 401 || response.statusCode == 403 {
                var bodyLines: [String] = []
                for try await line in response.lines { bodyLines.append(line) }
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
    private func clearActiveResponse(_ responseID: String) -> Bool {
        let cancelled = lock.withLock { () -> [CommandUpdate]? in
            guard activeResponseID == responseID else { return nil }
            activeResponseID = nil
            awaitingResponse = false
            return cancelOpenCallsLocked(responseID: responseID)
        }
        guard let cancelled else { return false }
        cancelled.forEach(emit)
        return !Task.isCancelled
    }

    // MARK: - Anthropic Stream Parser

    private func consumeAnthropicStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
        var assistantText = ""
        var completedCalls: [CompletedToolCall] = []
        var blockCalls: [Int: (itemID: String, callID: String, tool: TerraToolName, args: String)] = [:]
        var inputTokens = 0, cachedRead = 0, cacheWrite = 0, outputTokens = 0
        var firstOutputLogged = false
        var rawLines: [String] = []
        var sawSSE = false

        func markFirstOutput() {
            guard !firstOutputLogged else { return }
            firstOutputLogged = true
            onReplyLatency?(Double(LiveClock.monotonicNanoseconds() - sentNS) / 1e6)
        }

        for try await line in lines {
            if Task.isCancelled || lock.withLock({ stoppedByUser || activeResponseID != responseID }) { return }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard trimmed.hasPrefix("data:") else {
                if !trimmed.hasPrefix("event:") && !trimmed.hasPrefix(":") { rawLines.append(trimmed) }
                continue
            }
            sawSSE = true
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { continue }

            switch type {
            case "message_start":
                if let msg = obj["message"] as? [String: Any], let usage = msg["usage"] as? [String: Any] {
                    inputTokens = (usage["input_tokens"] as? Int) ?? inputTokens
                    cachedRead = (usage["cache_read_input_tokens"] as? Int) ?? cachedRead
                    cacheWrite = (usage["cache_creation_input_tokens"] as? Int) ?? cacheWrite
                }

            case "content_block_start":
                guard let index = obj["index"] as? Int, let block = obj["content_block"] as? [String: Any] else { continue }
                if (block["type"] as? String) == "tool_use",
                   let name = block["name"] as? String,
                   let tool = TerraToolName(rawValue: name) {
                    markFirstOutput()
                    let callID = (block["id"] as? String) ?? "ant_\(responseID)_\(index)"
                    let itemID = "\(responseID)_\(index)"
                    blockCalls[index] = (itemID: itemID, callID: callID, tool: tool, args: "")
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                }

            case "content_block_delta":
                guard let index = obj["index"] as? Int, let delta = obj["delta"] as? [String: Any] else { continue }
                switch delta["type"] as? String {
                case "text_delta":
                    if let text = delta["text"] as? String {
                        markFirstOutput()
                        assistantText += text
                    }
                case "input_json_delta":
                    if let partial = delta["partial_json"] as? String, var entry = blockCalls[index] {
                        entry.args += partial
                        blockCalls[index] = entry
                        ingestDelta(itemID: entry.itemID, delta: partial).forEach(emit)
                    }
                default:
                    break
                }

            case "content_block_stop":
                guard let index = obj["index"] as? Int, let entry = blockCalls.removeValue(forKey: index) else { continue }
                let rawArgs = entry.args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : entry.args
                let (updates, completed) = finishCall(itemID: entry.itemID, callID: entry.callID, tool: entry.tool, arguments: rawArgs)
                updates.forEach(emit)
                if let completed { completedCalls.append(completed) }

            case "message_delta":
                if let usage = obj["usage"] as? [String: Any] {
                    outputTokens = (usage["output_tokens"] as? Int) ?? outputTokens
                }

            case "error":
                let err = obj["error"] as? [String: Any]
                let errType = (err?["type"] as? String) ?? "server_error"
                let errMsg = SecretScrubber.scrub((err?["message"] as? String) ?? "", knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                guard clearActiveResponse(responseID) else { return }
                if errType == "authentication_error" { onAuthRejected?() }
                else { onServerError?(errType, errMsg) }
                return

            default:
                break
            }
        }

        // Non-streaming JSON fallback
        if !sawSSE, !rawLines.isEmpty,
           let data = rawLines.joined(separator: "\n").data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            markFirstOutput()
            if let usage = obj["usage"] as? [String: Any] {
                inputTokens = (usage["input_tokens"] as? Int) ?? 0
                cachedRead = (usage["cache_read_input_tokens"] as? Int) ?? 0
                cacheWrite = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                outputTokens = (usage["output_tokens"] as? Int) ?? 0
            }
            for (idx, block) in ((obj["content"] as? [[String: Any]]) ?? []).enumerated() {
                if (block["type"] as? String) == "text", let text = block["text"] as? String {
                    assistantText += text
                } else if (block["type"] as? String) == "tool_use",
                          let name = block["name"] as? String,
                          let tool = TerraToolName(rawValue: name) {
                    let callID = (block["id"] as? String) ?? "ant_\(responseID)_\(idx)"
                    let itemID = "\(responseID)_\(idx)"
                    let inputDict = (block["input"] as? [String: Any]) ?? [:]
                    let rawArgs = (try? JSONSerialization.data(withJSONObject: inputDict)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                    let (updates, completed) = finishCall(itemID: itemID, callID: callID, tool: tool, arguments: rawArgs)
                    updates.forEach(emit)
                    if let completed { completedCalls.append(completed) }
                }
            }
        }

        let totalInput = inputTokens + cachedRead + cacheWrite
        if totalInput > 0 || outputTokens > 0 {
            budget?.record(
                usage: [
                    "input_tokens": totalInput,
                    "output_tokens": outputTokens,
                    "input_tokens_details": ["cached_tokens": cachedRead, "cache_write_tokens": cacheWrite]
                ],
                model: configuration.modelID,
                tier: configuration.speedTier,
                isLocal: configuration.isLocalEndpoint
            )
        }
        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    // MARK: - Gemini Stream Parser

    private func consumeGeminiStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
        var assistantText = ""
        var completedCalls: [CompletedToolCall] = []
        var promptTokens = 0, cachedTokens = 0, outputTokens = 0
        var firstOutputLogged = false
        var callCounter = 0
        var rawLines: [String] = []
        var sawSSE = false

        func markFirstOutput() {
            guard !firstOutputLogged else { return }
            firstOutputLogged = true
            onReplyLatency?(Double(LiveClock.monotonicNanoseconds() - sentNS) / 1e6)
        }

        func ingestGeminiObject(_ obj: [String: Any]) {
            if let usage = obj["usageMetadata"] as? [String: Any] {
                promptTokens = (usage["promptTokenCount"] as? Int) ?? promptTokens
                cachedTokens = (usage["cachedContentTokenCount"] as? Int) ?? cachedTokens
                outputTokens = (usage["candidatesTokenCount"] as? Int) ?? outputTokens
            }
            guard let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]]
            else { return }
            for part in parts {
                if let text = part["text"] as? String, !text.isEmpty {
                    markFirstOutput()
                    assistantText += text
                }
                if let fc = part["functionCall"] as? [String: Any],
                   let name = fc["name"] as? String,
                   let tool = TerraToolName(rawValue: name) {
                    markFirstOutput()
                    callCounter += 1
                    let callID = (fc["id"] as? String) ?? "gem_\(responseID)_\(callCounter)"
                    let itemID = "\(responseID)_\(callCounter)"
                    let argsDict = (fc["args"] as? [String: Any]) ?? [:]
                    let rawArgs = (try? JSONSerialization.data(withJSONObject: argsDict)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    let thoughtSig = part["thoughtSignature"] as? String
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                    let (updates, completed) = finishCall(itemID: itemID, callID: callID, tool: tool, arguments: rawArgs, thoughtSignature: thoughtSig)
                    updates.forEach(emit)
                    if let completed { completedCalls.append(completed) }
                }
            }
        }

        for try await line in lines {
            if Task.isCancelled || lock.withLock({ stoppedByUser || activeResponseID != responseID }) { return }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard trimmed.hasPrefix("data:") else {
                if !trimmed.hasPrefix(":") { rawLines.append(trimmed) }
                continue
            }
            sawSSE = true
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            ingestGeminiObject(obj)
        }

        if !sawSSE, !rawLines.isEmpty, let data = rawLines.joined(separator: "\n").data(using: .utf8) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                ingestGeminiObject(obj)
            } else if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for obj in arr { ingestGeminiObject(obj) }
            }
        }

        if promptTokens > 0 || outputTokens > 0 {
            budget?.record(
                usage: [
                    "input_tokens": promptTokens,
                    "output_tokens": outputTokens,
                    "input_tokens_details": ["cached_tokens": cachedTokens]
                ],
                model: configuration.modelID,
                tier: configuration.speedTier,
                isLocal: configuration.isLocalEndpoint
            )
        }
        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    // MARK: - OpenAI-Compatible Chat Completions Stream Parser (OpenRouter, Ollama, LM Studio, vLLM)

    private func consumeOpenAIChatStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
        struct PendingChatCall {
            var itemID: String
            var callID: String
            var name: String
            var tool: TerraToolName?
            var args: String
            var began: Bool
        }

        var assistantText = ""
        var pendingByIndex: [Int: PendingChatCall] = [:]
        var indexOrder: [Int] = []
        var promptTokens = 0, cachedTokens = 0, completionTokens = 0
        var firstOutputLogged = false
        var rawLines: [String] = []
        var sawSSE = false

        func markFirstOutput() {
            guard !firstOutputLogged else { return }
            firstOutputLogged = true
            onReplyLatency?(Double(LiveClock.monotonicNanoseconds() - sentNS) / 1e6)
        }

        for try await line in lines {
            if Task.isCancelled || lock.withLock({ stoppedByUser || activeResponseID != responseID }) { return }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard trimmed.hasPrefix("data:") else {
                if !trimmed.hasPrefix(":") { rawLines.append(trimmed) }
                continue
            }
            sawSSE = true
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            if let err = obj["error"] as? [String: Any] {
                let code = (err["code"] as? String) ?? "server_error"
                let msg = SecretScrubber.scrub((err["message"] as? String) ?? "", knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                guard clearActiveResponse(responseID) else { return }
                if code == "invalid_api_key" { onAuthRejected?() } else { onServerError?(code, msg) }
                return
            }

            if let usage = obj["usage"] as? [String: Any] {
                promptTokens = (usage["prompt_tokens"] as? Int) ?? promptTokens
                completionTokens = (usage["completion_tokens"] as? Int) ?? completionTokens
                let details = usage["prompt_tokens_details"] as? [String: Any]
                cachedTokens = (details?["cached_tokens"] as? Int) ?? cachedTokens
            }

            guard let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any]
            else { continue }

            if let content = delta["content"] as? String, !content.isEmpty {
                markFirstOutput()
                assistantText += content
            }

            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let idx = (tc["index"] as? Int) ?? 0
                    if pendingByIndex[idx] == nil {
                        indexOrder.append(idx)
                        pendingByIndex[idx] = PendingChatCall(
                            itemID: "\(responseID)_\(idx)",
                            callID: (tc["id"] as? String) ?? "call_\(responseID)_\(idx)",
                            name: "",
                            tool: nil,
                            args: "",
                            began: false
                        )
                    }
                    guard var entry = pendingByIndex[idx] else { continue }
                    if let id = tc["id"] as? String, !id.isEmpty { entry.callID = id }
                    if let fn = tc["function"] as? [String: Any] {
                        if let nameChunk = fn["name"] as? String, !nameChunk.isEmpty {
                            entry.name += nameChunk
                        }
                        if !entry.began, let tool = TerraToolName(rawValue: entry.name) {
                            markFirstOutput()
                            entry.tool = tool
                            entry.began = true
                            beginCall(itemID: entry.itemID, callID: entry.callID, tool: tool, responseID: responseID).forEach(emit)
                        }
                        if let argChunk = fn["arguments"] as? String, !argChunk.isEmpty {
                            entry.args += argChunk
                            if entry.began {
                                ingestDelta(itemID: entry.itemID, delta: argChunk).forEach(emit)
                            }
                        }
                    }
                    pendingByIndex[idx] = entry
                }
            }
        }

        // Non-streaming JSON fallback (for servers that ignore `stream: true`)
        if !sawSSE, !rawLines.isEmpty,
           let data = rawLines.joined(separator: "\n").data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            markFirstOutput()
            if let usage = obj["usage"] as? [String: Any] {
                promptTokens = (usage["prompt_tokens"] as? Int) ?? 0
                completionTokens = (usage["completion_tokens"] as? Int) ?? 0
                let details = usage["prompt_tokens_details"] as? [String: Any]
                cachedTokens = (details?["cached_tokens"] as? Int) ?? 0
            }
            if let choices = obj["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any] {
                if let content = message["content"] as? String { assistantText += content }
                for (idx, tc) in ((message["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
                    guard let fn = tc["function"] as? [String: Any],
                          let name = fn["name"] as? String,
                          let tool = TerraToolName(rawValue: name)
                    else { continue }
                    let callID = (tc["id"] as? String) ?? "call_\(responseID)_\(idx)"
                    let itemID = "\(responseID)_\(idx)"
                    let args: String
                    if let s = fn["arguments"] as? String { args = s }
                    else if let d = fn["arguments"] as? [String: Any],
                            let jd = try? JSONSerialization.data(withJSONObject: d),
                            let js = String(data: jd, encoding: .utf8) { args = js }
                    else { args = "{}" }
                    indexOrder.append(idx)
                    pendingByIndex[idx] = PendingChatCall(itemID: itemID, callID: callID, name: name, tool: tool, args: args, began: true)
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                }
            }
        }

        var completedCalls: [CompletedToolCall] = []
        for idx in indexOrder {
            guard let entry = pendingByIndex[idx], let tool = entry.tool ?? TerraToolName(rawValue: entry.name) else { continue }
            if !entry.began {
                beginCall(itemID: entry.itemID, callID: entry.callID, tool: tool, responseID: responseID).forEach(emit)
            }
            let rawArgs = entry.args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : entry.args
            let (updates, completed) = finishCall(itemID: entry.itemID, callID: entry.callID, tool: tool, arguments: rawArgs)
            updates.forEach(emit)
            if let completed { completedCalls.append(completed) }
        }

        if promptTokens > 0 || completionTokens > 0 {
            budget?.record(
                usage: [
                    "input_tokens": promptTokens,
                    "output_tokens": completionTokens,
                    "input_tokens_details": ["cached_tokens": cachedTokens]
                ],
                model: configuration.modelID,
                tier: configuration.speedTier,
                isLocal: configuration.isLocalEndpoint
            )
        }
        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    private func completeResponse(responseID: String, assistantText: String, completedCalls: [CompletedToolCall]) async {
        enum NextStep { case ignore, unusable, done, sendOutputs, waitForOutputs }
        let (cancelled, next): ([CommandUpdate], NextStep) = lock.withLock {
            guard !Task.isCancelled, !stoppedByUser, activeResponseID == responseID else { return ([], .ignore) }
            let leftover = cancelOpenCallsLocked(responseID: responseID)
            activeResponseID = nil
            awaitingResponse = false
            guard !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !completedCalls.isEmpty else {
                return (leftover, .unusable)
            }
            history.append(.assistant(text: assistantText.isEmpty ? nil : assistantText, calls: completedCalls))
            guard !completedCalls.isEmpty else {
                return (leftover, .done)
            }
            if let i = batches.firstIndex(where: { $0.responseID == responseID }) {
                batches[i].batch.finished = true
            }
            if !stoppedByUser && flushReadyBatchLocked() {
                return (leftover, .sendOutputs)
            }
            return (leftover, .waitForOutputs)
        }
        cancelled.forEach(emit)
        switch next {
        case .ignore: return
        case .unusable:
            onServerError?("unusable_response", "No text or supported tool call was returned.")
        case .done:
            LiveCompanionController.log("turn ended: no more actions")
            onTaskFinished?()
        case .sendOutputs:
            await startStreamingTurn(isToolOutputFollowUp: true)
        case .waitForOutputs:
            break
        }
    }

    // MARK: - Shared Tool Call Streaming & Decoding

    private func update(_ call: OpenCall, _ op: CommandUpdateOp, id: String? = nil, kind: CommandKind? = nil,
                        payload: CommandPayload = CommandPayload(), acknowledges: Bool = true) -> CommandUpdate {
        var payload = payload
        payload.toolCallID = acknowledges ? call.callID : nil
        return CommandUpdate(
            connectionNamespace: call.ctx.ns,
            sequenceID: takeSeqLocked(),
            commandID: id ?? call.callID,
            op: op,
            kind: kind ?? call.kind,
            sourceFrameID: call.ctx.obs?.frameID ?? 0,
            inputVideoCaptureNTPMilliseconds: call.ctx.obs?.captureNTPMS ?? LiveClock.ntpMilliseconds(),
            steeringRevision: call.ctx.rev,
            displayGeneration: call.ctx.dispGen,
            payload: payload
        )
    }

    private func beginCall(itemID: String, callID: String, tool: TerraToolName, responseID: String) -> [CommandUpdate] {
        lock.withLock {
            unansweredCalls[callID] = tool
            if stoppedByUser { return [] }
            let call = OpenCall(callID: callID, tool: tool, responseID: responseID, ctx: activeContext, kind: tool.commandKind)
            openCalls[itemID] = call
            onToolCallStarted?()
            guard [.move, .click, .drag, .scroll, .type].contains(tool) else { return [] }
            return [update(call, .begin, payload: CommandPayload(beginsTyping: tool == .type))]
        }
    }

    private func ingestDelta(itemID: String, delta: String) -> [CommandUpdate] {
        lock.withLock {
            guard var call = openCalls[itemID] else { return [] }
            call.args += delta
            defer { openCalls[itemID] = call }
            switch call.tool {
            case .ink:
                return newStrokes(&call, PartialToolArgumentExtractor.extractCompletedObjects(named: "strokes", from: call.args))
            case .move, .click, .drag, .scroll:
                guard call.emittedPoints == 0,
                      let x = PartialToolArgumentExtractor.extractNumber(named: "x", from: call.args),
                      let y = PartialToolArgumentExtractor.extractNumber(named: "y", from: call.args)
                else { return [] }
                call.emittedPoints = 1
                return [update(call, .delta, payload: CommandPayload(points: [CGPoint(x: x, y: y)]))]
            case .type:
                guard let text = PartialToolArgumentExtractor.extractPartialString(named: "text", from: call.args),
                      text.value.count > call.emittedText
                else { return [] }
                let fresh = String(text.value.dropFirst(call.emittedText))
                call.emittedText = text.value.count
                return [update(call, .delta, payload: CommandPayload(text: fresh, beginsTyping: true))]
            case .showWidget:
                let titleField = PartialToolArgumentExtractor.extractPartialString(named: "title", from: call.args)
                let title = titleField?.isComplete == true ? titleField?.value : nil
                let rawBlocks = PartialToolArgumentExtractor.extractCompletedObjects(named: "blocks", from: call.args)
                let parsedBlocks = rawBlocks.compactMap(WidgetBlock.decode(from:))
                let positioned = call.args.contains("\"blocks\"") || call.args.contains("\"html\"")
                let hasNewTitle = call.emittedPoints == 0 && positioned && (title?.isEmpty == false)
                let hasNewBlocks = parsedBlocks.count > call.emittedStrokes
                guard hasNewTitle || hasNewBlocks else { return [] }
                let x = PartialToolArgumentExtractor.extractNumber(named: "x", from: call.args)
                let y = PartialToolArgumentExtractor.extractNumber(named: "y", from: call.args)
                call.emittedPoints = 1
                call.emittedStrokes = parsedBlocks.count
                var p = CommandPayload(points: (x != nil && y != nil) ? [CGPoint(x: x!, y: y!)] : [CGPoint(x: 0.5, y: 0.5)])
                p.widgetTitle = title
                if !parsedBlocks.isEmpty { p.widgetBlocks = parsedBlocks }
                let header = call.args.components(separatedBy: "\"blocks\"")[0].components(separatedBy: "\"html\"")[0]
                if let id = PartialToolArgumentExtractor.extractPartialString(named: "id", from: header), id.isComplete {
                    p.drawingID = id.value.isEmpty ? nil : id.value
                }
                if let w = PartialToolArgumentExtractor.extractNumber(named: "width", from: call.args),
                   let h = PartialToolArgumentExtractor.extractNumber(named: "height", from: call.args) {
                    p.widgetSize = CGSize(width: w, height: h)
                }
                return [update(call, .delta, payload: p)]
            default:
                return []
            }
        }
    }

    private func newStrokes(_ call: inout OpenCall, _ strokes: [[String: Any]]) -> [CommandUpdate] {
        guard strokes.count > call.emittedStrokes else { return [] }
        let fresh = strokes[call.emittedStrokes...].enumerated().map { offset, stroke -> CommandUpdate in
            let shape = (stroke["shape"] as? String)?.lowercased()
            let points = ((stroke["points"] as? [[NSNumber]]) ?? []).compactMap {
                $0.count >= 2 ? CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) : nil
            }
            var style = (stroke["color"] as? String).map { InkStyle(colorHex: $0) } ?? InkStyle()
            if let w = (stroke["width"] as? NSNumber)?.doubleValue, w > 0 { style.strokeWidth = CGFloat(min(40, max(1, w))) }
            let primitive: InkPrimitiveKind = shape == "highlight" ? .polyline : (shape.flatMap(InkPrimitiveKind.init(rawValue:)) ?? .polyline)
            var p = CommandPayload(points: points, inkKind: primitive, inkStyle: style)
            p.highlighter = shape == "highlight"
            p.drawingID = (stroke["id"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            p.requestedColorHex = stroke["color"] as? String
            p.labelStyle = shape == "label" ? (stroke["style"] as? String).flatMap(LabelStyle.init(rawValue:)) : nil
            p.fillHex = shape == "rect" || shape == "circle" ? (stroke["fill"] as? String).flatMap { $0.hasPrefix("#") ? $0 : nil } : nil
            p.labelText = stroke["text"] as? String
            p.labelFontSize = (stroke["size"] as? NSNumber).map { CGFloat(min(160, max(9, $0.doubleValue))) }
            let kind: CommandKind = {
                switch shape {
                case "eraser": return .eraseInk
                case "label": return .label
                case "circle": return .circle
                case "frost": return .frost
                case "highlight": return .polyline
                default: return .ink
                }
            }()
            return update(call, .ready, id: "\(call.callID)/\(call.emittedStrokes + offset)", kind: kind, payload: p, acknowledges: false)
        }
        call.emittedStrokes = strokes.count
        return fresh
    }

    private func finishCall(
        itemID: String,
        callID: String,
        tool: TerraToolName,
        arguments: String,
        thoughtSignature: String? = nil
    ) -> ([CommandUpdate], CompletedToolCall?) {
        lock.withLock {
            guard var call = openCalls.removeValue(forKey: itemID) else { return ([], nil) }
            onToolCallReady?(call.tool.rawValue)
            guard let data = arguments.data(using: .utf8),
                  let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return ([update(call, .cancelled)], nil) }

            if let i = batches.firstIndex(where: { $0.responseID == call.responseID }) {
                batches[i].batch.callIDs.append(call.callID)
                batches[i].batch.tools[call.callID] = call.tool
            } else {
                batches.append((call.responseID, Batch(callIDs: [call.callID], tools: [call.callID: call.tool])))
            }

            func num(_ key: String) -> Double? { (args[key] as? NSNumber)?.doubleValue }
            func str(_ key: String) -> String? {
                guard let s = (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
                return s
            }
            func point(_ xKey: String, _ yKey: String) -> CGPoint? {
                guard let x = num(xKey), let y = num(yKey) else { return nil }
                return CGPoint(x: x, y: y)
            }

            var kind = call.kind
            var points = [point("x", "y")].compactMap { $0 }
            var p = CommandPayload()
            var strokes: [CommandUpdate] = []
            switch call.tool {
            case .move:
                p.labelText = str("label")
            case .confirm:
                p.labelText = str("label")
                if let w = num("width"), let h = num("height"), w > 0, h > 0, let center = points.first {
                    p.targetRect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
                }
            case .click:
                kind = str("button") == "right" ? .rightClick : ((num("count") ?? 1) >= 2 ? .doubleClick : .click)
                p.activateTarget = args["focus"] as? Bool ?? false
            case .drag:
                points += [point("to_x", "to_y")].compactMap { $0 }
            case .scroll:
                p.scrollDirection = str("direction")
                p.scrollAmount = num("amount")
            case .type:
                p.text = args["text"] as? String
                p.beginsTyping = true
                p.submitAfterTyping = args["submit"] as? Bool ?? false
            case .key:
                p.hotkeyChord = str("keys")
            case .ink:
                strokes = newStrokes(&call, (args["strokes"] as? [[String: Any]]) ?? [])
                points = []
            case .look:
                p.targetDisplayID = num("display").flatMap { UInt32(exactly: $0.rounded()) }
            case .wait:
                p.durationMS = Int(min(30, max(0, num("seconds") ?? 1)) * 1000)
            case .open:
                p.text = str("app")
            case .clear:
                p.clearIDs = (args["ids"] as? [String]).map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }
                p.clearAll = args["all"] as? Bool ?? false
                p.targetDisplayID = num("display").flatMap { UInt32(exactly: $0.rounded()) }
            case .status:
                p.taskTitle = str("title")
            case .cancelConfirm:
                break
            case .showWidget:
                p.drawingID = str("id")
                p.widgetTitle = str("title") ?? "Interactive view"
                let rawBlocks = (args["blocks"] as? [[String: Any]]) ?? []
                let decodedBlocks = rawBlocks.compactMap(WidgetBlock.decode(from:))
                if !decodedBlocks.isEmpty { p.widgetBlocks = decodedBlocks }
                p.widgetHTML = args["html"] as? String ?? ""
                if let w = num("width"), let h = num("height") {
                    p.widgetSize = CGSize(width: w, height: h)
                }
                call.emittedPoints = 0
            case .spawnHelper:
                p.helperName = str("name") ?? "Helper"
                p.helperTask = str("task") ?? ""
            case .stopHelper:
                p.helperID = str("helper_id")
            case .steerHelper:
                p.helperName = str("name")
                p.helperTask = str("text")
            }
            p.points = Array(points.dropFirst(call.emittedPoints))
            let completed = CompletedToolCall(
                callID: callID,
                tool: tool,
                rawArguments: arguments,
                parsedArguments: args,
                thoughtSignature: thoughtSignature
            )
            return (strokes + [update(call, .ready, kind: kind, payload: p)], completed)
        }
    }

    private func cancelOpenCallsLocked(responseID: String?) -> [CommandUpdate] {
        let matching = openCalls.filter { responseID == nil || $0.value.responseID == responseID }
        return matching.keys.compactMap { openCalls.removeValue(forKey: $0) }.map { update($0, .cancelled) }
    }

    private func takeSeqLocked() -> UInt64 {
        defer { nextSeq += 1 }
        return nextSeq
    }

    private func emit(_ update: CommandUpdate) {
        lock.withLock { onUpdate }?(update)
    }

    static func extractHTTPError(statusCode: Int, body: String) -> (code: String, message: String) {
        if statusCode == 404 { return ("model_not_found", "Check the model or server URL.") }
        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            let rawCode = (err["code"] as? String) ?? (err["type"] as? String) ?? (err["status"] as? String)
            let msg = (err["message"] as? String) ?? ""
            if statusCode == 429 || rawCode == "rate_limit_error" || rawCode == "RESOURCE_EXHAUSTED" {
                return ("rate_limit_exceeded", msg)
            }
            if statusCode == 402 || msg.lowercased().contains("insufficient") || msg.lowercased().contains("credit") {
                return ("insufficient_quota", msg)
            }
            if statusCode == 413 || msg.lowercased().contains("too long") || msg.lowercased().contains("context") {
                return ("context_length_exceeded", msg)
            }
            return (rawCode ?? "service_unavailable", msg)
        }
        switch statusCode {
        case 402: return ("insufficient_quota", "Provider reported insufficient credit.")
        case 413: return ("context_length_exceeded", "Request exceeded context size.")
        case 429: return ("rate_limit_exceeded", "Provider is rate limiting requests.")
        default: return ("service_unavailable", "Model server returned HTTP \(statusCode).")
        }
    }
}

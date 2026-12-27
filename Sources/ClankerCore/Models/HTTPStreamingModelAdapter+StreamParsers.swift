import Foundation

/// Stream parsers: each provider's server-sent events become tool-call updates and a completed response.
extension HTTPStreamingModelAdapter {
    func consumeAnthropicStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
        var assistantText = ""
        var pendingCalls: [(itemID: String, callID: String, tool: TerraToolName, args: String)] = []
        var blockCalls: [Int: (itemID: String, callID: String, tool: TerraToolName, args: String)] = [:]
        var inputTokens = 0, cachedRead = 0, cacheWrite = 0, outputTokens = 0
        var truncated = false
        let bill = { self.recordUsage(input: inputTokens + cachedRead + cacheWrite, output: outputTokens, cached: cachedRead, cacheWrite: cacheWrite) }
        let markFirstOutput = firstOutputMarker(sentNS: sentNS)

        let end = try await readStream(lines, responseID: responseID, unfinished: bill) { obj in
            guard let type = obj["type"] as? String else { return true }
            switch type {
            case "message_start":
                if let msg = obj["message"] as? [String: Any], let usage = msg["usage"] as? [String: Any] {
                    inputTokens = SafeJSON.tokens(usage["input_tokens"]) ?? inputTokens
                    cachedRead = SafeJSON.tokens(usage["cache_read_input_tokens"]) ?? cachedRead
                    cacheWrite = SafeJSON.tokens(usage["cache_creation_input_tokens"]) ?? cacheWrite
                }

            case "content_block_start":
                guard let index = obj["index"] as? Int, let block = obj["content_block"] as? [String: Any] else { return true }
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
                guard let index = obj["index"] as? Int, let delta = obj["delta"] as? [String: Any] else { return true }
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
                guard let index = obj["index"] as? Int, let entry = blockCalls.removeValue(forKey: index) else { return true }
                // Defer finishCall/.ready emission until after stop_reason is seen so a max_tokens reply never executes truncated or fabricated {} calls.
                pendingCalls.append(entry)

            case "message_delta":
                if (obj["delta"] as? [String: Any])?["stop_reason"] as? String == "max_tokens" { truncated = true }
                if let usage = obj["usage"] as? [String: Any] {
                    outputTokens = SafeJSON.tokens(usage["output_tokens"]) ?? outputTokens
                }

            case "error":
                let err = obj["error"] as? [String: Any]
                let errType = (err?["type"] as? String) ?? "server_error"
                let errMsg = SecretScrubber.scrub((err?["message"] as? String) ?? "", knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                if clearActiveResponse(responseID) {
                    if errType == "authentication_error" { onAuthRejected?() } else { onServerError?(errType, errMsg) }
                }
                return false

            default:
                break
            }
            return true
        }
        guard case .finished(let plainBody) = end else { return }

        if let data = plainBody, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            markFirstOutput()
            truncated = obj["stop_reason"] as? String == "max_tokens"
            if let usage = obj["usage"] as? [String: Any] {
                inputTokens = SafeJSON.tokens(usage["input_tokens"]) ?? 0
                cachedRead = SafeJSON.tokens(usage["cache_read_input_tokens"]) ?? 0
                cacheWrite = SafeJSON.tokens(usage["cache_creation_input_tokens"]) ?? 0
                outputTokens = SafeJSON.tokens(usage["output_tokens"]) ?? 0
            }
            if !truncated {
                for (idx, block) in ((obj["content"] as? [[String: Any]]) ?? []).enumerated() {
                    if (block["type"] as? String) == "text", let text = block["text"] as? String {
                        assistantText += text
                    } else if (block["type"] as? String) == "tool_use",
                              let name = block["name"] as? String,
                              let tool = TerraToolName(rawValue: name) {
                        let callID = (block["id"] as? String) ?? "ant_\(responseID)_\(idx)"
                        let itemID = "\(responseID)_\(idx)"
                        let rawArgs = Self.jsonString((block["input"] as? [String: Any]) ?? [:])
                        beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                        pendingCalls.append((itemID: itemID, callID: callID, tool: tool, args: rawArgs))
                    }
                }
            }
        }

        bill()
        if truncated { return failTruncated(responseID) }
        var completedCalls: [CompletedToolCall] = []
        for entry in pendingCalls {
            let rawArgs = entry.args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : entry.args
            let (updates, completed) = finishCall(itemID: entry.itemID, callID: entry.callID, tool: entry.tool, arguments: rawArgs)
            updates.forEach(emit)
            if let completed { completedCalls.append(completed) }
        }
        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    func consumeGeminiStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
        var assistantText = ""
        var completedCalls: [CompletedToolCall] = []
        var promptTokens = 0, cachedTokens = 0, saidTokens = 0, thoughtTokens = 0
        var callCounter = 0
        var truncated = false
        let bill = { self.recordUsage(input: promptTokens, output: saidTokens + thoughtTokens, cached: cachedTokens) }
        let markFirstOutput = firstOutputMarker(sentNS: sentNS)

        func ingestGeminiObject(_ obj: [String: Any]) -> Bool {
            if let err = obj["error"] as? [String: Any] {
                let rawStatus = (err["status"] as? String) ?? (err["code"] as? String)
                let numCode = err["code"] as? Int
                let msg = SecretScrubber.scrub((err["message"] as? String) ?? "", knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                if clearActiveResponse(responseID) {
                    if rawStatus == "UNAUTHENTICATED" || numCode == 401 {
                        onAuthRejected?()
                    } else if rawStatus == "RESOURCE_EXHAUSTED" || numCode == 429 {
                        onServerError?("rate_limit_exceeded", msg)
                    } else if rawStatus == "NOT_FOUND" || numCode == 404 {
                        onServerError?("model_not_found", msg)
                    } else if numCode == 413 || msg.lowercased().contains("too long") || msg.lowercased().contains("context") {
                        onServerError?("context_length_exceeded", msg)
                    } else {
                        onServerError?(rawStatus ?? "server_error", msg)
                    }
                }
                return false
            }
            if let usage = obj["usageMetadata"] as? [String: Any] {
                promptTokens = SafeJSON.tokens(usage["promptTokenCount"]) ?? promptTokens
                cachedTokens = SafeJSON.tokens(usage["cachedContentTokenCount"]) ?? cachedTokens
                // Thinking is billed as output and tracked separately so partial usage chunks never erase earlier counts.
                saidTokens = SafeJSON.tokens(usage["candidatesTokenCount"]) ?? saidTokens
                thoughtTokens = SafeJSON.tokens(usage["thoughtsTokenCount"]) ?? thoughtTokens
            }
            let candidate = (obj["candidates"] as? [[String: Any]])?.first
            if candidate?["finishReason"] as? String == "MAX_TOKENS" { truncated = true }
            guard let content = candidate?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]]
            else { return true }
            for part in parts {
                if (part["thought"] as? Bool) != true,
                   let text = part["text"] as? String, !text.isEmpty {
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
                    let rawArgs = Self.jsonString((fc["args"] as? [String: Any]) ?? [:])
                    let thoughtSig = part["thoughtSignature"] as? String
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                    let (updates, completed) = finishCall(itemID: itemID, callID: callID, tool: tool, arguments: rawArgs, thoughtSignature: thoughtSig)
                    updates.forEach(emit)
                    if let completed { completedCalls.append(completed) }
                }
            }
            return true
        }

        let end = try await readStream(lines, responseID: responseID, unfinished: bill) { obj in
            ingestGeminiObject(obj)
        }
        guard case .finished(let plainBody) = end else { return }

        if let data = plainBody {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if !ingestGeminiObject(obj) { bill(); return }
            } else if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for obj in arr {
                    if !ingestGeminiObject(obj) { bill(); return }
                }
            }
        }

        bill()
        if truncated && completedCalls.isEmpty { return failTruncated(responseID) }
        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    func consumeOpenAIChatStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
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
        var truncated = false
        let bill = { self.recordUsage(input: promptTokens, output: completionTokens, cached: cachedTokens) }
        let markFirstOutput = firstOutputMarker(sentNS: sentNS)

        let end = try await readStream(lines, responseID: responseID, unfinished: bill) { obj in
            if let err = obj["error"] as? [String: Any] {
                let code = (err["code"] as? String) ?? "server_error"
                let msg = SecretScrubber.scrub((err["message"] as? String) ?? "", knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                if clearActiveResponse(responseID) {
                    if code == "invalid_api_key" { onAuthRejected?() } else { onServerError?(code, msg) }
                }
                return false
            }

            if let usage = obj["usage"] as? [String: Any] {
                promptTokens = SafeJSON.tokens(usage["prompt_tokens"]) ?? promptTokens
                completionTokens = SafeJSON.tokens(usage["completion_tokens"]) ?? completionTokens
                let details = usage["prompt_tokens_details"] as? [String: Any]
                cachedTokens = SafeJSON.tokens(details?["cached_tokens"]) ?? cachedTokens
            }

            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { return true }
            if choice["finish_reason"] as? String == "length" { truncated = true }
            guard let delta = choice["delta"] as? [String: Any] else { return true }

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
            return true
        }
        guard case .finished(let plainBody) = end else { return }

        if let data = plainBody, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            markFirstOutput()
            if let usage = obj["usage"] as? [String: Any] {
                promptTokens = SafeJSON.tokens(usage["prompt_tokens"]) ?? 0
                completionTokens = SafeJSON.tokens(usage["completion_tokens"]) ?? 0
                let details = usage["prompt_tokens_details"] as? [String: Any]
                cachedTokens = SafeJSON.tokens(details?["cached_tokens"]) ?? 0
            }
            let choice = (obj["choices"] as? [[String: Any]])?.first
            truncated = choice?["finish_reason"] as? String == "length"
            if let message = choice?["message"] as? [String: Any] {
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
                    else { args = Self.jsonString((fn["arguments"] as? [String: Any]) ?? [:]) }
                    indexOrder.append(idx)
                    pendingByIndex[idx] = PendingChatCall(itemID: itemID, callID: callID, name: name, tool: tool, args: args, began: true)
                    beginCall(itemID: itemID, callID: callID, tool: tool, responseID: responseID).forEach(emit)
                }
            }
        }

        bill()
        // These servers don't mark where a call ends, so any call in a reply cut short may be half of one.
        if truncated { return failTruncated(responseID) }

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

        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
    }

    enum StreamEnd { case finished(plainBody: Data?), stopped }

    /// Feeds each server-sent `data:` object to `handle` until the stream ends, `[DONE]` arrives, or `handle`
    /// returns false. A server that ignored `stream: true` sends plain JSON instead: that body comes back whole.
    /// `.stopped` means the turn was stopped or superseded, or `handle` ended it. What was read by then still costs
    /// money, so `unfinished` runs whenever the reply does not reach its end.
    func readStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, unfinished: () -> Void,
                    handle: ([String: Any]) -> Bool) async throws -> StreamEnd {
        var reachedEnd = false
        defer { if !reachedEnd { unfinished() } }
        var plainLines: [String] = []
        var sseDataLines: [String] = []
        var sawSSE = false
        var sawDone = false
        func parseObject(_ raw: String) -> [String: Any]? {
            guard let data = raw.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        func flushSSE() -> Bool {
            guard !sseDataLines.isEmpty else { return true }
            let joined = sseDataLines.joined(separator: "\n")
            sseDataLines.removeAll(keepingCapacity: true)
            if joined.trimmingCharacters(in: .whitespaces) == "[DONE]" { sawDone = true; return true }
            guard let obj = parseObject(joined) else { return true }
            return handle(obj)
        }
        for try await line in lines {
            if Task.isCancelled || lock.withLock({ stoppedByUser || activeResponseID != responseID }) { return .stopped }
            let rawLine = line.trimmingCharacters(in: .newlines)
            if rawLine.trimmingCharacters(in: .whitespaces).isEmpty {
                if !flushSSE() { return .stopped }
                if sawDone { break }
                continue
            }
            if rawLine.hasPrefix("event:") || rawLine.hasPrefix("id:") || rawLine.hasPrefix("retry:") {
                if !flushSSE() { return .stopped }
                if sawDone { break }
                continue
            }
            if rawLine.hasPrefix(":") { continue }
            guard rawLine.hasPrefix("data:") else {
                plainLines.append(rawLine.trimmingCharacters(in: .whitespaces))
                continue
            }
            sawSSE = true
            let afterColon = rawLine.dropFirst(5)
            let payload = String(afterColon.first == " " ? afterColon.dropFirst() : afterColon)
            if payload.trimmingCharacters(in: .whitespaces) == "[DONE]" {
                if !flushSSE() { return .stopped }
                sawDone = true
                break
            }
            if let obj = parseObject(payload) {
                // Flush any buffered/non-JSON prior data lines before dispatching this complete object.
                if !flushSSE() { return .stopped }
                if sawDone { break }
                if !handle(obj) { return .stopped }
            } else {
                // Drop non-JSON keepalive lines (e.g. `data: ping` with no separating blank line) when a new JSON object starts.
                let buffered = sseDataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !buffered.isEmpty && !buffered.hasPrefix("{") && payload.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
                    sseDataLines.removeAll(keepingCapacity: true)
                }
                sseDataLines.append(payload)
                let joined = sseDataLines.joined(separator: "\n")
                if let obj = parseObject(joined) {
                    sseDataLines.removeAll(keepingCapacity: true)
                    if !handle(obj) { return .stopped }
                }
            }
        }
        if !sawDone && !flushSSE() { return .stopped }
        reachedEnd = true
        return .finished(plainBody: sawSSE || plainLines.isEmpty ? nil : plainLines.joined(separator: "\n").data(using: .utf8))
    }

    /// A reply cut at the provider's output limit is no answer, and half a call must never run.
    func failTruncated(_ responseID: String) {
        if clearActiveResponse(responseID) { onServerError?("output_truncated", "The model reached its output limit.") }
    }

    /// Reports the time to the first streamed output, once per reply.
    func firstOutputMarker(sentNS: UInt64) -> () -> Void {
        var logged = false
        return { [weak self] in
            guard !logged else { return }
            logged = true
            self?.onReplyLatency?(Double(LiveClock.monotonicNanoseconds() - sentNS) / 1e6)
        }
    }

    func recordUsage(input: Int, output: Int, cached: Int, cacheWrite: Int? = nil) {
        guard input > 0 || output > 0 else { return }
        var details: [String: Any] = ["cached_tokens": cached]
        if let cacheWrite { details["cache_write_tokens"] = cacheWrite }
        budget?.record(usage: ["input_tokens": input, "output_tokens": output, "input_tokens_details": details],
                       model: configuration.modelID, tier: configuration.speedTier, isLocal: configuration.isLocalEndpoint)
    }

    /// "null" is no call's arguments, so a call that can't be written down never runs.
    static func jsonString(_ object: [String: Any]) -> String {
        SafeJSON.data(object).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    static func extractHTTPError(statusCode: Int, body: String) -> (code: String, message: String) {
        if statusCode == 404 { return ("model_not_found", "Check the model or server URL.") }
        if let data = body.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           let obj = (parsed as? [String: Any]) ?? (parsed as? [[String: Any]])?.first,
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

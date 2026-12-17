import Foundation

/// Stream parsers: each provider's server-sent events become tool-call updates and a completed response.
extension HTTPStreamingModelAdapter {
    func consumeAnthropicStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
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

    func consumeGeminiStream(_ lines: AsyncThrowingStream<String, Error>, responseID: String, sentNS: UInt64) async throws {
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
        var firstOutputLogged = false
        var rawLines: [String] = []
        var sawSSE = false
        var truncated = false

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

            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
            if choice["finish_reason"] as? String == "length" { truncated = true }
            guard let delta = choice["delta"] as? [String: Any] else { continue }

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
        // Charge reported usage, but never promote a partial call to executable input.
        if truncated {
            if clearActiveResponse(responseID) { onServerError?("output_truncated", "The model reached its output limit.") }
            return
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

        await completeResponse(responseID: responseID, assistantText: assistantText, completedCalls: completedCalls)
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

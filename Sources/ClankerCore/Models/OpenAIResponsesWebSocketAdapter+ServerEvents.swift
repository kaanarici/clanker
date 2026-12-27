import Foundation

/// Server events: response lifecycle, streamed tool-call arguments, errors and usage.
extension OpenAIResponsesWebSocketAdapter {
    /// Processes one raw server event and returns the `CommandUpdate`s it produced.
    @discardableResult
    public func handleServerEventJSON(_ jsonString: String) -> [CommandUpdate] {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return [] }

        lock.withLock { lastServerEventNS = LiveClock.monotonicNanoseconds() }
        let response = obj["response"] as? [String: Any]
        let respID = response?["id"] as? String
        if let usage = response?["usage"] as? [String: Any], type == "response.completed" || type == "response.incomplete" {
            budget?.record(usage: usage, model: configuration.modelID, tier: configuration.speedTier)
        }
        onRawEvent?(type, obj)
        // A stopped stream can still deliver items after a replacement was requested.
        // Reject them before recording latency or assigning a call to the new observation.
        if type == "response.output_item.added" || type.hasPrefix("response.function_call_arguments.") {
            let owner = obj["response_id"] as? String
            guard lock.withLock({
                guard !awaitingResponse else { return false }
                if let owner { return owner == activeResponseID }
                // Realtime may only tag the first event. Subsequent arguments
                // belong to that same item even while a stopped reply drains.
                if supersededResponses.isEmpty { return true }
                if type == "response.output_item.added", let item = obj["item"] as? [String: Any],
                   item["type"] as? String == "function_call", let id = item["id"] as? String {
                    unattributedItems.insert(id)
                    return false
                }
                guard let itemID = obj["item_id"] as? String,
                      let responseID = stream.responseID(for: itemID) else { return false }
                return responseID == activeResponseID
            }) else { return [] }
        }
        // A new request can fail before response.created. Reject only terminal
        // events from replies we explicitly replaced, after accounting for usage.
        if let respID, type == "response.completed" || type == "response.incomplete" || type == "response.failed" {
            let supersededCancelled: [CommandUpdate]? = lock.withLock {
                guard supersededResponses.remove(respID) != nil else { return nil }
                steeredResponses.removeValue(forKey: respID)
                return stream.cancel(responseID: respID)
            }
            if let supersededCancelled {
                supersededCancelled.forEach(emit)
                return supersededCancelled
            }
        }
        switch type {
        case "response.incomplete", "response.failed", "error":
            let err = (obj["error"] as? [String: Any]) ?? ((obj["response"] as? [String: Any])?["error"] as? [String: Any])
            if type == "error", err?["code"] as? String == "validation_error" {
                // A rejected response.create has no response ID and will never send response.done.
                // Do not end a real turn on a rejected speculative frame, steer or realtime event.
                let phase = lock.withLock { () -> String in
                    if !pendingPreloads.isEmpty || !openPreloads.isEmpty { return "preload" }
                    guard !configuration.isRealtime, awaitingResponse, activeResponseID == nil,
                          supersededResponses.isEmpty else { return "other" }
                    awaitingResponse = false
                    turnSentNS = nil
                    queuedUserItems.removeAll()
                    return "create"
                }
                let field = Self.validationField(err?["param"] as? String)
                LiveCompanionController.log("model error: validation_error phase=\(phase) field=\(field)")
                if phase == "create" { onServerError?("turn_validation_error", "") }
            }
            let reason = ((obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
            // Codes only: server messages can quote the request.
            if type != "error" || err?["code"] as? String != "validation_error" {
                LiveCompanionController.log("model \(type): \(err?["code"] as? String ?? reason ?? "")")
            }
        default:
            break
        }

        var emitted: [CommandUpdate] = []
        switch type {
        case "response.created":
            if let respID, lock.withLock({ () -> Bool in
                guard !pendingPreloads.isEmpty else { return false }
                openPreloads[respID] = pendingPreloads.removeFirst().frameID
                return true
            }) {
                break
            }
            if let respID {
                let late: [[String: Any]] = lock.withLock {
                    activeResponseID = respID
                    unattributedItems.removeAll()
                    active = lastSent
                    awaitingResponse = false
                    // Only consume `queuedUserItems` when we actually steer immediately; if a
                    // tool batch is open, keep them for `flushReadyBatchLocked` to send.
                    guard batches.isEmpty, !queuedUserItems.isEmpty else { return [] }
                    pendingSteers += 1
                    defer { queuedUserItems.removeAll() }
                    return queuedUserItems
                }
                if !late.isEmpty {
                    Task { await self.steer(respID, input: late, tracked: true) }
                }
            }

        case "response.output_item.added" where lock.withLock({ turnSentNS != nil }):
            if let sent = lock.withLock({ () -> UInt64? in defer { turnSentNS = nil }; return turnSentNS }) {
                onReplyLatency?(Double(LiveClock.monotonicNanoseconds() - sent) / 1e6)
            }
            fallthrough
        case "response.output_item.added":
            if let item = obj["item"] as? [String: Any],
               (item["type"] as? String) == "function_call",
               let tool = (item["name"] as? String).flatMap(TerraToolName.init(rawValue:)) {
                let itemID = (item["id"] as? String) ?? UUID().uuidString
                emitted += beginCall(itemID: itemID, callID: (item["call_id"] as? String) ?? itemID, tool: tool)
            }

        case "response.function_call_arguments.delta":
            if let itemID = obj["item_id"] as? String, let delta = obj["delta"] as? String {
                emitted += ingestDelta(itemID: itemID, delta: delta)
            }

        case "response.function_call_arguments.done":
            if let itemID = obj["item_id"] as? String, let arguments = obj["arguments"] as? String {
                emitted += finishCall(itemID: itemID, arguments: arguments)
            }

        case "response.completed", "response.incomplete":
            if let respID, lock.withLock({ () -> Bool in
                guard let frame = openPreloads.removeValue(forKey: respID) else { return false }
                if type == "response.completed" {
                    previousResponseID = respID
                    preloadedFrameID = frame
                }
                return true
            }) {
                break
            }
            if let respID {
                // Calls still streaming when a reply ends were never issued.
                let cancelled = cancelOpenCalls(responseID: respID)
                emitted += cancelled
                let hasOutputArray = response?["output"] is [[String: Any]]
                let output = response?["output"] as? [[String: Any]] ?? []
                if type == "response.completed" {
                    emitted += finishUnattributedCalls(output, responseID: respID)
                }
                let incompleteReason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String
                let explicitTruncation = incompleteReason == "max_output_tokens" || incompleteReason == "content_filter"
                let (finished, truncated, incompleteQueued): (Bool, Bool, [String: Any]?) = lock.withLock {
                    let wasSteered = (steeredResponses.removeValue(forKey: respID) ?? 0) > 0
                    if type == "response.incomplete", hasOutputArray {
                        let committedCallIDs = Set(output.compactMap { ($0["type"] as? String) == "function_call" ? ($0["call_id"] as? String ?? $0["id"] as? String) : nil })
                        for callID in cancelled.compactMap(\.payload.toolCallID) where !committedCallIDs.contains(callID) {
                            unansweredCallIDs.remove(callID)
                        }
                    }
                    // A stopped response can finish while its replacement is starting.
                    guard activeResponseID == respID else { return (false, false, nil) }
                    activeResponseID = nil
                    turnSentNS = nil
                    guard !awaitingResponse else { return (false, false, nil) }
                    previousResponseID = respID
                    repliesSoFar += 1
                    if type == "response.incomplete" {
                        let idle = !stoppedByUser && batches.isEmpty && pendingSteers == 0
                        let isTruncated = idle && (explicitTruncation || !wasSteered)
                        // On Responses WS, a steered incomplete is already followed by the server's
                        // steered successor (`response.created`), which drains `queuedUserItems`.
                        let queued = (configuration.isRealtime && !isTruncated && idle) ? queuedTurnLocked() : nil
                        return (false, isTruncated, queued)
                    }
                    // Streamed calls can still be pending when completion omits the output array.
                    let done = !stoppedByUser && batches.isEmpty && pendingSteers == 0
                        && !output.contains { ($0["type"] as? String) == "function_call" }
                    return (done, false, nil)
                }
                finishBatch(responseID: respID)
                if truncated {
                    LiveCompanionController.log("turn ended incomplete: \(incompleteReason ?? "unknown")")
                    onServerError?("output_truncated", incompleteReason ?? "")
                } else if let incompleteQueued {
                    Task { await self.sendTurn(incompleteQueued) }
                } else if finished, let more = lock.withLock({ queuedTurnLocked() }) {
                    Task { await self.sendTurn(more) }
                } else if finished {
                    LiveCompanionController.log("turn ended: no more actions")
                    onTaskFinished?()
                }
            }

        case "response.failed":
            if let respID, lock.withLock({ openPreloads.removeValue(forKey: respID) != nil }) { break }
            let cancelled = cancelOpenCalls(responseID: respID)
            emitted += cancelled
            lock.withLock {
                if let respID { steeredResponses.removeValue(forKey: respID) }
                awaitingResponse = false
                if respID == nil || activeResponseID == respID {
                    activeResponseID = nil
                    turnSentNS = nil
                }
                unansweredCallIDs.subtract(cancelled.compactMap(\.payload.toolCallID))
                for entry in batches where entry.responseID == respID {
                    unansweredCallIDs.subtract(entry.batch.callIDs)
                    unansweredCallIDs.subtract(entry.batch.lines.keys)
                }
                batches.removeAll { $0.responseID == respID }
            }
            notifyServerError((obj["error"] as? [String: Any]) ?? (response?["error"] as? [String: Any]))

        case "response.steer.pending":
            // The steered reply waits for its tool outputs; they go out as soon as all are in.
            if let prev = (obj["steer"] as? [String: Any])?["previous_response_id"] as? String {
                finishBatch(responseID: prev)
            }

        case "response.steer.failed":
            let code = ((obj["error"] as? [String: Any])?["code"] as? String) ?? "steer_failed"
            LiveCompanionController.log("model steer failed: \(code)")
            if let prev = (obj["steer"] as? [String: Any])?["previous_response_id"] as? String {
                lock.withLock { decrementSteerCountLocked(for: prev) }
            }
            // The server hands the words back and won't use them. Words it calls unusable would only fail again.
            if code != "invalid_input", let words = (obj["steer"] as? [String: Any])?["input"] as? [[String: Any]], !words.isEmpty,
               JSONSerialization.isValidJSONObject(words) {
                sayAgain(words)
            }

        case "error":
            let err = obj["error"] as? [String: Any]
            let code = (err?["code"] as? String) ?? "unknown_error"
            if code == "invalid_api_key" { onAuthRejected?() }
            // A refused preload never gets a response; forget it so the next reply isn't taken for one.
            let consumedPreload: Bool = lock.withLock {
                if !pendingPreloads.isEmpty && activeResponseID == nil && !awaitingResponse {
                    pendingPreloads.removeFirst()
                    return true
                }
                // A refused turn never gets one either. Waiting on would queue everything said after it for good.
                if !configuration.isRealtime, awaitingResponse, activeResponseID == nil, pendingPreloads.isEmpty {
                    awaitingResponse = false
                    turnSentNS = nil
                }
                return false
            }
            if code == "previous_response_not_found" || code == "websocket_connection_limit_reached" {
                emitted += cancelOpenCalls(responseID: nil)
                let cb = lock.withLock { () -> (@Sendable (String) -> Void)? in
                    previousResponseID = nil
                    activeResponseID = nil
                    supersededResponses.removeAll()
                    steeredResponses.removeAll()
                    awaitingResponse = false
                    batches.removeAll()
                    unansweredCallIDs.removeAll()
                    pendingPreloads.removeAll()
                    openPreloads.removeAll()
                    preloadedFrameID = nil
                    isWarmedUp = false
                    return onConnectionReset
                }
                cb?(code)
            } else if !consumedPreload && code != "validation_error" {
                notifyServerError(err)
            }

        default:
            break
        }

        emitted.forEach(emit)
        return emitted
    }

    private func notifyServerError(_ err: [String: Any]?) {
        guard let code = err?["code"] as? String, code != "invalid_api_key" else { return }
        let rawMessage = err?["message"] as? String ?? ""
        let cleanMessage = SecretScrubber.scrub(rawMessage, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
        onServerError?(code, cleanMessage)
    }

    // Provider messages and paths may contain user text. Only record a known top-level field.
    static func validationField(_ path: String?) -> String {
        guard let path else { return "unknown" }
        let root = String(path.prefix { $0 != "." && $0 != "[" })
        return ["input", "tools", "model", "previous_response_id", "generate", "instructions",
                "tool_choice", "reasoning", "max_output_tokens"].contains(root) ? root : "unknown"
    }

    // During overlap, only the final response can prove ownership of an untagged item.
    // Never use speculative arguments from the draining stream.
    private func finishUnattributedCalls(_ output: [[String: Any]], responseID: String) -> [CommandUpdate] {
        let (updates, startedCount, readyTools, startedCB, readyCB): (
            [CommandUpdate], Int, [String], (@Sendable () -> Void)?, (@Sendable (String) -> Void)?
        ) = lock.withLock {
            guard activeResponseID == responseID, !stoppedByUser, !unattributedItems.isEmpty else {
                return ([], 0, [], nil, nil)
            }
            defer { unattributedItems.removeAll() }
            var updates: [CommandUpdate] = []
            var startedCount = 0
            var readyTools: [String] = []
            for item in output {
                guard item["type"] as? String == "function_call",
                      let id = item["id"] as? String, unattributedItems.remove(id) != nil,
                      let call = item["call_id"] as? String, !unansweredCallIDs.contains(call),
                      let tool = (item["name"] as? String).flatMap(TerraToolName.init(rawValue:)),
                      let arguments = item["arguments"] as? String else { continue }
                let (begun, didStart) = beginCallLocked(itemID: id, callID: call, tool: tool)
                updates += begun
                if didStart { startedCount += 1 }
                updates += finishCallLocked(itemID: id, arguments: arguments, readyTools: &readyTools)
            }
            return (updates, startedCount, readyTools, onToolCallStarted, onToolCallReady)
        }
        for _ in 0..<startedCount { startedCB?() }
        for tool in readyTools { readyCB?(tool) }
        return updates
    }

    func beginCall(itemID: String, callID: String, tool: TerraToolName) -> [CommandUpdate] {
        let (updates, didStart, startedCB): ([CommandUpdate], Bool, (@Sendable () -> Void)?) = lock.withLock {
            let (begun, started) = beginCallLocked(itemID: itemID, callID: callID, tool: tool)
            return (begun, started, onToolCallStarted)
        }
        if didStart { startedCB?() }
        return updates
    }

    private func beginCallLocked(itemID: String, callID: String, tool: TerraToolName) -> ([CommandUpdate], Bool) {
        unansweredCallIDs.insert(callID)
        if stoppedByUser { return ([], false) }
        return (stream.begin(itemID: itemID, callID: callID, tool: tool, responseID: activeResponseID ?? "", context: active), true)
    }

    func ingestDelta(itemID: String, delta: String) -> [CommandUpdate] {
        let (updates, readyTools, readyCB): ([CommandUpdate], [String], (@Sendable (String) -> Void)?) = lock.withLock {
            var readyTools: [String] = []
            let lineUpdates = stream.newLines(itemID: itemID, delta: delta).flatMap { runLineLocked($0, readyTools: &readyTools) }
            return (lineUpdates + stream.ingest(itemID: itemID, delta: delta), readyTools, onToolCallReady)
        }
        for tool in readyTools { readyCB?(tool) }
        return updates
    }

    func finishCall(itemID: String, arguments: String) -> [CommandUpdate] {
        let (updates, readyTools, readyCB): ([CommandUpdate], [String], (@Sendable (String) -> Void)?) = lock.withLock {
            var readyTools: [String] = []
            let updates = finishCallLocked(itemID: itemID, arguments: arguments, readyTools: &readyTools)
            return (updates, readyTools, onToolCallReady)
        }
        for tool in readyTools { readyCB?(tool) }
        return updates
    }

    private func finishCallLocked(itemID: String, arguments: String, readyTools: inout [String]) -> [CommandUpdate] {
        guard var call = stream.take(itemID) else { return [] }
        readyTools.append(call.tool.rawValue)
        guard let args = SafeJSON.object(Data(arguments.utf8)) else {
            refuseUnlessBegun(call, "The arguments were not valid JSON.")
            return [stream.update(call, .cancelled)]
        }
        if call.tool == .act {
            let rest = ToolCallStream.lines(&call, args["script"] as? String ?? "", finished: true)
                .flatMap { runLineLocked($0, readyTools: &readyTools) }
            refuseUnlessBegun(call, "No line was an action.")
            return rest
        }
        register(call)
        return stream.finish(call, args: args)
    }

    /// Nothing in the call could run: say so, or the model would wait for an answer that never comes. Lines of a script
    /// that already ran are its answer.
    private func refuseUnlessBegun(_ call: ToolCallStream.OpenCall, _ why: String) {
        guard !batches.contains(where: { $0.batch.lines[call.callID] != nil }) else { return }
        batches[register(call)].batch.outputs[call.callID] = Self.output(call.callID, "{\"ok\":false,\"error\":\"\(why)\"}")
    }

    /// Adds a call to its reply's batch; returns which batch that is.
    @discardableResult
    private func register(_ call: ToolCallStream.OpenCall) -> Int {
        let i = batches.firstIndex { $0.responseID == call.responseID } ?? batches.endIndex
        if i == batches.endIndex { batches.append((call.responseID, Batch())) }
        batches[i].batch.callIDs.append(call.callID)
        batches[i].batch.tools[call.callID] = call.tool
        return i
    }

    /// Starts one line the moment it is complete, while the model is still writing the next.
    private func runLineLocked(_ step: ToolCallStream.ScriptStep, readyTools: inout [String]) -> [CommandUpdate] {
        guard !stoppedByUser else { return [] }
        let outer = String(step.call.callID.prefix(upTo: step.call.callID.lastIndex(of: "/")!))
        let i = register(step.call)
        batches[i].batch.lines[outer, default: []].append(step.call.callID)
        if let problem = step.problem {
            batches[i].batch.outputs[step.call.callID] = Self.output(step.call.callID, LiveCompanionController.json(ok: false, error: problem))
            return []
        }
        readyTools.append(step.call.tool.rawValue)
        return stream.finish(step.call, args: step.args)
    }

    func cancelOpenCalls(responseID: String?) -> [CommandUpdate] {
        lock.withLock { stream.cancel(responseID: responseID) }
    }
}

import Foundation

/// Lets the Responses adapter drive a Realtime session: outgoing Responses frames become Realtime events,
/// and Realtime replies come back as Responses events. Tool streaming, batching, Stop and the executor stay shared.
///
/// - Connecting configures the session (instructions, tools, text-only output, no server VAD).
/// - `generate: false` becomes `conversation.item.create`s, answered with a synthetic created/completed pair.
/// - Other `response.create`s add their input items, then ask for a reply; `commit_audio` commits the mic first.
/// - `response.steer` only adds its items: the model reads them on its next reply.
/// - Tool outputs carry text only; their screenshot follows as a user message.
public final class RealtimeDialectTransport: LiveWebSocketTransport, @unchecked Sendable {
    private let inner: LiveWebSocketTransport
    private let lock = NSLock()
    private var preloadCount = 0
    private var inbox: [Result<String, Error>] = []
    private var waiters: [(id: UUID, continuation: CheckedContinuation<String, Error>)] = []
    private var pump: Task<Void, Never>?

    /// A `response.create` body whose instructions and tools configure the session as soon as it connects.
    private let sessionSource: [String: Any]

    public init(inner: LiveWebSocketTransport, sessionSource: [String: Any]) {
        self.inner = inner
        self.sessionSource = sessionSource
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        try await inner.connect(url: url, headers: headers)
        // Configure before any audio arrives, or the server would run its own VAD and speak.
        try await inner.send(text: Self.encode(Self.sessionUpdate(from: sessionSource)))
        lock.withLock {
            inbox.removeAll()
            pump?.cancel()
            pump = Task { [weak self, inner] in
                while !Task.isCancelled {
                    do {
                        let raw = try await inner.receiveText()
                        guard !Task.isCancelled else { return }
                        if let mapped = Self.mapIncoming(raw) { self?.deliver(.success(mapped)) }
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.deliver(.failure(error))
                        return
                    }
                }
            }
        }
    }

    deinit {
        close()
    }

    public func close() {
        let (reader, pending) = lock.withLock { () -> (Task<Void, Never>?, [CheckedContinuation<String, Error>]) in
            let p = pump; pump = nil
            let w = waiters.map(\.continuation); waiters.removeAll()
            if w.isEmpty { inbox.append(.failure(LiveWebSocketTransportError.closed)) }
            return (p, w)
        }
        reader?.cancel()
        inner.close()
        for waiter in pending { waiter.resume(throwing: LiveWebSocketTransportError.closed) }
    }

    public func send(text: String) async throws {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return try await inner.send(text: text) }
        let (events, synthetic) = translate(type: type, obj)
        for event in events {
            try await inner.send(text: Self.encode(event))
        }
        if !synthetic.isEmpty {
            injectSynthetic(synthetic)
        }
    }

    public var handshakeStatus: Int? { inner.handshakeStatus }

    public func receiveText() async throws -> String {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let ready: Result<String, Error>? = lock.withLock {
                    if !inbox.isEmpty { return inbox.removeFirst() }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters.append((waiterID, cont))
                    return nil
                }
                if let ready { cont.resume(with: ready) }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let cancelled: CheckedContinuation<String, Error>? = self.lock.withLock {
                guard let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return self.waiters.remove(at: idx).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    private func deliver(_ result: Result<String, Error>) {
        let waiter: CheckedContinuation<String, Error>? = lock.withLock {
            if !waiters.isEmpty { return waiters.removeFirst().continuation }
            inbox.append(result)
            return nil
        }
        waiter?.resume(with: result)
    }

    // MARK: Outgoing

    func translate(type: String, _ obj: [String: Any]) -> (events: [[String: Any]], synthetic: [[String: Any]]) {
        switch type {
        case "response.create":
            var out = ((obj["input"] as? [[String: Any]]) ?? []).flatMap(Self.items)
            if (obj["generate"] as? Bool) == false {
                let id = lock.withLock { () -> String in preloadCount += 1; return "rt_preload_\(preloadCount)" }
                let synthetic: [[String: Any]] = [
                    ["type": "response.created", "response": ["id": id, "status": "in_progress"]],
                    ["type": "response.completed", "response": ["id": id, "status": "completed", "output": []]],
                ]
                return (out, synthetic)
            }
            if (obj["commit_audio"] as? Bool) == true {
                out.append(["type": "input_audio_buffer.commit"])
            }
            var create: [String: Any] = ["type": "response.create"]
            if let instructions = obj["instructions"] as? String, instructions != sessionSource["instructions"] as? String {
                create["response"] = ["instructions": instructions]
            }
            out.append(create)
            return (out, [])
        case "response.steer":
            return (((obj["input"] as? [[String: Any]]) ?? []).flatMap(Self.items), [])
        default:
            return ([obj], [])
        }
    }

    static func sessionUpdate(from obj: [String: Any]) -> [String: Any] {
        var session: [String: Any] = [
            "type": "realtime",
            "model": obj["model"] ?? "gpt-realtime-2.1",
            "output_modalities": ["text"],
            "instructions": obj["instructions"] ?? "",
            "tools": obj["tools"] ?? [],
            "tool_choice": "auto",
            "audio": ["input": ["format": ["type": "audio/pcm", "rate": 24000], "turn_detection": NSNull()]],
        ]
        if let parallel = obj["parallel_tool_calls"] { session["parallel_tool_calls"] = parallel }
        if let reasoning = obj["reasoning"] { session["reasoning"] = reasoning }
        return ["type": "session.update", "session": session]
    }

    /// One Responses input item as Realtime `conversation.item.create`s.
    static func items(_ item: [String: Any]) -> [[String: Any]] {
        let create = { (i: [String: Any]) -> [String: Any] in ["type": "conversation.item.create", "item": i] }
        switch item["type"] as? String {
        case "function_call_output":
            guard let parts = item["output"] as? [[String: Any]] else { return [create(item)] }
            let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            var out = [create(["type": "function_call_output", "call_id": item["call_id"] ?? "", "output": text])]
            let images = parts.filter { ($0["type"] as? String) == "input_image" }.map(stripDetail)
            if !images.isEmpty {
                out.append(create(["type": "message", "role": "user",
                                   "content": [["type": "input_text", "text": "Screenshot after that action."]] + images]))
            }
            return out
        case "message":
            var msg = item
            msg["content"] = ((item["content"] as? [[String: Any]]) ?? []).map(stripDetail)
            return [create(msg)]
        default:
            return [create(item)]
        }
    }

    private static func stripDetail(_ part: [String: Any]) -> [String: Any] {
        guard (part["type"] as? String) == "input_image" else { return part }
        return ["type": "input_image", "image_url": part["image_url"] ?? ""]
    }

    // MARK: Incoming

    /// Realtime → Responses event names.
    static func mapIncoming(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return raw }
        switch type {
        case "response.done":
            let response = obj["response"] as? [String: Any]
            switch response?["status"] as? String {
            case "completed": obj["type"] = "response.completed"
            case "incomplete": obj["type"] = "response.incomplete"
            default:
                obj["type"] = "response.failed"
                if let details = response?["status_details"] as? [String: Any], let err = details["error"] {
                    obj["error"] = err
                }
            }
            if var r = response, let usage = r["usage"] as? [String: Any] {
                r["usage"] = responsesUsage(usage)
                obj["response"] = r
            }
            return encode(obj)
        default:
            return raw
        }
    }

    /// Realtime usage in the Responses shape the budget reads, keeping the audio split.
    static func responsesUsage(_ usage: [String: Any]) -> [String: Any] {
        let details = usage["input_token_details"] as? [String: Any] ?? [:]
        return [
            "input_tokens": usage["input_tokens"] ?? 0,
            "output_tokens": usage["output_tokens"] ?? 0,
            "input_tokens_details": [
                "cached_tokens": details["cached_tokens"] ?? 0,
                "audio_tokens": details["audio_tokens"] ?? 0,
                "image_tokens": details["image_tokens"] ?? 0,
            ],
        ]
    }

    private func injectSynthetic(_ events: [[String: Any]]) {
        events.map(Self.encode).forEach { deliver(.success($0)) }
    }

    static func encode(_ obj: [String: Any]) -> String {
        SafeJSON.data(obj, options: [.sortedKeys]).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

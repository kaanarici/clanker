import CoreGraphics
import Foundation
import ImageIO

// MARK: - Per-Turn Timing

/// Marks for one voice or typed turn: speech end → final transcript → first tool call → first action done.
public struct TurnTimeline: Equatable, Sendable {
    public var speechEndNS: UInt64?
    public var finalTranscriptNS: UInt64?
    public var submitNS: UInt64?
    public var firstToolCallNS: UInt64?
    public var firstActionDoneNS: UInt64?
    /// `hit`: the screen went ahead while the user spoke or typed; `refresh`: it changed and was re-sent; `miss`: sent with the words.
    public var preload = "miss"
    public var mode = "transcribe"
    /// Silence the VAD waited before calling the end of speech.
    public var endpointMS: Int?

    public init() {}

    private static func ms(_ a: UInt64?, _ b: UInt64?) -> String {
        guard let a, let b, b >= a else { return "-" }
        return String(format: "%.0f", Double(b - a) / 1e6)
    }

    /// One log line, or nil until the first action is done.
    public var logLine: String? {
        guard firstActionDoneNS != nil else { return nil }
        let start = speechEndNS ?? submitNS
        return "turn mode=\(mode) preload=\(preload) vad=\(endpointMS.map(String.init) ?? "-")ms"
            + " speech_end→final=\(Self.ms(speechEndNS, finalTranscriptNS))ms"
            + " final→first_tool=\(Self.ms(finalTranscriptNS ?? submitNS, firstToolCallNS))ms"
            + " first_tool→action_done=\(Self.ms(firstToolCallNS, firstActionDoneNS))ms"
            + " total=\(Self.ms(start, firstActionDoneNS))ms"
    }
}

/// One agent step: action done → screenshot captured → tool outputs sent → the model's next tool call is complete.
public struct StepTiming: Equatable, Sendable {
    public var kind: String
    public var actionMS: Double
    public var doneNS: UInt64
    public var capturedNS: UInt64?
    public var jpegBytes: Int?
    public var sentNS: UInt64?
    /// Actions in the reply this step ended (only the last captured a screenshot).
    public var actions = 1

    public init(kind: String, actionMS: Double, doneNS: UInt64) {
        self.kind = kind
        self.actionMS = actionMS
        self.doneNS = doneNS
    }

    private static func ms(_ a: UInt64?, _ b: UInt64?) -> String {
        guard let a, let b, b >= a else { return "-" }
        return String(format: "%.0f", Double(b - a) / 1e6)
    }

    /// `next` is the tool the model called next, or "done".
    public func logLine(nextNS: UInt64, next: String) -> String {
        let capture = capturedNS == nil ? "skipped" : "\(Self.ms(doneNS, capturedNS))ms jpeg=\((jpegBytes ?? 0) / 1024)KB"
        return String(format: "step %@ actions=%d action=%.0fms", kind, actions, actionMS)
            + " capture=\(capture) sent=+\(Self.ms(capturedNS ?? doneNS, sentNS))ms model=\(Self.ms(sentNS, nextNS))ms"
            + " total=\(Self.ms(doneNS, nextNS))ms next=\(next)"
    }
}

// MARK: - End of Speech

public enum SpeechEndpointer {
    private static let continuations: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "into", "onto",
        "my", "your", "this", "that", "these", "those", "then", "if", "is", "are", "was", "be", "it's", "its", "that's",
        "um", "umm", "uh", "uhh", "hmm", "er", "like", "maybe", "just", "actually", "basically", "wait", "also",
        "because", "where", "when", "which", "let", "can", "could", "would", "should",
        "click", "open", "type", "go", "find", "move", "drag", "scroll", "put", "select", "close", "circle", "draw",
        "write", "label", "highlight", "point", "show", "tell", "explain", "check", "search", "press",
    ]

    /// True when a live transcript stops mid-phrase ("open the", "click on", "and", trailing comma).
    public static func looksUnfinished(_ partial: String) -> Bool {
        let t = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last else { return false }
        if ",;:-–—".contains(last) { return true }
        if ".?!".contains(last) { return false }
        let word = t.split(whereSeparator: { $0.isWhitespace }).last.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
        return continuations.contains(word)
    }
}

// MARK: - Screen Change

public enum ScreenChange {
    /// 16×16 mean-luma grid of a JPEG.
    public static func lumaGrid(_ jpeg: Data?) -> [UInt8]? {
        guard let jpeg, let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let data = ctx.data else { return nil }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 256))
    }

    /// Whether two screens differ enough to re-send: a different display or desk map, or any 1/256 of the
    /// picture moving by more than `cellThreshold` levels. A ticking clock or blinking caret stays below it.
    public static func differs(_ a: (observation: Observation, frame: CapturedFrame), _ b: (observation: Observation, frame: CapturedFrame),
                               cellThreshold: Int = 10) -> Bool {
        guard a.observation.windowID == b.observation.windowID, a.observation.displayGeneration == b.observation.displayGeneration,
              a.observation.desktopContext == b.observation.desktopContext else { return true }
        if a.frame.jpegData == b.frame.jpegData { return false }
        guard let ga = lumaGrid(a.frame.jpegData), let gb = lumaGrid(b.frame.jpegData) else { return true }
        return zip(ga, gb).contains { abs(Int($0) - Int($1)) > cellThreshold }
    }
}

// MARK: - Realtime Dialect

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
    private var waiters: [CheckedContinuation<String, Error>] = []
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

    public func close() {
        let reader = lock.withLock { () -> Task<Void, Never>? in defer { pump = nil }; return pump }
        reader?.cancel()
        inner.close()
        deliver(.failure(LiveWebSocketTransportError.closed))
    }

    public func send(text: String) async throws {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else { return try await inner.send(text: text) }
        for event in translate(type: type, obj) {
            try await inner.send(text: Self.encode(event))
        }
    }

    public var handshakeStatus: Int? { inner.handshakeStatus }

    public func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let ready: Result<String, Error>? = lock.withLock {
                if !inbox.isEmpty { return inbox.removeFirst() }
                waiters.append(cont)
                return nil
            }
            if let ready { cont.resume(with: ready) }
        }
    }

    private func deliver(_ result: Result<String, Error>) {
        let waiter: CheckedContinuation<String, Error>? = lock.withLock {
            if !waiters.isEmpty { return waiters.removeFirst() }
            inbox.append(result)
            return nil
        }
        waiter?.resume(with: result)
    }

    // MARK: Outgoing

    func translate(type: String, _ obj: [String: Any]) -> [[String: Any]] {
        switch type {
        case "response.create":
            var out = ((obj["input"] as? [[String: Any]]) ?? []).flatMap(Self.items)
            if (obj["generate"] as? Bool) == false {
                let id = lock.withLock { () -> String in preloadCount += 1; return "rt_preload_\(preloadCount)" }
                injectSynthetic([
                    ["type": "response.created", "response": ["id": id, "status": "in_progress"]],
                    ["type": "response.completed", "response": ["id": id, "status": "completed", "output": []]],
                ])
                return out
            }
            if (obj["commit_audio"] as? Bool) == true {
                out.append(["type": "input_audio_buffer.commit"])
            }
            var create: [String: Any] = ["type": "response.create"]
            if let instructions = obj["instructions"] as? String, instructions != sessionSource["instructions"] as? String {
                create["response"] = ["instructions": instructions]
            }
            out.append(create)
            return out
        case "response.steer":
            return ((obj["input"] as? [[String: Any]]) ?? []).flatMap(Self.items)
        default:
            return [obj]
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
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

import Foundation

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

    /// One log line, or nil until the first action is done.
    public var logLine: String? {
        guard firstActionDoneNS != nil else { return nil }
        let start = speechEndNS ?? submitNS
        return "turn mode=\(mode) preload=\(preload) vad=\(endpointMS.map(String.init) ?? "-")ms"
            + " speech_end→final=\(elapsedMS(speechEndNS, finalTranscriptNS))ms"
            + " final→first_tool=\(elapsedMS(finalTranscriptNS ?? submitNS, firstToolCallNS))ms"
            + " first_tool→action_done=\(elapsedMS(firstToolCallNS, firstActionDoneNS))ms"
            + " total=\(elapsedMS(start, firstActionDoneNS))ms"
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

    /// `next` is the tool the model called next, or "done".
    public func logLine(nextNS: UInt64, next: String) -> String {
        let capture = capturedNS == nil ? "skipped" : "\(elapsedMS(doneNS, capturedNS))ms jpeg=\((jpegBytes ?? 0) / 1024)KB"
        return String(format: "step %@ actions=%d action=%.0fms", kind, actions, actionMS)
            + " capture=\(capture) sent=+\(elapsedMS(capturedNS ?? doneNS, sentNS))ms model=\(elapsedMS(sentNS, nextNS))ms"
            + " total=\(elapsedMS(doneNS, nextNS))ms next=\(next)"
    }
}

/// Milliseconds from `a` to `b` for a log line, or a dash when either never happened.
private func elapsedMS(_ a: UInt64?, _ b: UInt64?) -> String {
    guard let a, let b, b >= a else { return "-" }
    return String(format: "%.0f", Double(b - a) / 1e6)
}

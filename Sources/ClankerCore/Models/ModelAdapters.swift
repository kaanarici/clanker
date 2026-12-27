import CoreGraphics
import Foundation

// MARK: - Model Adapter Protocol & Capability Matrix

public protocol LiveModelAdapter: AnyObject, Sendable {
    var configuration: ModelConfiguration { get }

    func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void)
    func warmUp() async
    func submitInstruction(
        _ instruction: String,
        observation: Observation,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async
    func submitToolOutput(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async
    func cancelInFlight(steeringRevision: UInt64) async
    func silenceImmediately()
    func disconnect() async
}

public extension LiveModelAdapter {
    func silenceImmediately() {}
}

/// Appends the pointed-at coordinate note when a spoken request includes a deictic crop ("this one").
func deicticPromptSuffix(
    _ crop: DeicticCropAttachment?,
    pixels: Bool = false,
    imageSize: CGSize? = nil,
    observation: Observation? = nil
) -> String {
    guard let d = crop else { return "" }
    let size = pixels ? (imageSize ?? observation?.transform.imagePixelSize ?? CGSize(width: 1, height: 1)) : CGSize(width: 1, height: 1)
    let prec = pixels ? 0 : 3
    return String(format: "\n(\"%@\" points at x=%.*f y=%.*f; the crop shows that spot.)",
                  d.phrase, prec, d.normalizedPoint.x * size.width, prec, d.normalizedPoint.y * size.height)
}

/// Shared lifecycle and recovery surface adopted by all live network model adapters
/// (persistent OpenAI Responses WebSocket and streaming HTTP providers).
public protocol LiveModelLifecycle: LiveModelAdapter {
    var isBusy: Bool { get }
    var hasUnsentTurn: Bool { get }
    var budget: LiveBudget? { get set }

    var onConnectionReset: (@Sendable (String) -> Void)? { get set }
    var onTaskFinished: (@Sendable () -> Void)? { get set }
    var onAuthRejected: (@Sendable () -> Void)? { get set }
    var onDisconnected: (@Sendable () -> Void)? { get set }
    var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)? { get set }
    var onReplyLatency: (@Sendable (Double) -> Void)? { get set }
    var onToolCallStarted: (@Sendable () -> Void)? { get set }
    var onToolCallReady: (@Sendable (String) -> Void)? { get set }
    var onOutputsSent: (@Sendable () -> Void)? { get set }

    func laterActions(after callID: String, all: Bool, timeoutMS: Int) async -> [String]
    /// Starts the conversation over: it grew too long for the model. False when there was nothing before this request.
    func forgetConversation() -> Bool
    func answerPendingCalls(
        _ json: String,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async
    func resendUnsent() async -> Bool
    func reconnect(timeoutMS: Int) async -> Bool
}

public extension LiveModelLifecycle {
    func laterActions(after callID: String, all: Bool = true) async -> [String] {
        await laterActions(after: callID, all: all, timeoutMS: 30_000)
    }

    func reconnect() async -> Bool {
        await reconnect(timeoutMS: 5_000)
    }
}

// MARK: - Adapter Errors

public enum ModelAdapterError: Error, LocalizedError, Equatable {
    case networkTransmissionDisabled
    case missingRuntimeAPIKey
    case invalidEndpointURL(String)
    case invalidPayload(String)
    case budgetExhausted(spentUSD: Double, capUSD: Double)

    public var errorDescription: String? {
        switch self {
        case .budgetExhausted(let spent, let cap):
            return String(format: "Live API budget reached: $%.2f of $%.2f spent.", spent, cap)
        case .networkTransmissionDisabled:
            return "Network transmission is disabled by default. Enable explicit consent in Settings to contact the model provider."
        case .missingRuntimeAPIKey:
            return "No runtime API key was supplied for this session."
        case .invalidEndpointURL(let url):
            return "Invalid model endpoint URL: \(url)"
        case .invalidPayload(let detail):
            return "Invalid request payload: \(detail)"
        }
    }
}

// MARK: - Terra Tools

public enum TerraToolName: String, CaseIterable, Sendable {
    case move, click, drag, scroll, type, key, ink, clear, confirm
    case cancelConfirm = "cancel_confirm"
    case look, wait, open, status
    /// Only lines of `act`.
    case window, menu
    case showWidget = "show_widget"
    case spawnHelper = "spawn_helper"
    case stopHelper = "stop_helper"
    case steerHelper = "steer_helper"
    /// A script of ordinary input, one action a line. Each line runs as its own tool; the call is answered once.
    case act

    var commandKind: CommandKind {
        switch self {
        case .move: return .move
        case .click: return .click
        case .drag: return .drag
        case .scroll: return .scroll
        case .type: return .text
        case .key: return .hotkey
        case .ink: return .ink
        case .clear: return .clearAnnotations
        case .confirm: return .confirm
        case .cancelConfirm: return .cancelConfirmation
        case .look: return .look
        case .wait: return .wait
        case .open: return .openApp
        case .window: return .placeWindow
        case .menu: return .menuCommand
        case .status: return .task
        case .showWidget: return .showWidget
        case .spawnHelper: return .spawnHelper
        case .stopHelper: return .stopHelper
        case .steerHelper: return .steerHelper
        case .act: return .task
        }
    }
}

/// Reads values out of function-call arguments while they are still streaming.
public enum PartialToolArgumentExtractor {
    /// Every complete `{...}` object seen so far inside the top-level array `key`, parsed.
    /// Pass `skipping` to avoid re-parsing objects already extracted on earlier streaming deltas.
    public static func extractCompletedObjects(named key: String, from partialJSON: String, skipping: Int = 0) -> [[String: Any]] {
        extractCompletedObjectsWithCount(named: key, from: partialJSON, skipping: skipping).objects
    }

    /// Like `extractCompletedObjects`, also returning total complete `{...}` objects scanned so
    /// streaming callers advance past malformed/rejected objects without re-scanning later items.
    static func extractCompletedObjectsWithCount(named key: String, from partialJSON: String, skipping: Int = 0) -> (objects: [[String: Any]], scanned: Int) {
        guard let valueStart = topLevelValueStart(named: key, in: partialJSON) else { return ([], 0) }
        let trimmed = partialJSON[valueStart...].drop(while: { $0.isWhitespace })
        guard trimmed.first == "[" else { return ([], 0) }
        var objects: [[String: Any]] = []
        var depth = 0
        var seen = 0
        var start: String.Index?
        var inString = false
        var escaped = false
        var idx = partialJSON.index(after: trimmed.startIndex)
        while idx < partialJSON.endIndex {
            let ch = partialJSON[idx]
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                if depth == 0 { start = idx }
                depth += 1
            } else if ch == "}" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0, let s = start {
                        start = nil
                        seen += 1
                        if seen > skipping, let obj = SafeJSON.object(Data(partialJSON[s...idx].utf8)) {
                            objects.append(obj)
                        }
                    }
                }
            } else if ch == "]" && depth == 0 {
                break
            }
            idx = partialJSON.index(after: idx)
        }
        return (objects, seen)
    }

    static func hasTopLevelKey(_ key: String, in json: String) -> Bool {
        topLevelValueStart(named: key, in: json) != nil
    }

    /// Index right after `:` for a top-level key in a JSON object, skipping nested objects and arrays.
    private static func topLevelValueStart(named key: String, in json: String) -> String.Index? {
        var idx = json.startIndex
        var depth = 0
        var inString = false
        var escaped = false
        var stringStart: String.Index?
        while idx < json.endIndex {
            let ch = json[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                    if depth == 1, let start = stringStart, json[start..<idx] == key {
                        var probe = json.index(after: idx)
                        while probe < json.endIndex && json[probe].isWhitespace { probe = json.index(after: probe) }
                        if probe < json.endIndex && json[probe] == ":" {
                            return json.index(after: probe)
                        }
                    }
                    stringStart = nil
                }
            } else if ch == "\"" {
                inString = true
                stringStart = json.index(after: idx)
            } else if ch == "{" || ch == "[" {
                depth += 1
            } else if ch == "}" || ch == "]" {
                depth -= 1
            }
            idx = json.index(after: idx)
        }
        return nil
    }

    /// A top-level numeric field (e.g. `"x": 0.72`) once it is terminated by `,`, `}`, `]` or whitespace.
    public static func extractNumber(named key: String, from partialJSON: String) -> Double? {
        guard let valueStart = topLevelValueStart(named: key, in: partialJSON) else { return nil }
        var numStr = ""
        for ch in partialJSON[valueStart...].drop(while: { $0.isWhitespace }) {
            if ch.isNumber || "-+.eE".contains(ch) {
                numStr.append(ch)
            } else if ",}]".contains(ch) || ch.isWhitespace {
                return Double(numStr)?.within(ToolCallStream.largest)
            } else {
                return nil
            }
        }
        return nil
    }

    /// A complete or partial top-level string value for `key`, unescaped (including `\uXXXX` escapes).
    public static func extractPartialString(named key: String, from partialJSON: String) -> (value: String, isComplete: Bool)? {
        guard let valueStart = topLevelValueStart(named: key, in: partialJSON) else { return nil }
        let trimmed = partialJSON[valueStart...].drop(while: { $0.isWhitespace })
        guard trimmed.first == "\"" else { return nil }
        var out = ""
        var idx = trimmed.index(after: trimmed.startIndex)
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if ch == "\"" { return (out, true) }
            if ch == "\\" {
                let escIdx = trimmed.index(after: idx)
                guard escIdx < trimmed.endIndex else { return (out, false) }
                let esc = trimmed[escIdx]
                switch esc {
                case "n": out.append("\n"); idx = trimmed.index(after: escIdx)
                case "r": out.append("\r"); idx = trimmed.index(after: escIdx)
                case "t": out.append("\t"); idx = trimmed.index(after: escIdx)
                case "b": out.append("\u{08}"); idx = trimmed.index(after: escIdx)
                case "f": out.append("\u{0C}"); idx = trimmed.index(after: escIdx)
                case "u":
                    let hexStart = trimmed.index(after: escIdx)
                    guard let hexEnd = trimmed.index(hexStart, offsetBy: 4, limitedBy: trimmed.endIndex) else {
                        return (out, false)
                    }
                    guard let unit = UInt16(trimmed[hexStart..<hexEnd], radix: 16) else {
                        out.append(esc); idx = trimmed.index(after: escIdx); continue
                    }
                    if (0xD800...0xDBFF).contains(unit) {
                        guard let pairEnd = trimmed.index(hexEnd, offsetBy: 6, limitedBy: trimmed.endIndex) else {
                            return (out, false)
                        }
                        let pairPrefixEnd = trimmed.index(hexEnd, offsetBy: 2)
                        if trimmed[hexEnd..<pairPrefixEnd] == "\\u",
                           let low = UInt16(trimmed[pairPrefixEnd..<pairEnd], radix: 16),
                           (0xDC00...0xDFFF).contains(low),
                           let scalar = UnicodeScalar(0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(low - 0xDC00)) {
                            out.append(Character(scalar))
                            idx = pairEnd
                            continue
                        }
                    } else if let scalar = UnicodeScalar(unit) {
                        out.append(Character(scalar))
                    }
                    idx = hexEnd
                default:
                    out.append(esc); idx = trimmed.index(after: escIdx)
                }
            } else {
                out.append(ch)
                idx = trimmed.index(after: idx)
            }
        }
        return (out, false)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

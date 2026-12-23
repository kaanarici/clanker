import CoreGraphics
import Foundation

// MARK: - Model Adapter Protocol & Capability Matrix

public struct ProviderCapabilityReport: Equatable, Codable, Sendable {
    public let provider: ModelProviderKind
    public let modelID: String
    public let supportsLowReasoningEffort: Bool
    public let supportsFastServiceTier: Bool
    public let supportsPersistentWebSocket: Bool
    public let supportsMidTurnSteer: Bool
    public let supportsStreamedToolArguments: Bool
    public let supportsSpeechOutput: Bool
    public let summary: String
}

public protocol LiveModelAdapter: AnyObject, Sendable {
    var configuration: ModelConfiguration { get }
    var connectionHealth: ConnectionHealth { get }
    var capabilityReport: ProviderCapabilityReport { get }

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

/// Shared lifecycle, telemetry, and recovery surface adopted by all live network model adapters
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
        }
    }
}

// MARK: - Terra Tools

public enum TerraToolName: String, CaseIterable, Sendable {
    case move, click, drag, scroll, type, key, ink, clear, confirm
    case cancelConfirm = "cancel_confirm"
    case look, wait, open, status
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
    /// Every complete `{...}` object seen so far inside the array `key`, parsed.
    public static func extractCompletedObjects(named key: String, from partialJSON: String) -> [[String: Any]] {
        guard let keyRange = partialJSON.range(of: "\"\(key)\""),
              let open = partialJSON[keyRange.upperBound...].firstIndex(of: "[")
        else { return [] }
        var objects: [[String: Any]] = []
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false
        var idx = partialJSON.index(after: open)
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
                depth -= 1
                if depth == 0, let s = start,
                   let obj = try? JSONSerialization.jsonObject(with: Data(partialJSON[s...idx].utf8)) as? [String: Any] {
                    objects.append(obj)
                }
            } else if ch == "]" && depth == 0 {
                break
            }
            idx = partialJSON.index(after: idx)
        }
        return objects
    }

    /// A numeric field (e.g. `"x": 0.72`) once it is terminated by `,`, `}`, `]` or whitespace.
    public static func extractNumber(named key: String, from partialJSON: String) -> Double? {
        guard let keyRange = partialJSON.range(of: "\"\(key)\"") else { return nil }
        let afterKey = partialJSON[keyRange.upperBound...]
        guard let colon = afterKey.firstIndex(of: ":") else { return nil }
        var numStr = ""
        for ch in afterKey[afterKey.index(after: colon)...].drop(while: { $0.isWhitespace }) {
            if ch.isNumber || "-+.eE".contains(ch) {
                numStr.append(ch)
            } else if ",}]".contains(ch) || ch.isWhitespace {
                return Double(numStr)
            } else {
                return nil
            }
        }
        return nil
    }

    /// A complete or partial string value for `key`, unescaped.
    public static func extractPartialString(named key: String, from partialJSON: String) -> (value: String, isComplete: Bool)? {
        guard let keyRange = partialJSON.range(of: "\"\(key)\"") else { return nil }
        let afterKey = partialJSON[keyRange.upperBound...]
        guard let colon = afterKey.firstIndex(of: ":") else { return nil }
        let trimmed = afterKey[afterKey.index(after: colon)...].drop(while: { $0.isWhitespace })
        guard trimmed.first == "\"" else { return nil }
        var out = ""
        var escaped = false
        for ch in trimmed.dropFirst() {
            if escaped {
                switch ch {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                default: out.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                return (out, true)
            } else {
                out.append(ch)
            }
        }
        return (out, false)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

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

    func laterActions(after callID: String, timeoutMS: Int) async -> [String]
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
    func laterActions(after callID: String) async -> [String] {
        await laterActions(after: callID, timeoutMS: 2_000)
    }

    func reconnect() async -> Bool {
        await reconnect(timeoutMS: 5_000)
    }
}

// MARK: - Practice Target Regions (Normalized [0, 1] in Practice Studio)

public enum PracticeFixtureTargets {
    /// Normalized bounding rects inside the interactive Practice Studio canvas (top-left origin).
    public static let exportButton = CGRect(x: 0.67, y: 0.085, width: 0.145, height: 0.095)
    public static let saveDraftButton = CGRect(x: 0.505, y: 0.085, width: 0.145, height: 0.095)
    public static let shareSendButton = CGRect(x: 0.835, y: 0.085, width: 0.13, height: 0.095)
    public static let noteEditorArea = CGRect(x: 0.28, y: 0.28, width: 0.66, height: 0.42)
    public static let calendarStandupCard = CGRect(x: 0.04, y: 0.34, width: 0.20, height: 0.16)
    public static let calendarCritiqueCard = CGRect(x: 0.04, y: 0.54, width: 0.20, height: 0.16)

    public static func circlePoints(around rect: CGRect, padding: CGFloat = 0.014, segments: Int = 24) -> [CGPoint] {
        let padded = rect.insetBy(dx: -padding, dy: -padding)
        return InkPenPhysics.ellipseControlPoints(in: padded, segments: segments)
    }
}

// MARK: - Offline Rehearsal & Interactive Steering Adapter (Zero Network, Zero Spend)

public final class RehearsalScriptAdapter: LiveModelAdapter, @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var configuration: ModelConfiguration
    public private(set) var connectionHealth: ConnectionHealth = .offlineRehearsal

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    private var activeTask: Task<Void, Never>?
    private var nextSeq: UInt64 = 1
    private var currentSteeringRevision: UInt64 = 0
    /// Configurable inter-delta delay (ms) to simulate realistic incremental token streaming.
    public var deltaIntervalMS: UInt64

    public init(
        configuration: ModelConfiguration = .defaultOfflineRehearsal,
        deltaIntervalMS: UInt64 = 24
    ) {
        self.configuration = configuration
        self.deltaIntervalMS = deltaIntervalMS
    }

    public var capabilityReport: ProviderCapabilityReport {
        ProviderCapabilityReport(
            provider: .offlineRehearsal,
            modelID: configuration.modelID,
            supportsLowReasoningEffort: true,
            supportsFastServiceTier: true,
            supportsPersistentWebSocket: false,
            supportsMidTurnSteer: true,
            supportsStreamedToolArguments: true,
            supportsSpeechOutput: false,
            summary: configuration.provider.capabilityDisclosure
        )
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    public func warmUp() async {}

    public func submitToolOutput(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {}

    public func cancelInFlight(steeringRevision: UInt64) async {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            currentSteeringRevision = steeringRevision
            let t = activeTask
            activeTask = nil
            return t
        }
        taskToCancel?.cancel()
    }

    public func disconnect() async {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            let t = activeTask
            activeTask = nil
            return t
        }
        taskToCancel?.cancel()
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
        await cancelInFlight(steeringRevision: steeringRevision)

        let lower = instruction.lowercased()
        let task = Task { [weak self] in
            guard let self else { return }

            if lower.contains("clear") {
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: "clear-\(steeringRevision)",
                        op: .ready,
                        kind: .clearAnnotations,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration
                    )
                )
                return
            }

            if lower.contains("send") || lower.contains("share") || lower.contains("delete") {
                let targetRect = PracticeFixtureTargets.shareSendButton
                let center = CGPoint(x: targetRect.midX, y: targetRect.midY)
                self.emitTaskTitle(
                    "Preparing external action",
                    obs: observation,
                    rev: steeringRevision,
                    dispGen: displayGeneration,
                    ns: connectionNamespace
                )
                await self.streamCircle(
                    commandID: "ink-send-\(steeringRevision)",
                    rect: targetRect,
                    colorHex: "#F59E0B",
                    label: "Share & Send (requires review)",
                    obs: observation,
                    rev: steeringRevision,
                    dispGen: displayGeneration,
                    ns: connectionNamespace
                )
                guard !Task.isCancelled else { return }
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: "confirm-send-\(steeringRevision)",
                        op: .ready,
                        kind: .click,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration,
                        payload: CommandPayload(
                            points: [center],
                            normalizedCoordinates: true,
                            elementToken: observation.elementToken ?? "btn-share-send",
                            targetLabel: "Send Report",
                            requiresReview: true,
                            reviewSummary: "Click \"Share & Send\" to send the current draft externally?"
                        )
                    )
                )
                return
            }

            if lower.contains("type") || lower.contains("write") {
                let textToType: String
                if let range = instruction.range(of: "type ", options: .caseInsensitive) {
                    textToType = String(instruction[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    textToType = "Launch checklist verified on macOS 27."
                }
                let editorCenter = CGPoint(x: PracticeFixtureTargets.noteEditorArea.midX, y: PracticeFixtureTargets.noteEditorArea.midY)
                self.emitTaskTitle(
                    "Typing into draft",
                    obs: observation,
                    rev: steeringRevision,
                    dispGen: displayGeneration,
                    ns: connectionNamespace
                )
                let cmdID = "type-\(steeringRevision)"
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: cmdID,
                        op: .begin,
                        kind: .text,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration,
                        payload: CommandPayload(
                            points: [editorCenter],
                            normalizedCoordinates: true,
                            text: "",
                            elementToken: observation.elementToken ?? "editor-draft",
                            targetLabel: "Draft Note",
                            beginsTyping: true
                        )
                    )
                )
                try? await Task.sleep(nanoseconds: self.deltaIntervalMS * 1_000_000)
                guard !Task.isCancelled else { return }
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: cmdID,
                        op: .ready,
                        kind: .text,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration,
                        payload: CommandPayload(
                            points: [editorCenter],
                            normalizedCoordinates: true,
                            text: textToType,
                            elementToken: observation.elementToken ?? "editor-draft",
                            targetLabel: "Draft Note",
                            beginsTyping: true
                        )
                    )
                )
                return
            }

            if lower.contains("click") {
                let isSave = lower.contains("save") || lower.contains("draft") || lower.contains("other")
                let targetRect = isSave ? PracticeFixtureTargets.saveDraftButton : PracticeFixtureTargets.exportButton
                let label = isSave ? "Save Draft" : "Export PDF"
                let center = deicticCrop?.normalizedPoint ?? CGPoint(x: targetRect.midX, y: targetRect.midY)
                self.emitTaskTitle(
                    "Clicking \(label)",
                    obs: observation,
                    rev: steeringRevision,
                    dispGen: displayGeneration,
                    ns: connectionNamespace
                )
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: "move-\(steeringRevision)",
                        op: .ready,
                        kind: .move,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration,
                        payload: CommandPayload(points: [center], normalizedCoordinates: true, targetLabel: label)
                    )
                )
                try? await Task.sleep(nanoseconds: self.deltaIntervalMS * 2 * 1_000_000)
                guard !Task.isCancelled else { return }
                self.emit(
                    CommandUpdate(
                        connectionNamespace: connectionNamespace,
                        sequenceID: self.takeSeq(),
                        commandID: "click-\(steeringRevision)",
                        op: .ready,
                        kind: .click,
                        sourceFrameID: observation.frameID,
                        inputVideoCaptureNTPMilliseconds: observation.captureNTPMS,
                        steeringRevision: steeringRevision,
                        displayGeneration: displayGeneration,
                        payload: CommandPayload(
                            points: [center],
                            normalizedCoordinates: true,
                            elementToken: observation.elementToken ?? (isSave ? "btn-save-draft" : "btn-export-pdf"),
                            targetLabel: label
                        )
                    )
                )
                return
            }

            let isOtherOrSave = lower.contains("other") || lower.contains("save") || lower.contains("draft")
            let isCalendar = lower.contains("calendar") || lower.contains("standup") || lower.contains("critique")

            let rect: CGRect
            let color: String
            let label: String
            let taskTitle: String
            if let deictic = deicticCrop {
                rect = CGRect(
                    x: max(0, deictic.normalizedPoint.x - 0.07),
                    y: max(0, deictic.normalizedPoint.y - 0.05),
                    width: 0.14,
                    height: 0.10
                )
                color = "#3B82F6"
                label = "Pointed target"
                taskTitle = "Circling pointed target"
            } else if isCalendar {
                let critique = lower.contains("critique")
                rect = critique ? PracticeFixtureTargets.calendarCritiqueCard : PracticeFixtureTargets.calendarStandupCard
                color = "#6366F1"
                label = critique ? "Design Critique · 2:00 PM" : "Team Standup · 10:30 AM"
                taskTitle = critique ? "Circling Design Critique" : "Circling Team Standup"
            } else if isOtherOrSave {
                rect = PracticeFixtureTargets.saveDraftButton
                color = "#10B981"
                label = "Save Draft"
                taskTitle = "Circling Save Draft"
            } else {
                rect = PracticeFixtureTargets.exportButton
                color = "#3B82F6"
                label = "Export PDF"
                taskTitle = "Circling Export PDF"
            }

            self.emitTaskTitle(taskTitle, obs: observation, rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace)
            await self.streamCircle(
                commandID: "circle-\(steeringRevision)-\(isOtherOrSave ? "save" : "export")",
                rect: rect,
                colorHex: color,
                label: label,
                obs: observation,
                rev: steeringRevision,
                dispGen: displayGeneration,
                ns: connectionNamespace
            )
        }

        lock.withLock { activeTask = task }
    }

    private func streamCircle(
        commandID: String,
        rect: CGRect,
        colorHex: String,
        label: String,
        obs: Observation,
        rev: UInt64,
        dispGen: UInt64,
        ns: UInt64
    ) async {
        let allPoints = PracticeFixtureTargets.circlePoints(around: rect, padding: 0.015, segments: 32)
        let style = InkStyle(colorHex: colorHex, strokeWidth: 4.2, opacity: 0.94, smoothing: 0.44, speedMultiplier: 1.0)
        let chunkSize = 5
        var idx = 0

        while idx < allPoints.count {
            if Task.isCancelled { return }
            let end = min(allPoints.count, idx + chunkSize)
            let slice = Array(allPoints[idx..<end])
            let op: CommandUpdateOp = idx == 0 ? .begin : .delta

            emit(
                CommandUpdate(
                    connectionNamespace: ns,
                    sequenceID: takeSeq(),
                    commandID: commandID,
                    op: op,
                    kind: .circle,
                    sourceFrameID: obs.frameID,
                    inputVideoCaptureNTPMilliseconds: obs.captureNTPMS,
                    steeringRevision: rev,
                    displayGeneration: dispGen,
                    payload: CommandPayload(
                        points: slice,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: style,
                        labelText: idx == 0 ? label : nil,
                        targetLabel: label
                    )
                )
            )

            idx = end
            if idx < allPoints.count && deltaIntervalMS > 0 {
                try? await Task.sleep(nanoseconds: deltaIntervalMS * 1_000_000)
            }
        }

        guard !Task.isCancelled else { return }
        emit(
            CommandUpdate(
                connectionNamespace: ns,
                sequenceID: takeSeq(),
                commandID: commandID,
                op: .ready,
                kind: .circle,
                sourceFrameID: obs.frameID,
                inputVideoCaptureNTPMilliseconds: obs.captureNTPMS,
                steeringRevision: rev,
                displayGeneration: dispGen,
                payload: CommandPayload(
                    points: [],
                    normalizedCoordinates: true,
                    inkKind: .circle,
                    inkStyle: style,
                    labelText: label,
                    targetLabel: label
                )
            )
        )

        let labelAnchor = CGPoint(x: rect.midX, y: min(0.95, rect.maxY + 0.045))
        emit(
            CommandUpdate(
                connectionNamespace: ns,
                sequenceID: takeSeq(),
                commandID: "\(commandID)-label",
                op: .ready,
                kind: .label,
                sourceFrameID: obs.frameID,
                inputVideoCaptureNTPMilliseconds: obs.captureNTPMS,
                steeringRevision: rev,
                displayGeneration: dispGen,
                payload: CommandPayload(
                    points: [labelAnchor],
                    normalizedCoordinates: true,
                    inkKind: .label,
                    labelText: label
                )
            )
        )
    }

    private func emitTaskTitle(_ title: String, obs: Observation, rev: UInt64, dispGen: UInt64, ns: UInt64) {
        emit(
            CommandUpdate(
                connectionNamespace: ns,
                sequenceID: takeSeq(),
                commandID: "task-\(rev)-\(takeSeq())",
                op: .ready,
                kind: .task,
                sourceFrameID: obs.frameID,
                inputVideoCaptureNTPMilliseconds: obs.captureNTPMS,
                steeringRevision: rev,
                displayGeneration: dispGen,
                payload: CommandPayload(taskTitle: title)
            )
        )
    }

    private func takeSeq() -> UInt64 {
        lock.withLock {
            let s = nextSeq
            nextSeq += 1
            return s
        }
    }

    private func emit(_ update: CommandUpdate) {
        let handler = lock.withLock { onUpdate }
        handler?(update)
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

// MARK: - Persistent OpenAI Responses WebSocket Adapter

/// One persistent Responses WebSocket to Terra. Warms up with `generate: false`, chains turns with
/// `previous_response_id`, streams tool arguments into `CommandUpdate`s, and steers with `response.steer`.
/// Terra never sees frame ids: every call is stamped with the screenshot it was grounded on.
public final class OpenAIResponsesWebSocketAdapter: LiveModelLifecycle, @unchecked Sendable {
    public struct SteerFailureInfo: Equatable, Sendable {
        public let code: String
        public let message: String
    }

    /// The turn a tool call belongs to: steering revision, display generation, connection and screenshot.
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

    /// One response's function calls. Their outputs go back together in one `response.create`.
    struct Batch {
        var callIDs: [String] = []
        var tools: [String: TerraToolName] = [:]
        var outputs: [String: [String: Any]] = [:]
        var finished = false
    }

    public static let instructions = """
    You are Computah Live, a silent macOS agent. You act only through tools and never reply in text.
    Each turn you get a screenshot of one display and a desk map.
    The desk map lists every display (name, id, rotation, where it sits relative to the others) and its windows front to back.
    The screenshot shows the display marked "shown". "composer" marks where the user typed; "cursor" marks their pointer.
    Coordinates are x and y from 0 to 1, measured from the top-left corner of that screenshot.
    With several displays, call look with a display id to switch the screenshot. Coordinates then refer to that display.
    click, drag and scroll act in the background on the window that is on top at that point; type and key go to the window you last clicked.
    To open or switch to an app, call open with its name. Prefer a running app matching the user's request (e.g. a running [browser] instead of launching Safari). To switch between windows of the app you are in, click the window with focus=true. cmd+tab is not available.
    Read the desk map before acting: it lists running apps, the frontmost app, keyboard focus, every display and its windows.
    ctrl+left or ctrl+right switches Spaces on the display you are looking at. cmd+w closes; cmd+c and cmd+v copy and paste.
    There are no pinch or rotate gestures: zoom with cmd+= and cmd+- (cmd+0 resets) or the app's zoom controls.
    \(chainingInstruction)
    move, ink and clear only draw on the overlay and never touch apps.
    To open something that is visible on screen (a link, result, button or tab), click it. Type only into fields.
    Write a label only when the user asks for something written or drawn, when you must ask the user something, or when you can't do what was asked. Never narrate progress and never label routine steps. To answer a question about the screen, write one short label near the thing it is about, with nothing behind it.
    Draw a panel, a rect or a filled shape only when the user asks for one; never put one behind a label otherwise. At the start of a new turn, clear any past-turn labels or drawings (by id, from the desk map) that no longer add to the conversation, and keep only what the user wants kept.
    One ink call takes many strokes. Give a drawing an id when you may change it later (a score, a counter, a checklist). To change it, send it again with that id and only what changes: it is edited in place and stays put unless you give points. Set width for thick lines. Use ink shape "frost" with [[x1,y1],[x2,y2]] to spotlight a target; use show_widget with native SwiftUI blocks (metric, chart, slider, toggle, picker, checklist, actions, or html for custom SVG) for interactive visuals; use spawn_helper for an independent parallel task.
    For a task of more than a step or two, first set a short title for it.
    Call wait when something is loading.
    Before anything destructive or external (send, post, delete, buy, publish, transfer), call confirm on its own with a short label.
    Go ahead only if it returns approved. A timeout or cancel means stop and do not retry.
    The user may add to or change the task while you work; decide whether to continue, extend or redo.
    If an action is refused, read the reason and try another way. Do not repeat it unchanged.
    Stop calling tools only when the latest screenshot shows the task is done.
    """

    /// Several predictable actions go in one reply; only the last result carries a screenshot.
    public static let chainingInstruction = "Save round trips: to fill a field, call type once with the field's x, y and submit=true when return should follow "
        + "(click, typing and return in one call). For an address bar: key cmd+l, then type with submit=true. "
        + "You may also call several tools in one reply when you can predict each result; they run in order, only the last one returns "
        + "a fresh screenshot, and if one fails the rest are skipped. Predictable key presses (moves in a game, arrows through a list) go in one key call as a comma-separated run. "
        + "Act one step at a time only when you can't predict what the screen will show next."

    /// Tools whose result normally carries a fresh screenshot.
    public static let screenshotTools: Set<TerraToolName> = [.click, .drag, .scroll, .type, .key, .open, .look, .wait]

    /// Added for the native-audio model, which hears the user instead of reading their words.
    public static let nativeAudioInstructions = """
    The user talks to you directly: their speech is the task. A screenshot and desk map arrive when they start speaking, and again if the screen changes.
    Never answer out loud or in text; act only through tools.
    """

    /// The instructions this adapter sends: Terra's, plus the native-audio note for the Realtime model.
    public let instructions: String

    private static func tool(_ name: TerraToolName, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        [
            "type": "function",
            "name": name.rawValue,
            "description": description,
            "parameters": ["type": "object", "properties": props, "required": required, "additionalProperties": false] as [String: Any]
        ]
    }

    /// Tool definitions in a fixed order so the prompt prefix caches.
    public static var toolSchemas: [[String: Any]] { toolSchemas(includeHelpers: true) }

    public static func toolSchemas(includeHelpers: Bool) -> [[String: Any]] {
        let num: [String: Any] = ["type": "number"]
        let str: [String: Any] = ["type": "string"]
        let xy: [String: Any] = ["x": num, "y": num]
        var list: [[String: Any]] = [
            tool(.move, "Move your pointer to a point. It only draws.", xy, required: ["x", "y"]),
            tool(.click, "Click a point.", xy.merging([
                "button": ["type": "string", "enum": ["left", "right"]],
                "count": ["type": "integer", "description": "2 for a double click"],
                "focus": ["type": "boolean", "description": "true to bring that window's app to the front, to switch to it"]
            ]) { $1 }, required: ["x", "y"]),
            tool(.drag, "Drag from x, y to to_x, to_y.", xy.merging(["to_x": num, "to_y": num]) { $1 }, required: ["x", "y", "to_x", "to_y"]),
            tool(.scroll, "Scroll at a point.", xy.merging([
                "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "amount": ["type": "number", "description": "Lines, default 3"]
            ]) { $1 }, required: ["x", "y", "direction"]),
            tool(.type, "Type text. With x, y it clicks that field first; otherwise it types into the window you last clicked. submit=true presses return after.",
                 xy.merging(["text": str, "submit": ["type": "boolean"]]) { $1 }, required: ["text"]),
            tool(.key, "Press keys in the focused app, e.g. cmd+c, return, escape. Several comma-separated keys (left,down,left) play back to back, up to 30.", ["keys": str], required: ["keys"]),
            tool(.ink, "Draw strokes or spotlights on the overlay, played one after another. points is [[x, y], ...]. frost takes two corners [[x1,y1],[x2,y2]] (or one center point) to frost the screen around a sharp target. An arrow runs from its first point to its last. label writes a glass callout tethered to its first point. eraser rubs out ink along its points. Give a stroke an id to change it later: a stroke with an id already on screen edits that drawing in place, keeping whatever you leave out (no points keeps it where it is).", [
                "strokes": ["type": "array", "items": [
                    "type": "object",
                    "properties": [
                        "shape": ["type": "string", "enum": ["circle", "line", "rect", "arrow", "highlight", "frost", "label", "eraser"]],
                        "points": ["type": "array", "items": ["type": "array", "items": num]],
                        "id": ["type": "string", "description": "short name, e.g. score"],
                        "text": str,
                        "size": ["type": "number", "description": "label text size in points (default 17; 28+ for headings)"],
                        "color": ["type": "string", "description": "#RRGGBB"],
                        "style": ["type": "string", "enum": ["light", "dark", "plain"], "description": "label only: light = white pill (default), dark = dark glass pill, plain = bare text"],
                        "width": ["type": "number", "description": "line thickness in points (default 4)"],
                        "fill": ["type": "string", "description": "#RRGGBB to fill a rect or circle"]
                    ],
                    "required": ["shape"],
                    "additionalProperties": false
                ] as [String: Any]]
            ], required: ["strokes"]),
            tool(.clear, "Remove drawings, spotlights, or widgets: the ids listed under Drawings in the desk map, or every drawing on one display, or all=true only when the user asks to clear everything. Anything not named stays.", [
                "ids": ["type": "array", "items": str],
                "display": ["type": "integer"],
                "all": ["type": "boolean"]
            ]),
            tool(.confirm, "Ask the user to approve a risky action with a pressed-well ring. Returns approved, cancelled or timeout.", xy.merging([
                "label": str,
                "width": ["type": "number", "description": "optional target button width in normalized 0..1 units"],
                "height": ["type": "number", "description": "optional target button height in normalized 0..1 units"]
            ]) { $1 }, required: ["label"]),
            tool(.cancelConfirm, "Withdraw the waiting confirm."),
            tool(.look, "Switch the screenshot to another display.", ["display": ["type": "integer"]], required: ["display"]),
            tool(.wait, "Wait, then get a fresh screenshot.", ["seconds": num], required: ["seconds"]),
            tool(.status, "Set the short task title shown to the user, e.g. Play 2048.", ["title": str], required: ["title"]),
            tool(.open, "Open an app, or switch to it if it is already running (even on another desktop/Space), and bring it to the front. Prefer a running app matching the user's request (e.g. an open [browser] instead of Safari); generic names like 'browser' also resolve to the running browser.", ["app": ["type": "string", "description": "App name as listed under Running apps (or a category like 'browser')"]], required: ["app"]),
            tool(.showWidget, "Show an interactive Liquid Glass card on screen using native macOS SwiftUI blocks. Prefer rich structured blocks (metric, checklist, chart, slider, toggle, picker, actions) instead of plain text paragraphs, and reuse the same id when updating an existing card so cards never stack. Remove widgets with clear(ids:).", xy.merging([
                "id": ["type": "string", "description": "stable id to update an existing widget in place (always reuse when refreshing)"],
                "title": ["type": "string", "description": "short title shown in the glass header"],
                "blocks": ["type": "array", "description": "native SwiftUI blocks rendered live as they stream; prefer metric + checklist/chart/controls over plain text walls. Each object has kind (metric|chart|slider|toggle|picker|checklist|text|actions|html): metric{label,value,badge}, checklist{items:[{text,done}]}, chart{style,points:[{x,y}]}, slider{id,label,min,max,step,value,format}, toggle{id,label,value}, picker{id,label,options,value}, actions{buttons:[{id,label,prominent}]}, text{text,icon}", "items": ["type": "object", "additionalProperties": true]],
                "html": ["type": "string", "description": "optional self-contained HTML/SVG/JS fallback when blocks alone aren't enough"],
                "width": ["type": "number", "description": "card width in points (240..720, default 390)"],
                "height": ["type": "number", "description": "card height in points (150..600, default 300)"]
            ]) { $1 }, required: ["title", "x", "y"])
        ]
        if includeHelpers {
            list.append(tool(.spawnHelper, "Launch a parallel helper agent with its own tinted cursor shard for an independent task. Returns helper_id and color immediately.", [
                "name": ["type": "string", "description": "short 1-2 word tag shown beside its cursor, e.g. Flights"],
                "task": ["type": "string", "description": "self-contained task for the helper agent"]
            ], required: ["name", "task"]))
            list.append(tool(.stopHelper, "Cancel a running helper agent by its helper_id or name.", [
                "helper_id": str
            ], required: ["helper_id"]))
            list.append(tool(.steerHelper, "Send a follow-up instruction to a running helper agent by name or helper_id.", [
                "name": ["type": "string", "description": "helper name or helper_id"],
                "text": ["type": "string", "description": "follow-up direction for that helper"]
            ], required: ["name", "text"]))
        }
        return list
    }

    private let lock = NSLock()
    public let configuration: ModelConfiguration
    public let allowHelpers: Bool
    public private(set) var connectionHealth: ConnectionHealth = .normal

    private let runtimeAPIKey: String?
    private let transport: LiveWebSocketTransport
    private let usesCustomTransport: Bool

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    public var onConnectionReset: (@Sendable (String) -> Void)?
    /// Terra finished a reply without asking for any action: the task is done.
    public var onTaskFinished: (@Sendable () -> Void)?
    /// The server refused the API key (handshake 401 or an invalid_api_key error).
    public var onAuthRejected: (@Sendable () -> Void)?
    /// The socket dropped without us closing it.
    public var onDisconnected: (@Sendable () -> Void)?
    /// A server error event or failed reply, with its code and message.
    public var onServerError: (@Sendable (_ code: String, _ message: String) -> Void)?
    /// Milliseconds from sending a turn to the model's first output.
    public var onReplyLatency: (@Sendable (Double) -> Void)?
    /// A turn that couldn't be sent (spend cap reached); `resendUnsent()` sends it later.
    public private(set) var unsentPayload: [String: Any]?
    public var hasUnsentTurn: Bool { lock.withLock { unsentPayload != nil } }
    private var closingOnPurpose = false
    private var turnSentNS: UInt64?
    private var lastServerEventNS: UInt64 = 0
    /// Observes every raw server event (for latency measurement and cost accounting).
    public var onRawEvent: (@Sendable (String, [String: Any]) -> Void)?
    public var budget: LiveBudget?

    private var isConnected = false
    private var isWarmedUp = false
    private var receiveTask: Task<Void, Never>?
    private var nextSeq: UInt64 = 1

    public private(set) var previousResponseID: String?
    public private(set) var activeResponseID: String?
    public private(set) var lastSteerFailure: SteerFailureInfo?
    public private(set) var acceptedSteerIDs: [String] = []

    /// Context of the last thing we sent; a newly created response (including a steered successor) adopts it.
    private var lastSent = TurnContext()
    private var active = TurnContext()
    private var batches: [(responseID: String, batch: Batch)] = []
    /// User messages that arrived while tool outputs were pending; they go out with those outputs,
    /// or steer the next reply if it was already requested.
    private var queuedUserItems: [[String: Any]] = []
    /// A turn was requested and its `response.created` hasn't arrived yet.
    private var awaitingResponse = false
    /// Function calls Terra issued whose outputs have not been sent yet.
    private var unansweredCallIDs: Set<String> = []
    /// Set by Stop: drop the rest of the current reply and send nothing back until the next task.
    private var stoppedByUser = false
    private var openCalls: [String: OpenCall] = [:]

    /// `generate: false` requests sent and not created yet, oldest first, with the frame each one carries.
    private var pendingPreloads: [UInt64?] = []
    /// Created `generate: false` responses not completed yet, with their frame.
    private var openPreloads: [String: UInt64?] = [:]
    /// The screenshot the model already has from the latest preload; a turn on it sends just the words.
    public private(set) var preloadedFrameID: UInt64?
    /// A tool call started streaming, its arguments are complete, or tool outputs went out (latency timing).
    public var onToolCallStarted: (@Sendable () -> Void)?
    public var onToolCallReady: (@Sendable (String) -> Void)?
    public var onOutputsSent: (@Sendable () -> Void)?
    /// Native audio: chunks kept from just before speech onset, and whether an utterance is streaming.
    private var audioPreroll: [Data] = []
    private var audioStreaming = false
    private var audioSender: Task<Void, Never>?

    /// True while Terra is replying or waiting on tool outputs: a new user message then steers the task.
    public var isBusy: Bool {
        lock.withLock { isBusyLocked }
    }

    public init(
        configuration: ModelConfiguration = .preferredTerraFast,
        runtimeAPIKey: String? = nil,
        transport: LiveWebSocketTransport? = nil,
        instructions custom: String? = nil,
        allowHelpers: Bool = true
    ) {
        self.configuration = configuration
        self.allowHelpers = allowHelpers
        self.runtimeAPIKey = runtimeAPIKey
        let base = transport ?? URLSessionLiveWebSocketTransport()
        let terra = custom ?? Self.instructions
        let instructions = configuration.isRealtime ? terra + "\n" + Self.nativeAudioInstructions : terra
        self.instructions = instructions
        if configuration.isRealtime {
            var session: [String: Any] = ["model": configuration.modelID, "instructions": instructions, "tools": Self.toolSchemas(includeHelpers: allowHelpers), "parallel_tool_calls": true]
            if configuration.reasoningEffort != .none { session["reasoning"] = ["effort": configuration.reasoningEffort.rawValue] }
            self.transport = RealtimeDialectTransport(inner: base, sessionSource: session)
        } else {
            self.transport = base
        }
        self.usesCustomTransport = transport != nil
    }

    public var capabilityReport: ProviderCapabilityReport {
        ProviderCapabilityReport(
            provider: configuration.provider,
            modelID: configuration.modelID,
            supportsLowReasoningEffort: true,
            supportsFastServiceTier: true,
            supportsPersistentWebSocket: true,
            supportsMidTurnSteer: true,
            supportsStreamedToolArguments: true,
            supportsSpeechOutput: false,
            summary: configuration.provider.capabilityDisclosure
        )
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    // MARK: - Wire Payloads

    /// Envelope shared by warmup and every turn so the prompt prefix caches. No `stream` or `background` over WebSocket.
    private func basePayload(previousResponseID prevID: String?) -> [String: Any] {
        var payload: [String: Any] = [
            "type": "response.create",
            "stream_id": configuration.streamID,
            "model": configuration.modelID,
            "store": false,
            "instructions": instructions,
            "tools": Self.toolSchemas(includeHelpers: allowHelpers),
            "parallel_tool_calls": true,
            "prompt_cache_key": configuration.promptCacheKey
        ]
        // Sent even for none: leaving it out means the model's default (medium for Terra).
        payload["reasoning"] = ["effort": configuration.reasoningEffort.rawValue]
        if configuration.speedTier != .default {
            payload["service_tier"] = configuration.speedTier.rawValue
        }
        if let prevID, !prevID.isEmpty {
            payload["previous_response_id"] = prevID
        }
        return payload
    }

    /// `response.create` with `generate: false`: warms the connection and prompt prefix without generating.
    public func buildWarmupPayload() -> [String: Any] {
        var payload = basePayload(previousResponseID: nil)
        payload["generate"] = false
        payload["input"] = [[String: Any]]()
        return payload
    }

    public func buildTurnCreatePayload(
        instruction: String,
        observation: Observation,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        previousResponseID prevID: String? = nil
    ) -> [String: Any] {
        var payload = basePayload(previousResponseID: prevID ?? lock.withLock { previousResponseID })
        payload["input"] = [Self.buildUserMessageItem(instruction: instruction, observation: observation, frame: frame, deicticCrop: deicticCrop)]
        return payload
    }

    /// `response.steer` accepts only `type`, `previous_response_id` and `input`.
    public func buildSteerPayload(
        previousResponseID targetResponseID: String,
        instruction: String,
        observation: Observation?,
        frame: CapturedFrame? = nil,
        deicticCrop: DeicticCropAttachment? = nil
    ) -> [String: Any] {
        [
            "type": "response.steer",
            "previous_response_id": targetResponseID,
            "input": [Self.buildUserMessageItem(instruction: instruction, observation: observation, frame: frame, deicticCrop: deicticCrop)]
        ]
    }

    /// Image detail for screenshots ("high", "auto" or "low").
    nonisolated(unsafe) public static var imageDetail = "high"

    private static func image(_ jpeg: Data, detail: String = imageDetail) -> [String: Any] {
        ["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())", "detail": detail]
    }

    /// The desk map that rides along with every screenshot.
    private static func screenContext(_ observation: Observation?) -> String {
        observation?.desktopContext.map { "\n" + $0 } ?? ""
    }

    /// Tool result. Actions carry a fresh screenshot and the desk map; drawing results are plain text.
    public static func buildFunctionCallOutputItem(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation? = nil
    ) -> [String: Any] {
        guard let jpeg = postActionFrame?.jpegData else {
            return ["type": "function_call_output", "call_id": callID, "output": outputJSON]
        }
        return [
            "type": "function_call_output",
            "call_id": callID,
            "output": [["type": "input_text", "text": outputJSON + screenContext(observation)], image(jpeg)]
        ]
    }

    public static func buildUserMessageItem(
        instruction: String,
        observation: Observation?,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?
    ) -> [String: Any] {
        var text = instruction
        if let d = deicticCrop {
            text += String(format: "\n(\"%@\" points at x=%.3f y=%.3f; the crop shows that spot.)", d.phrase, d.normalizedPoint.x, d.normalizedPoint.y)
        }
        var content: [[String: Any]] = [["type": "input_text", "text": text + screenContext(observation)]]
        if let crop = deicticCrop?.cropJPEGData { content.append(image(crop)) }
        if let jpeg = frame?.jpegData { content.append(image(jpeg)) }
        return ["type": "message", "role": "user", "content": content]
    }

    // MARK: - Connection

    public func validateConnectionPreconditions() throws -> (url: URL, headers: [String: String]) {
        if !usesCustomTransport {
            guard configuration.allowNetworkTransmission else { throw ModelAdapterError.networkTransmissionDisabled }
            guard let key = runtimeAPIKey, !key.isEmpty else { throw ModelAdapterError.missingRuntimeAPIKey }
        }
        guard let url = URL(string: configuration.endpointURL), url.scheme == "wss" || url.scheme == "ws" else {
            throw ModelAdapterError.invalidEndpointURL(configuration.endpointURL)
        }
        var headers: [String: String] = [:]
        if let key = runtimeAPIKey, !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        return (url, headers)
    }

    public func ensureConnected() async throws {
        if lock.withLock({ isConnected }) { return }
        let (url, headers) = try validateConnectionPreconditions()
        try await transport.connect(url: url, headers: headers)
        lock.withLock {
            isConnected = true
            closingOnPurpose = false
            connectionHealth = .normal
        }
        let reader = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    self.handleServerEventJSON(try await self.transport.receiveText())
                } catch {
                    self.lock.withLock {
                        self.isConnected = false
                        self.connectionHealth = .reconnecting
                    }
                    let onPurpose = self.lock.withLock { self.closingOnPurpose }
                    if self.transport.handshakeStatus == 401 { self.onAuthRejected?() }
                    else if !onPurpose { self.onDisconnected?() }
                    break
                }
            }
        }
        lock.withLock { receiveTask = reader }
    }

    public func warmUp() async {
        guard !lock.withLock({ isWarmedUp && isConnected }) else { return }
        do {
            try await ensureConnected()
            lock.withLock { pendingPreloads.append(nil) }
            do { try await sendJSON(buildWarmupPayload()) } catch {
                lock.withLock { _ = pendingPreloads.popLast() }
                throw error
            }
            lock.withLock { isWarmedUp = true }
        } catch {
            // Network stays off until the user opts in.
        }
    }

    /// Sends the screenshot and desk map ahead of the words (`generate: false`, chained on the conversation)
    /// so the model has read the screen by the time the user finishes. Only while idle. Returns whether it went out.
    @discardableResult
    public func preload(observation: Observation, frame: CapturedFrame?) async -> Bool {
        guard frame?.jpegData != nil, (try? await ensureConnected()) != nil else { return false }
        let payload: [String: Any]? = lock.withLock {
            guard !isBusyLocked, preloadedFrameID != observation.frameID else { return nil }
            // Calls left open by a Stop need outputs before the chain can continue.
            let outputs = unansweredCallIDs.sorted().map { Self.output($0, "{\"ok\":false,\"stopped_by_user\":true}") }
            unansweredCallIDs.removeAll()
            var p = basePayload(previousResponseID: previousResponseID)
            // `prompt_cache_options.prewarm` is refused on this request (live check), so the screenshot is
            // uploaded and prepared here, and written to the prompt cache by the turn itself.
            p["generate"] = false
            p["input"] = outputs + [Self.buildUserMessageItem(instruction: "The screen now.", observation: observation, frame: frame, deicticCrop: nil)]
            pendingPreloads.append(observation.frameID)
            return p
        }
        guard let payload else { return false }
        do { try await sendJSON(payload) } catch {
            lock.withLock { _ = pendingPreloads.popLast() }
            return false
        }
        return true
    }

    private var isBusyLocked: Bool {
        !stoppedByUser && (activeResponseID != nil || awaitingResponse || !batches.isEmpty)
    }

    /// Waits until every preload sent has completed, so the next turn chains on it.
    private func awaitPreloads(timeoutMS: Int = 1_500) async {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(timeoutMS) * 1_000_000
        while lock.withLock({ !pendingPreloads.isEmpty || !openPreloads.isEmpty }) {
            guard LiveClock.monotonicNanoseconds() < deadline else {
                lock.withLock { pendingPreloads.removeAll(); openPreloads.removeAll(); preloadedFrameID = nil }
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - Native Audio (Realtime)

    /// Streams mic audio to the Realtime session from just before speech onset until the turn is committed.
    /// Call in capture order; chunks go out in that order on one sender.
    public func streamAudio(_ chunk: AudioChunk, speechOnset: Bool) {
        guard configuration.isRealtime, lock.withLock({ isConnected }) else { return }
        let toSend: [Data] = lock.withLock {
            if speechOnset && !audioStreaming {
                audioStreaming = true
                defer { audioPreroll.removeAll() }
                return audioPreroll + [chunk.pcm16Data]
            }
            if audioStreaming { return [chunk.pcm16Data] }
            audioPreroll.append(chunk.pcm16Data)
            if audioPreroll.count > 15 { audioPreroll.removeFirst() }
            return []
        }
        guard !toSend.isEmpty else { return }
        lock.withLock {
            let previous = audioSender
            audioSender = Task { [weak self] in
                await previous?.value
                for pcm in toSend {
                    try? await self?.sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
                }
            }
        }
    }

    /// Ends a spoken turn: commits the audio and asks for a reply (or, while busy, leaves it for the next reply).
    public func submitAudioTurn(observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        guard configuration.isRealtime, (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        // Every chunk of this utterance is in the buffer before it is committed.
        await lock.withLock { audioSender }?.value
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        let payload: [String: Any] = lock.withLock {
            audioStreaming = false
            lastSent = ctx
            if !stoppedByUser && isBusyLocked { return ["type": "input_audio_buffer.commit"] }
            let reason = stoppedByUser ? "{\"ok\":false,\"stopped_by_user\":true}" : "{\"ok\":false,\"interrupted\":true}"
            let outputs = unansweredCallIDs.sorted().map { Self.output($0, reason) }
            stoppedByUser = false
            unansweredCallIDs.removeAll()
            batches.removeAll()
            queuedUserItems.removeAll()
            active = ctx
            awaitingResponse = true
            var p = basePayload(previousResponseID: previousResponseID)
            p["input"] = outputs
            p["commit_audio"] = true
            return p
        }
        await sendTurn(payload)
    }

    // MARK: - LiveModelAdapter

    private static func output(_ callID: String, _ json: String) -> [String: Any] {
        ["type": "function_call_output", "call_id": callID, "output": json]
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
        guard (try? await ensureConnected()) != nil else { return }
        await awaitPreloads()
        let ctx = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
        // The model already has this screenshot and desk map from a preload: send just the words.
        let preloaded = lock.withLock { preloadedFrameID != nil && preloadedFrameID == observation.frameID }
        let message = preloaded
            ? Self.buildUserMessageItem(instruction: instruction, observation: nil, frame: nil, deicticCrop: deicticCrop)
            : Self.buildUserMessageItem(instruction: instruction, observation: observation, frame: frame, deicticCrop: deicticCrop)
        enum Route { case steer(String), queued, create([[String: Any]]) }
        let route = lock.withLock { () -> Route in
            lastSent = ctx
            if !stoppedByUser, let inFlight = activeResponseID { return .steer(inFlight) }
            if !stoppedByUser, !batches.isEmpty || awaitingResponse {
                queuedUserItems.append(message)
                return .queued
            }
            // Every call still open in the chain needs an output before the next turn.
            let reason = stoppedByUser ? "{\"ok\":false,\"stopped_by_user\":true}" : "{\"ok\":false,\"interrupted\":true}"
            let outputs = unansweredCallIDs.sorted().map { Self.output($0, reason) }
            stoppedByUser = false
            unansweredCallIDs.removeAll()
            batches.removeAll()
            queuedUserItems.removeAll()
            active = ctx
            awaitingResponse = true
            return .create(outputs)
        }
        switch route {
        case .steer(let responseID):
            try? await sendJSON(["type": "response.steer", "previous_response_id": responseID, "input": [message]])
        case .queued:
            break
        case .create(let outputs):
            var payload = basePayload(previousResponseID: lock.withLock { previousResponseID })
            payload["input"] = outputs + [message]
            await sendTurn(payload)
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
        guard (try? await ensureConnected()) != nil else { return }
        let item = Self.buildFunctionCallOutputItem(callID: callID, outputJSON: outputJSON, postActionFrame: postActionFrame, observation: observation)
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser, let i = batches.firstIndex(where: { $0.batch.callIDs.contains(callID) }) else { return nil }
            batches[i].batch.outputs[callID] = item
            // The next response is grounded on the latest screenshot we report.
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    private func sendOutputs(_ payload: [String: Any]) async {
        guard await sendTurn(payload) else { return }
        onOutputsSent?()
    }

    /// Sends a turn that asks for a reply. If it can't go out, it's kept for `resendUnsent()` and the
    /// adapter stops waiting for a reply that will never come.
    @discardableResult
    private func sendTurn(_ payload: [String: Any]) async -> Bool {
        lock.withLock { turnSentNS = LiveClock.monotonicNanoseconds() }
        do {
            try await sendJSON(payload)
            lock.withLock { unsentPayload = nil }
            return true
        } catch {
            lock.withLock {
                unsentPayload = payload
                awaitingResponse = false
                turnSentNS = nil
            }
            return false
        }
    }

    /// Sends the turn that was held back (after the spend cap was raised). Returns whether it went out.
    public func resendUnsent() async -> Bool {
        guard let payload = lock.withLock({ () -> [String: Any]? in
            guard let p = unsentPayload else { return nil }
            awaitingResponse = true
            return p
        }) else { return false }
        return await sendTurn(payload)
    }

    /// Drops the socket and opens a new one, then checks the server answers within `timeoutMS`.
    /// The conversation starts over: the old chain lived only on the old socket.
    public func reconnect(timeoutMS: Int = 5_000) async -> Bool {
        await disconnect()
        let start = LiveClock.monotonicNanoseconds()
        await warmUp()
        let deadline = start + UInt64(timeoutMS) * 1_000_000
        while LiveClock.monotonicNanoseconds() < deadline {
            let (connected, heard) = lock.withLock { (isConnected, lastServerEventNS > start) }
            if heard { return true }
            if !connected { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    /// Actions the model issued after `callID` in the same reply, once that reply has finished streaming.
    /// Empty when `callID` is the last action, its reply is gone, or the reply doesn't finish within `timeoutMS`.
    public func laterActions(after callID: String, timeoutMS: Int = 2_000) async -> [String] {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(timeoutMS) * 1_000_000
        while true {
            let found: [String]?? = lock.withLock {
                guard let b = batches.first(where: { $0.batch.callIDs.contains(callID) })?.batch else { return .some(nil) }
                guard b.finished else { return nil }
                let after = b.callIDs.drop(while: { $0 != callID }).dropFirst()
                return .some(after.filter { b.tools[$0].map(Self.screenshotTools.contains) ?? false })
            }
            if let found { return found ?? [] }
            guard LiveClock.monotonicNanoseconds() < deadline else { return [] }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    /// Answers every call still waiting for an output (its action was dropped, e.g. by a display change),
    /// grounding the next reply on `observation`.
    public func answerPendingCalls(_ json: String, observation: Observation, steeringRevision: UInt64, displayGeneration: UInt64, connectionNamespace: UInt64) async {
        let payload: [String: Any]? = lock.withLock {
            guard !stoppedByUser else { return nil }
            lastSent = TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
            for i in batches.indices {
                for id in batches[i].batch.callIDs where batches[i].batch.outputs[id] == nil {
                    batches[i].batch.outputs[id] = Self.output(id, json)
                }
            }
            return readyBatchPayloadLocked()
        }
        if let payload { await sendOutputs(payload) }
    }

    /// The oldest finished response whose calls all have outputs, as one `response.create`.
    private func readyBatchPayloadLocked() -> [String: Any]? {
        guard let first = batches.first, first.batch.finished,
              first.batch.callIDs.allSatisfy({ first.batch.outputs[$0] != nil })
        else { return nil }
        batches.removeFirst()
        unansweredCallIDs.subtract(first.batch.callIDs)
        var payload = basePayload(previousResponseID: first.responseID)
        payload["input"] = first.batch.callIDs.compactMap { first.batch.outputs[$0] } + queuedUserItems
        queuedUserItems.removeAll()
        awaitingResponse = true
        return payload
    }

    private func finishBatch(responseID: String) {
        let payload: [String: Any]? = lock.withLock {
            if let i = batches.firstIndex(where: { $0.responseID == responseID }) {
                batches[i].batch.finished = true
            }
            return stoppedByUser ? nil : readyBatchPayloadLocked()
        }
        if let payload {
            Task { await self.sendOutputs(payload) }
        }
    }

    public func silenceImmediately() {
        lock.withLock {
            stoppedByUser = true
            awaitingResponse = false
            batches.removeAll()
            queuedUserItems.removeAll()
        }
    }

    public func cancelInFlight(steeringRevision: UInt64) async {
        silenceImmediately()
        cancelOpenCalls(responseID: nil).forEach(emit)
    }

    public func disconnect() async {
        let reader = lock.withLock { () -> Task<Void, Never>? in
            closingOnPurpose = true
            isConnected = false
            isWarmedUp = false
            activeResponseID = nil
            previousResponseID = nil
            openCalls.removeAll()
            batches.removeAll()
            queuedUserItems.removeAll()
            awaitingResponse = false
            pendingPreloads.removeAll()
            openPreloads.removeAll()
            preloadedFrameID = nil
            audioStreaming = false
            defer { receiveTask = nil }
            return receiveTask
        }
        reader?.cancel()
        transport.close()
    }

    // MARK: - Server Events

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
        switch type {
        case "response.completed":
            let output = (obj["response"] as? [String: Any])?["output"] as? [[String: Any]] ?? []
            let isPreload = respID.map { id in lock.withLock { openPreloads[id] != nil } } ?? false
            if !isPreload, !output.contains(where: { ($0["type"] as? String) == "function_call" }) {
                LiveCompanionController.log("turn ended: no more actions")
                onTaskFinished?()
            }
        case "response.incomplete", "response.failed", "error":
            let err = (obj["error"] as? [String: Any]) ?? ((obj["response"] as? [String: Any])?["error"] as? [String: Any])
            if type != "response.incomplete", let code = err?["code"] as? String, code != "invalid_api_key" {
                let rawMessage = err?["message"] as? String ?? ""
                let cleanMessage = SecretScrubber.scrub(rawMessage, knownSecrets: runtimeAPIKey.map { [$0] } ?? [])
                onServerError?(code, cleanMessage)
            }
            let reason = ((obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
            // Codes only: server messages can quote the request.
            LiveCompanionController.log("model \(type): \(err?["code"] as? String ?? reason ?? "")")
        default:
            break
        }

        var emitted: [CommandUpdate] = []
        switch type {
        case "response.created":
            if let respID, lock.withLock({ () -> Bool in
                guard !pendingPreloads.isEmpty else { return false }
                openPreloads[respID] = pendingPreloads.removeFirst()
                return true
            }) {
                break
            }
            if let respID {
                let late: [[String: Any]] = lock.withLock {
                    activeResponseID = respID
                    active = lastSent
                    awaitingResponse = false
                    defer { queuedUserItems.removeAll() }
                    return batches.isEmpty ? queuedUserItems : []
                }
                if !late.isEmpty {
                    Task { try? await self.sendJSON(["type": "response.steer", "previous_response_id": respID, "input": late]) }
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
                emitted += cancelOpenCalls(responseID: respID)
                lock.withLock {
                    previousResponseID = respID
                    if activeResponseID == respID { activeResponseID = nil }
                }
                finishBatch(responseID: respID)
            }

        case "response.failed":
            if let respID, lock.withLock({ openPreloads.removeValue(forKey: respID) != nil }) { break }
            emitted += cancelOpenCalls(responseID: respID)
            lock.withLock {
                awaitingResponse = false
                if respID == nil || activeResponseID == respID { activeResponseID = nil }
                batches.removeAll { $0.responseID == respID }
            }

        case "response.steer.accepted":
            if let steerID = (obj["steer"] as? [String: Any])?["id"] as? String {
                lock.withLock { acceptedSteerIDs.append(steerID) }
            }

        case "response.steer.pending":
            // The steered reply waits for its tool outputs; they go out as soon as all are in.
            if let prev = (obj["steer"] as? [String: Any])?["previous_response_id"] as? String {
                finishBatch(responseID: prev)
            }

        case "response.steer.failed":
            let err = obj["error"] as? [String: Any]
            let info = SteerFailureInfo(
                code: (err?["code"] as? String) ?? "steer_failed",
                message: (err?["message"] as? String) ?? "Steering failed"
            )
            lock.withLock { lastSteerFailure = info }

        case "error":
            let code = ((obj["error"] as? [String: Any])?["code"] as? String) ?? "unknown_error"
            if code == "invalid_api_key" { onAuthRejected?() }
            // A refused preload never gets a response; forget it so the next reply isn't taken for one.
            lock.withLock {
                if !pendingPreloads.isEmpty && activeResponseID == nil && !awaitingResponse { pendingPreloads.removeFirst() }
            }
            if code == "previous_response_not_found" || code == "websocket_connection_limit_reached" {
                emitted += cancelOpenCalls(responseID: nil)
                let cb = lock.withLock { () -> (@Sendable (String) -> Void)? in
                    previousResponseID = nil
                    activeResponseID = nil
                    awaitingResponse = false
                    batches.removeAll()
                    unansweredCallIDs.removeAll()
                    pendingPreloads.removeAll()
                    openPreloads.removeAll()
                    preloadedFrameID = nil
                    isWarmedUp = false
                    connectionHealth = .reconnecting
                    return onConnectionReset
                }
                cb?(code)
            }

        default:
            break
        }

        emitted.forEach(emit)
        return emitted
    }

    // MARK: - Tool Call Streaming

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

    private func beginCall(itemID: String, callID: String, tool: TerraToolName) -> [CommandUpdate] {
        lock.withLock {
            unansweredCallIDs.insert(callID)
            if stoppedByUser { return [] }
            let call = OpenCall(callID: callID, tool: tool, responseID: activeResponseID ?? "", ctx: active, kind: tool.commandKind)
            openCalls[itemID] = call
            onToolCallStarted?()
            // Only tools with a live preview (pointer target, typed text) announce themselves early.
            guard [.move, .click, .drag, .scroll, .type].contains(tool) else { return [] }
            return [update(call, .begin, payload: CommandPayload(beginsTyping: tool == .type))]
        }
    }

    /// Streams visible progress: pointer targets, typed text, and each ink stroke as soon as it is complete.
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
                // Stream the glass card + each completed native SwiftUI block as it arrives — never raw HTML/JSON.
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
                // A nested control id is never a panel identity.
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

    /// One ready command per not-yet-emitted stroke. Strokes don't answer the call; the call's own ready does.
    private func newStrokes(_ call: inout OpenCall, _ strokes: [[String: Any]]) -> [CommandUpdate] {
        guard strokes.count > call.emittedStrokes else { return [] }
        let fresh = strokes[call.emittedStrokes...].enumerated().map { offset, stroke -> CommandUpdate in
            let shape = (stroke["shape"] as? String)?.lowercased()
            let points = ((stroke["points"] as? [[NSNumber]]) ?? []).compactMap {
                $0.count >= 2 ? CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) : nil
            }
            var style = Self.inkStyle(color: stroke["color"] as? String)
            if let w = (stroke["width"] as? NSNumber)?.doubleValue, w > 0 { style.strokeWidth = CGFloat(min(40, max(1, w))) }
            var p = CommandPayload(points: points, inkKind: Self.inkPrimitive(shape), inkStyle: style)
            p.highlighter = shape == "highlight"
            p.drawingID = (stroke["id"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            p.requestedColorHex = stroke["color"] as? String
            // Style is for labels and fill for rects and circles; anything else ignores them.
            p.labelStyle = shape == "label" ? (stroke["style"] as? String).flatMap(LabelStyle.init(rawValue:)) : nil
            p.fillHex = shape == "rect" || shape == "circle" ? (stroke["fill"] as? String).flatMap { $0.hasPrefix("#") ? $0 : nil } : nil
            p.labelText = stroke["text"] as? String
            p.labelFontSize = (stroke["size"] as? NSNumber).map { CGFloat(min(160, max(9, $0.doubleValue))) }
            return update(call, .ready, id: "\(call.callID)/\(call.emittedStrokes + offset)", kind: Self.inkCommandKind(shape),
                          payload: p, acknowledges: false)
        }
        call.emittedStrokes = strokes.count
        return fresh
    }

    private func finishCall(itemID: String, arguments: String) -> [CommandUpdate] {
        lock.withLock { () -> [CommandUpdate] in
            guard var call = openCalls.removeValue(forKey: itemID) else { return [] }
            onToolCallReady?(call.tool.rawValue)
            guard let data = arguments.data(using: .utf8),
                  let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [update(call, .cancelled)] }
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
                // Always send final anchor point even if a building preview already emitted one.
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
            return strokes + [update(call, .ready, kind: kind, payload: p)]
        }
    }

    private static func inkCommandKind(_ shape: String?) -> CommandKind {
        switch shape {
        case "eraser": return .eraseInk
        case "label": return .label
        case "circle": return .circle
        case "frost": return .frost
        case "highlight": return .polyline
        default: return .ink
        }
    }

    private static func inkPrimitive(_ shape: String?) -> InkPrimitiveKind {
        if shape == "highlight" { return .polyline }
        return shape.flatMap(InkPrimitiveKind.init(rawValue:)) ?? .polyline
    }

    private static func inkStyle(color: String?) -> InkStyle {
        color.map { InkStyle(colorHex: $0) } ?? InkStyle()
    }

    private func cancelOpenCalls(responseID: String?) -> [CommandUpdate] {
        lock.withLock {
            let matching = openCalls.filter { responseID == nil || $0.value.responseID == responseID }
            return matching.keys.compactMap { openCalls.removeValue(forKey: $0) }.map { update($0, .cancelled) }
        }
    }

    private func sendJSON(_ obj: [String: Any]) async throws {
        if let budget, !budget.allowsMore {
            throw ModelAdapterError.budgetExhausted(spentUSD: budget.spentUSD, capUSD: budget.capUSD)
        }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await transport.send(text: str)
    }

    private func takeSeqLocked() -> UInt64 {
        defer { nextSeq += 1 }
        return nextSeq
    }

    private func emit(_ update: CommandUpdate) {
        lock.withLock { onUpdate }?(update)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

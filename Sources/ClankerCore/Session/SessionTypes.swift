import CoreGraphics
import Foundation

public enum AgentPhase: Equatable, Sendable {
    case idle, thinking, acting
}

public enum VoiceState: String, Codable, Sendable {
    case off
    case starting
    case listening
    case muted
    case paused
    case unavailable
}

public enum InterruptionReason: String, Codable, Sendable {
    case physicalPointerMoved = "pointer_interrupted"
    case physicalClick = "click_interrupted"
    case physicalKeystroke = "direct_key"
    case escapeKey = "escape"
    case stopButton = "stop_composer"
    case stopShortcut = "stop_shortcut"
    case permissionRevoked = "permission_revoked"
}

public enum SessionRejectionReason: String, Codable, Sendable, Error {
    case staleConnectionNamespace = "stale_connection_namespace"
    case staleEpoch = "stale_epoch"
    case staleSteeringRevision = "stale_steering_revision"
    case staleDisplayGeneration = "stale_display_generation"
    case duplicateOrOutOfOrderSequence = "duplicate_or_out_of_order_sequence"
    case unknownSourceObservation = "unknown_source_observation"
    case targetMovedOrContentChanged = "target_moved_or_content_changed"
    case pendingReviewBlocksExecution = "pending_review"
    case quietPeriodActive = "quiet_period_active"
    case readOnlyModeActive = "read_only_mode"
    case secureInputOrLocked = "secure_input_or_locked"
    case cancelled = "cancelled"
    case unacknowledgedReconnectReplayBlocked = "unacknowledged_reconnect_replay_blocked"
}

public enum CommandIngestionOutcome: Equatable, Sendable {
    case previewUpdated(ActivePreviewCommand)
    case annotationCommitted(ActivePreviewCommand)
    case annotationsCleared(CommandPayload)
    case taskStatusUpdated(String)
    case actionReady(ValidatedActionProposal)
    case reviewRequired(ActionReviewRequest)
    case reviewCancelled(String)
    case cancelled(commandID: String)
    case rejected(commandID: String, reason: SessionRejectionReason)
}

/// A command as far as it has streamed in, grounded on the screenshot it was planned on.
public struct ActivePreviewCommand: Equatable, Sendable {
    public let commandID: String
    public let kind: CommandKind
    public let sourceObservation: Observation
    public var payload: CommandPayload
    public var inkStyle: InkStyle { payload.inkStyle ?? InkStyle() }
}

extension CommandKind {
    var isClick: Bool { [.click, .doubleClick, .rightClick].contains(self) }
}

extension LiveSessionCoordinator {
    /// What a message to the model is stamped with: the instruction, screen layout and connection it belongs to.
    func context(on observation: Observation) -> TurnContext {
        TurnContext(rev: steeringRevision, dispGen: displayGeneration, ns: connectionNamespace, obs: observation)
    }
}

extension LiveModelAdapter {
    func submit(_ words: String, frame: CapturedFrame? = nil, crop: DeicticCropAttachment? = nil, in context: TurnContext) async {
        guard let observation = context.obs else { return }
        await submitInstruction(words, observation: observation, frame: frame, deicticCrop: crop, steeringRevision: context.rev,
                                displayGeneration: context.dispGen, connectionNamespace: context.ns)
    }

    func answer(_ callID: String, _ json: String, frame: CapturedFrame? = nil, in context: TurnContext) async {
        guard let observation = context.obs else { return }
        await submitToolOutput(callID: callID, outputJSON: json, postActionFrame: frame, observation: observation, steeringRevision: context.rev,
                               displayGeneration: context.dispGen, connectionNamespace: context.ns)
    }
}

extension CommandPayload {
    /// The points on the desktop, mapped through the screenshot they were planned on.
    func pointsCG(on source: Observation) -> [CGPoint] {
        normalizedCoordinates ? points.map(source.transform.normalizedToCGDesktop) : points
    }

    func targetRectCG(on source: Observation) -> CGRect? {
        targetRect.map { (normalizedCoordinates ? source.transform.normalizedRectToCGDesktop($0) : $0).standardized }
    }

    /// This payload with its points already mapped to the desktop.
    func mapped(to pointsCG: [CGPoint]) -> CommandPayload {
        var p = self
        p.points = pointsCG
        p.normalizedCoordinates = false
        return p
    }

    /// A finished payload is complete; what streamed in before it adds its points and whatever it leaves out.
    func completing(_ streamed: CommandPayload?, keepingItsPoints: Bool) -> CommandPayload {
        guard let streamed else { return self }
        func said(_ last: String?, _ before: String?) -> String? { last?.isEmpty == false ? last : before }
        var p = self
        if keepingItsPoints { p.points = streamed.points + points }
        p.inkKind = inkKind ?? streamed.inkKind
        p.inkStyle = inkStyle ?? streamed.inkStyle
        p.text = said(text, streamed.text)
        p.labelText = said(labelText, streamed.labelText)
        p.elementToken = elementToken ?? streamed.elementToken
        p.targetLabel = targetLabel ?? streamed.targetLabel
        p.toolCallID = toolCallID ?? streamed.toolCallID
        p.highlighter = highlighter || streamed.highlighter
        p.requiresReview = requiresReview || streamed.requiresReview
        p.beginsTyping = beginsTyping || streamed.beginsTyping
        return p
    }
}

public struct ValidatedActionProposal: Equatable, Sendable {
    public let commandID: String
    public let toolCallID: String
    public let kind: CommandKind
    public let sourceObservation: Observation
    public let payload: CommandPayload
    public let targetPointCG: CGPoint?
    public internal(set) var approvedByReview: ReviewDecision?
    /// Never take the foreground for this action: its window is on another Space, and activating it
    /// would switch the user's desktop.
    public let stayInBackground: Bool

    public init(
        commandID: String,
        toolCallID: String,
        kind: CommandKind,
        sourceObservation: Observation,
        payload: CommandPayload,
        targetPointCG: CGPoint?,
        approvedByReview: ReviewDecision?,
        stayInBackground: Bool = false
    ) {
        self.commandID = commandID
        self.toolCallID = toolCallID
        self.kind = kind
        self.sourceObservation = sourceObservation
        self.payload = payload
        self.targetPointCG = targetPointCG
        self.approvedByReview = approvedByReview
        self.stayInBackground = stayInBackground
    }

    /// Clicks, drags and scrolls aim at a point; so does typing at a point, which clicks that field first.
    var usesPointer: Bool { kind != .text && kind != .hotkey || (kind == .text && targetPointCG != nil) }

    /// This action grounded on another observation (a window's own snapshot) with a mapped payload.
    func regrounded(on observation: Observation, payload: CommandPayload, targetPointCG: CGPoint?,
                    stayInBackground: Bool = false) -> ValidatedActionProposal {
        ValidatedActionProposal(commandID: commandID, toolCallID: toolCallID, kind: kind, sourceObservation: observation, payload: payload,
                                targetPointCG: targetPointCG, approvedByReview: approvedByReview, stayInBackground: stayInBackground)
    }
}

public struct ActionReviewRequest: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let commandID: String
    public let kind: CommandKind
    public let title: String
    public let summary: String
    public let sourceObservation: Observation

    public init(
        id: String = UUID().uuidString,
        commandID: String,
        kind: CommandKind,
        title: String,
        summary: String,
        sourceObservation: Observation
    ) {
        self.id = id
        self.commandID = commandID
        self.kind = kind
        self.title = title
        self.summary = summary
        self.sourceObservation = sourceObservation
    }
}

public enum ReviewDecision: String, Codable, Sendable {
    case approved
    case approvedWithVoice
    case denied
}

public enum ConfirmToolOutcome: String, Codable, Equatable, Sendable {
    case approved
    case cancelled
    case timeout
}

/// Prevents macOS automatic double-space-to-period substitution when typing across word boundaries.
public struct PeriodSubstitutionGuard: Sendable {
    private var afterSpace = false

    public init() {}

    public mutating func sanitizeChunk(_ chunk: String) -> String {
        chunk.filter { ch in
            defer { afterSpace = ch == " " }
            return !(afterSpace && ch == " ")
        }
    }

    public mutating func reset() { afterSpace = false }
}

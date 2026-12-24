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
    case userSteering = "steering"
    case displayChanged = "display_changed"
    case screenLocked = "screen_locked"
    case secureInputActive = "secure_input"
    case permissionRevoked = "permission_revoked"
    case disconnected = "disconnected"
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

public struct ActivePreviewCommand: Equatable, Sendable {
    public let commandID: String
    public let connectionNamespace: UInt64
    public let sequenceID: UInt64
    public let kind: CommandKind
    public let sourceObservation: Observation
    public let steeringRevision: UInt64
    public let displayGeneration: UInt64
    public let startedMonotonicNS: UInt64
    public var points: [CGPoint]
    public var inkKind: InkPrimitiveKind?
    public var inkStyle: InkStyle
    public var labelText: String?
    public var payload: CommandPayload
}

extension ActivePreviewCommand {
    /// A streamed update as a command grounded on `source`; its points come from `payload`.
    init(_ update: CommandUpdate, commandID: String? = nil, kind: CommandKind? = nil, source: Observation,
         startedMonotonicNS: UInt64, payload: CommandPayload? = nil, inkKind: InkPrimitiveKind?, inkStyle: InkStyle, labelText: String?) {
        let payload = payload ?? update.payload
        self.init(
            commandID: commandID ?? update.commandID, connectionNamespace: update.connectionNamespace,
            sequenceID: update.sequenceID, kind: kind ?? update.kind, sourceObservation: source,
            steeringRevision: update.steeringRevision, displayGeneration: update.displayGeneration,
            startedMonotonicNS: startedMonotonicNS, points: payload.points, inkKind: inkKind, inkStyle: inkStyle,
            labelText: labelText, payload: payload)
    }
}

public struct ValidatedActionProposal: Equatable, Sendable {
    public let commandID: String
    public let toolCallID: String
    public let kind: CommandKind
    public let sourceObservation: Observation
    public let validatedAtMonotonicNS: UInt64
    public let payload: CommandPayload
    public let targetPointCG: CGPoint?
    public let approvedByReview: ReviewDecision?
    /// Never take the foreground for this action: its window is on another Space, and activating it
    /// would switch the user's desktop.
    public let stayInBackground: Bool

    public init(
        commandID: String,
        toolCallID: String,
        kind: CommandKind,
        sourceObservation: Observation,
        validatedAtMonotonicNS: UInt64,
        payload: CommandPayload,
        targetPointCG: CGPoint?,
        approvedByReview: ReviewDecision?,
        stayInBackground: Bool = false
    ) {
        self.commandID = commandID
        self.toolCallID = toolCallID
        self.kind = kind
        self.sourceObservation = sourceObservation
        self.validatedAtMonotonicNS = validatedAtMonotonicNS
        self.payload = payload
        self.targetPointCG = targetPointCG
        self.approvedByReview = approvedByReview
        self.stayInBackground = stayInBackground
    }

    /// Clicks, drags and scrolls aim at a point; so does typing at a point, which clicks that field first.
    var usesPointer: Bool { kind != .text && kind != .hotkey || (kind == .text && targetPointCG != nil) }

    /// This action grounded on another observation (a window's own snapshot) with a mapped payload.
    func regrounded(on observation: Observation, payload: CommandPayload, targetPointCG: CGPoint?,
                    stayInBackground: Bool = false, validatedAtMonotonicNS: UInt64? = nil) -> ValidatedActionProposal {
        ValidatedActionProposal(
            commandID: commandID, toolCallID: toolCallID, kind: kind, sourceObservation: observation,
            validatedAtMonotonicNS: validatedAtMonotonicNS ?? self.validatedAtMonotonicNS, payload: payload,
            targetPointCG: targetPointCG, approvedByReview: approvedByReview, stayInBackground: stayInBackground)
    }
}

public struct ActionReviewRequest: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let commandID: String
    public let kind: CommandKind
    public let title: String
    public let summary: String
    public let targetDescription: String
    public let sourceObservation: Observation
    public let requestedAtMonotonicNS: UInt64

    public init(
        id: String = UUID().uuidString,
        commandID: String,
        kind: CommandKind,
        title: String,
        summary: String,
        targetDescription: String,
        sourceObservation: Observation,
        requestedAtMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        self.id = id
        self.commandID = commandID
        self.kind = kind
        self.title = title
        self.summary = summary
        self.targetDescription = targetDescription
        self.sourceObservation = sourceObservation
        self.requestedAtMonotonicNS = requestedAtMonotonicNS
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

public struct LiveTypingTracker: Equatable, Codable, Sendable {
    public let commandID: String
    public let plannedText: String
    public private(set) var sentBytes: Int = 0
    public private(set) var sentCharacters: Int = 0
    public private(set) var interrupted: Bool = false
    public private(set) var interruptionReason: InterruptionReason?

    public init(commandID: String, plannedText: String) {
        self.commandID = commandID
        self.plannedText = plannedText
    }

    public mutating func recordChunkSent(_ chunk: String) {
        guard !interrupted else { return }
        sentBytes += chunk.utf8.count
        sentCharacters += chunk.count
    }

    public mutating func interrupt(reason: InterruptionReason) {
        interrupted = true
        interruptionReason = reason
    }

    public var isComplete: Bool {
        !interrupted && sentBytes >= plannedText.utf8.count
    }
}

/// Prevents macOS automatic double-space-to-period substitution when typing across word boundaries.
public struct PeriodSubstitutionGuard: Sendable {
    private var trailingSpaces: Int = 0

    public init() {}

    public mutating func sanitizeChunk(_ chunk: String) -> String {
        var result = ""
        result.reserveCapacity(chunk.count)
        for ch in chunk {
            if ch == " " {
                trailingSpaces += 1
                // Collapse accidental consecutive spaces when typing synthetic streams
                if trailingSpaces <= 1 {
                    result.append(ch)
                }
            } else {
                trailingSpaces = 0
                result.append(ch)
            }
        }
        return result
    }

    public mutating func reset() {
        trailingSpaces = 0
    }
}

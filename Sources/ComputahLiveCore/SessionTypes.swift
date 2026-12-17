import CoreGraphics
import Foundation

// MARK: - Live Typing & Period Substitution Guard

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

// MARK: - Reply Progress & In-Flight Command State

public struct ReplyProgress: Equatable, Sendable {
    public var steeringRevision: UInt64
    public var displayGeneration: UInt64
    public var isCurrentSubmission: Bool
    public var previewedInkPoints: Int
    public var typingStarted: Bool
    public var typingInWord: Bool
    public var locatedPointer: Bool
    public var dismissedAnnotation: Bool
    public var refused: Bool
    public var inputGuardEngaged: Bool

    public init(steeringRevision: UInt64, displayGeneration: UInt64) {
        self.steeringRevision = steeringRevision
        self.displayGeneration = displayGeneration
        self.isCurrentSubmission = true
        self.previewedInkPoints = 0
        self.typingStarted = false
        self.typingInWord = false
        self.locatedPointer = false
        self.dismissedAnnotation = false
        self.refused = false
        self.inputGuardEngaged = false
    }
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

public struct SessionEventRecord: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestampNS: UInt64
    public let category: String
    public let summary: String

    public init(category: String, summary: String, timestampNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        self.id = UUID()
        self.timestampNS = timestampNS
        self.category = category
        self.summary = summary
    }
}

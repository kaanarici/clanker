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

// MARK: - Single-Owner Session Coordinator

/// Serializes all observation registration, streaming command ingestion, steering invalidation,
/// physical input takeover, Action review gating, and Computah action validation.
public final class LiveSessionCoordinator: @unchecked Sendable {
    private let lock = NSLock()

    // Independent monotonic generations & revisions
    public private(set) var stateEpoch: UInt64 = 0
    public private(set) var steeringRevision: UInt64 = 0
    public private(set) var taskRevision: UInt64 = 0
    public private(set) var displayGeneration: UInt64 = 0
    public private(set) var connectionNamespace: UInt64 = 1

    public private(set) var preferences: CompanionPreferences
    public private(set) var activeTaskLabel: String = "Ready"
    public private(set) var isPausedForLockOrSecureInput: Bool = false
    public private(set) var lastInterruption: InterruptionReason?

    // Frame submission fence & bounded observation ledger
    private var observationsByFrameID: [UInt64: Observation] = [:]
    private var observationOrder: [UInt64] = []
    private let maxRetainedObservations = 2048
    private var retiredCaptureNTPBefore: Int64 = 0
    public private(set) var latestObservation: Observation?

    // Ordering & deduplication per connection namespace
    enum Origin { case provider, instant }
    private var lastSequence: [Origin: UInt64] = [:]
    private var consumedCommandIDs: Set<String> = []
    private var inFlightDispatchedCommandIDs: Set<String> = []
    private var orphanedCommandIDsAfterDisconnect: Set<String> = []

    // Separate queues: active preview/write vs. pending guarded action/review
    public private(set) var activePreviews: [String: ActivePreviewCommand] = [:]
    public private(set) var pendingReview: ActionReviewRequest?
    private var pendingReviewPayload: (command: ActivePreviewCommand, targetPointCG: CGPoint?)?
    public var pendingReviewTargetPointCG: CGPoint? {
        withLock { pendingReviewPayload?.targetPointCG }
    }
    public private(set) var activeTyping: LiveTypingTracker?
    public private(set) var replyProgress: ReplyProgress
    private var periodGuard = PeriodSubstitutionGuard()

    // Physical input quiet-period timestamps (monotonic ns)
    private var lastPhysicalPointerNS: UInt64 = 0
    private var lastPhysicalKeyboardNS: UInt64 = 0
    private var lastPhysicalClickNS: UInt64 = 0

    // Telemetry & diagnostics log
    public private(set) var telemetry = LiveTelemetrySnapshot()
    public private(set) var recentEvents: [SessionEventRecord] = []
    private let maxRecentEvents = 120

    // Labels of controls whose click is destructive or external and always requires Action Review.
    private static let guardedKeywords: [String] = [
        "send", "delete", "trash", "erase", "purchase", "buy",
        "pay", "checkout", "publish", "post", "transfer", "wire"
    ]

    private let inputClock: @Sendable () -> UInt64

    public convenience init(preferences: CompanionPreferences = CompanionPreferences()) {
        self.init(preferences: preferences, inputClock: { LiveClock.monotonicNanoseconds() })
    }

    init(preferences: CompanionPreferences, inputClock: @escaping @Sendable () -> UInt64) {
        self.inputClock = inputClock
        self.preferences = preferences
        self.replyProgress = ReplyProgress(steeringRevision: 0, displayGeneration: 0)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func recordEventLocked(_ category: String, _ summary: String) {
        recentEvents.append(SessionEventRecord(category: category, summary: summary))
        if recentEvents.count > maxRecentEvents {
            recentEvents.removeFirst(recentEvents.count - maxRecentEvents)
        }
    }

    // MARK: - Preferences & Environment State

    public func updatePreferences(_ newPrefs: CompanionPreferences) {
        withLock {
            self.preferences = newPrefs
        }
    }

    public func setScreenLockOrSecureInput(_ active: Bool, reason: InterruptionReason) {
        withLock {
            isPausedForLockOrSecureInput = active
            if active {
                invalidateLocked(reason: reason, bumpEpoch: true, bumpSteering: false)
            }
        }
    }

    public func registerDisplayReconfiguration() {
        withLock {
            displayGeneration += 1
            invalidateLocked(reason: .displayChanged, bumpEpoch: true, bumpSteering: false)
            recordEventLocked("display", "Display generation bumped to \(displayGeneration)")
        }
    }

    /// Starts a fresh connection namespace on reconnect. Any in-flight unacknowledged side effects
    /// from the prior connection are permanently marked orphaned and can NEVER be replayed.
    @discardableResult
    public func beginNewConnectionNamespace() -> UInt64 {
        withLock {
            for cmdID in inFlightDispatchedCommandIDs {
                orphanedCommandIDsAfterDisconnect.insert(cmdID)
            }
            inFlightDispatchedCommandIDs.removeAll()
            // A pending approval belongs to the connection that requested it.
            invalidateLocked(reason: .disconnected, bumpEpoch: false, bumpSteering: false)
            connectionNamespace += 1
            lastSequence.removeAll()
            recordEventLocked("connection", "Started connection namespace \(connectionNamespace)")
            return connectionNamespace
        }
    }

    // MARK: - Observation Registration

    public func registerObservation(_ observation: Observation) {
        withLock {
            latestObservation = observation
            observationsByFrameID[observation.frameID] = observation
            observationOrder.append(observation.frameID)
            if observationOrder.count > maxRetainedObservations {
                let evicted = observationOrder.removeFirst()
                observationsByFrameID.removeValue(forKey: evicted)
            }
        }
    }

    public func observation(forFrameID frameID: UInt64) -> Observation? {
        withLock { observationsByFrameID[frameID] }
    }

    // MARK: - Immediate Local Takeover, Steering & Cancellation

    /// Triggered synchronously when the user speaks/types a steering instruction (e.g. "actually, the other one").
    /// Cancels active previews and bumps `steeringRevision` BEFORE any network cancellation.
    @discardableResult
    public func steer(instruction: String) -> (steeringRevision: UInt64, cancelledIDs: [String], cancelLatencyMS: Double) {
        let startNS = LiveClock.monotonicNanoseconds()
        return withLock {
            steeringRevision += 1
            taskRevision += 1
            let cancelled = Array(activePreviews.keys)
            invalidateLocked(reason: .userSteering, bumpEpoch: false, bumpSteering: false)
            activeTaskLabel = instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Steering..."
                : instruction
            telemetry.steeringInterruptions += 1
            let latencyMS = LiveClock.elapsedMilliseconds(since: startNS)
            telemetry.lastSteeringCancelMS = latencyMS
            telemetry.steeringCancelSamplesMS.append(latencyMS)
            recordEventLocked("steer", "Steered rev=\(steeringRevision): \(activeTaskLabel) (cancelled \(cancelled.count))")
            return (steeringRevision, cancelled, latencyMS)
        }
    }

    /// Triggered synchronously by physical mouse move, click, keystroke, Escape, or Stop button.
    /// Immediately halts strokes, releases held inputs, interrupts typing, and requires a fresh observation.
    @discardableResult
    public func physicalTakeover(reason: InterruptionReason) -> (epoch: UInt64, cancelledIDs: [String], cancelLatencyMS: Double) {
        let startNS = LiveClock.monotonicNanoseconds()
        return withLock {
            let nowNS = inputClock()
            switch reason {
            case .physicalPointerMoved:
                lastPhysicalPointerNS = nowNS
            case .physicalClick:
                lastPhysicalClickNS = nowNS
                lastPhysicalPointerNS = nowNS
            case .physicalKeystroke, .escapeKey, .stopShortcut:
                lastPhysicalKeyboardNS = nowNS
            default:
                break
            }

            let cancelled = Array(activePreviews.keys)
            invalidateLocked(reason: reason, bumpEpoch: true, bumpSteering: true)
            telemetry.physicalTakeovers += 1
            activeTaskLabel = "Stopped"
            let latencyMS = LiveClock.elapsedMilliseconds(since: startNS)
            telemetry.lastSteeringCancelMS = latencyMS
            telemetry.steeringCancelSamplesMS.append(latencyMS)
            recordEventLocked("takeover", "Physical takeover (\(reason.rawValue)) -> epoch=\(stateEpoch)")
            return (stateEpoch, cancelled, latencyMS)
        }
    }

    private func invalidateLocked(reason: InterruptionReason, bumpEpoch: Bool, bumpSteering: Bool) {
        if bumpEpoch {
            stateEpoch += 1
            if let latest = latestObservation {
                retiredCaptureNTPBefore = max(retiredCaptureNTPBefore, latest.captureNTPMS + 1)
            }
        }
        if bumpSteering {
            steeringRevision += 1
        }
        lastInterruption = reason
        activePreviews.removeAll()
        if let review = pendingReview {
            recordEventLocked("review", "Dismissed pending review \(review.commandID) due to \(reason.rawValue)")
            pendingReview = nil
            pendingReviewPayload = nil
        }
        if var typing = activeTyping, !typing.isComplete {
            typing.interrupt(reason: reason)
            activeTyping = typing
        }
        periodGuard.reset()
        replyProgress = ReplyProgress(steeringRevision: steeringRevision, displayGeneration: displayGeneration)
        replyProgress.dismissedAnnotation = true
        replyProgress.inputGuardEngaged = true
    }

    // MARK: - Streamed Command Ingestion

    /// Ingests an incremental `CommandUpdate` (`begin`, `delta`, `ready`, `cancelled`).
    /// Note: `begin` and `delta` NEVER dispatch OS input; only `ready` can produce a `ValidatedActionProposal`
    /// and only after re-validating against `liveObservation`.
    public func ingest(
        _ update: CommandUpdate,
        liveObservation: Observation? = nil
    ) -> CommandIngestionOutcome {
        ingest(update, liveObservation: liveObservation, origin: .provider)
    }

    // One local action per steering revision. It must never consume the provider's next sequence ID.
    func ingest(_ update: CommandUpdate, liveObservation: Observation?, origin: Origin) -> CommandIngestionOutcome {
        withLock {
            let nowNS = LiveClock.monotonicNanoseconds()

            // 1. Namespace isolation (reject anything from old WebSocket/WebRTC connections)
            guard update.connectionNamespace == connectionNamespace else {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] stale connection ns \(update.connectionNamespace) != \(connectionNamespace)")
                return .rejected(commandID: update.commandID, reason: .staleConnectionNamespace)
            }

            // 2. Orphaned unacknowledged side effect guard after reconnect
            if orphanedCommandIDsAfterDisconnect.contains(update.commandID) {
                telemetry.duplicateCompletionsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] blocked unacknowledged replay after reconnect")
                return .rejected(commandID: update.commandID, reason: .unacknowledgedReconnectReplayBlocked)
            }

            // 3. Duplicate completion guard
            if consumedCommandIDs.contains(update.commandID) {
                telemetry.duplicateCompletionsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] duplicate completion rejected")
                return .rejected(commandID: update.commandID, reason: .duplicateOrOutOfOrderSequence)
            }

            // 4. Pause guard for screen lock / secure input
            if isPausedForLockOrSecureInput {
                telemetry.staleCommandsRejected += 1
                return .rejected(commandID: update.commandID, reason: .secureInputOrLocked)
            }

            // 5. Monotonic sequence check within current connection namespace
            let lastSeq = lastSequence[origin] ?? 0
            if update.sequenceID <= lastSeq {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] out-of-order seq \(update.sequenceID) <= \(lastSeq)")
                return .rejected(commandID: update.commandID, reason: .duplicateOrOutOfOrderSequence)
            }

            // 6. Steering revision & display generation checks
            if update.steeringRevision != steeringRevision {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] stale steering rev \(update.steeringRevision) != \(steeringRevision)")
                return .rejected(commandID: update.commandID, reason: .staleSteeringRevision)
            }

            if update.displayGeneration != displayGeneration {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] stale display gen \(update.displayGeneration) != \(displayGeneration)")
                return .rejected(commandID: update.commandID, reason: .staleDisplayGeneration)
            }

            // 7. Handle immediate session/control commands
            if update.kind == .clearAnnotations && update.op == .ready {
                lastSequence[origin] = update.sequenceID
                consumedCommandIDs.insert(update.commandID)
                activePreviews.removeAll()
                return .annotationsCleared(update.payload)
            }

            if update.kind == .task, let title = update.payload.taskTitle, !title.isEmpty {
                lastSequence[origin] = update.sequenceID
                activeTaskLabel = title
                if update.op == .ready { consumedCommandIDs.insert(update.commandID) }
                return .taskStatusUpdated(title)
            }

            if update.kind == .cancelConfirmation {
                lastSequence[origin] = update.sequenceID
                if update.op == .ready {
                    consumedCommandIDs.insert(update.commandID)
                    let cancelledID = pendingReview?.commandID ?? update.commandID
                    pendingReview = nil
                    pendingReviewPayload = nil
                    return .reviewCancelled(cancelledID)
                }
                return .taskStatusUpdated("Cancelling confirmation")
            }

            // 8. Handle cancellation of an in-progress command
            if update.op == .cancelled {
                lastSequence[origin] = update.sequenceID
                activePreviews.removeValue(forKey: update.commandID)
                consumedCommandIDs.insert(update.commandID)
                return .cancelled(commandID: update.commandID)
            }

            // 9. Resolve immutable source observation & verify epoch
            guard let sourceObs = observationsByFrameID[update.sourceFrameID] else {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] unknown source frame \(update.sourceFrameID)")
                return .rejected(commandID: update.commandID, reason: .unknownSourceObservation)
            }

            guard sourceObs.epoch == stateEpoch,
                  sourceObs.captureNTPMS >= retiredCaptureNTPBefore
            else {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(update.commandID)] stale epoch \(sourceObs.epoch) != \(stateEpoch)")
                return .rejected(commandID: update.commandID, reason: .staleEpoch)
            }

            guard sourceObs.displayGeneration == displayGeneration else {
                telemetry.staleCommandsRejected += 1
                return .rejected(commandID: update.commandID, reason: .staleDisplayGeneration)
            }

            // Sequence accepted
            lastSequence[origin] = update.sequenceID
            telemetry.acceptedCommands += 1

            let pictureAgeMS = LiveClock.elapsedMilliseconds(since: sourceObs.captureMonotonicNS, now: nowNS)
            telemetry.lastPictureAgeMS = pictureAgeMS

            switch update.op {
            case .begin:
                let active = ActivePreviewCommand(
                    commandID: update.commandID,
                    connectionNamespace: update.connectionNamespace,
                    sequenceID: update.sequenceID,
                    kind: update.kind,
                    sourceObservation: sourceObs,
                    steeringRevision: update.steeringRevision,
                    displayGeneration: update.displayGeneration,
                    startedMonotonicNS: nowNS,
                    points: update.payload.points,
                    inkKind: update.payload.inkKind,
                    inkStyle: update.payload.inkStyle ?? InkStyle(
                        smoothing: preferences.rasterSmoothing,
                        speedMultiplier: preferences.rasterSpeedMultiplier
                    ),
                    labelText: update.payload.labelText,
                    payload: update.payload
                )
                activePreviews[update.commandID] = active
                replyProgress.previewedInkPoints += update.payload.points.count
                if update.payload.beginsTyping {
                    replyProgress.typingStarted = true
                }
                telemetry.lastFirstVisibleMarkMS = LiveClock.elapsedMilliseconds(since: update.arrivedMonotonicNS, now: nowNS)
                return .previewUpdated(active)

            case .delta:
                guard var existing = activePreviews[update.commandID] else {
                    // Treat delta without begin as implicit begin for resilience on partial SSE chunks
                    let active = ActivePreviewCommand(
                        commandID: update.commandID,
                        connectionNamespace: update.connectionNamespace,
                        sequenceID: update.sequenceID,
                        kind: update.kind,
                        sourceObservation: sourceObs,
                        steeringRevision: update.steeringRevision,
                        displayGeneration: update.displayGeneration,
                        startedMonotonicNS: nowNS,
                        points: update.payload.points,
                        inkKind: update.payload.inkKind,
                        inkStyle: update.payload.inkStyle ?? InkStyle(),
                        labelText: update.payload.labelText,
                        payload: update.payload
                    )
                    activePreviews[update.commandID] = active
                    return .previewUpdated(active)
                }
                if update.kind == .showWidget {
                    existing.payload = update.payload
                    existing.points = update.payload.points
                } else if !update.payload.points.isEmpty {
                    existing.points.append(contentsOf: update.payload.points)
                    existing.payload.points = existing.points
                    replyProgress.previewedInkPoints += update.payload.points.count
                }
                if let inkKind = update.payload.inkKind {
                    existing.inkKind = inkKind
                    existing.payload.inkKind = inkKind
                }
                if let inkStyle = update.payload.inkStyle {
                    existing.inkStyle = inkStyle
                    existing.payload.inkStyle = inkStyle
                }
                if let appendedLabel = update.payload.labelText {
                    existing.labelText = (existing.labelText ?? "") + appendedLabel
                }
                if let appendedText = update.payload.text {
                    existing.payload.text = (existing.payload.text ?? "") + appendedText
                }
                activePreviews[update.commandID] = existing
                return .previewUpdated(existing)

            case .ready:
                // Consume once even if downstream validation fails!
                let existing = activePreviews.removeValue(forKey: update.commandID)
                consumedCommandIDs.insert(update.commandID)

                // The ready payload is complete; the streamed preview contributes points and partial text.
                let prior = existing?.payload
                var mergedPayload = update.payload
                mergedPayload.points = update.kind == .showWidget ? update.payload.points : (existing?.points ?? []) + update.payload.points
                mergedPayload.inkKind = update.payload.inkKind ?? prior?.inkKind
                mergedPayload.inkStyle = update.payload.inkStyle ?? prior?.inkStyle
                mergedPayload.text = update.payload.text.flatMap { $0.isEmpty ? nil : $0 } ?? prior?.text
                mergedPayload.labelText = update.payload.labelText.flatMap { $0.isEmpty ? nil : $0 } ?? prior?.labelText
                mergedPayload.elementToken = update.payload.elementToken ?? prior?.elementToken
                mergedPayload.targetLabel = update.payload.targetLabel ?? prior?.targetLabel
                mergedPayload.toolCallID = update.payload.toolCallID ?? prior?.toolCallID
                mergedPayload.highlighter = update.payload.highlighter || (prior?.highlighter ?? false)
                mergedPayload.requiresReview = update.payload.requiresReview || (prior?.requiresReview ?? false)
                mergedPayload.beginsTyping = update.payload.beginsTyping || (prior?.beginsTyping ?? false)

                let finalized = ActivePreviewCommand(
                    commandID: update.commandID,
                    connectionNamespace: update.connectionNamespace,
                    sequenceID: update.sequenceID,
                    kind: update.kind,
                    sourceObservation: sourceObs,
                    steeringRevision: update.steeringRevision,
                    displayGeneration: update.displayGeneration,
                    startedMonotonicNS: existing?.startedMonotonicNS ?? nowNS,
                    points: mergedPayload.points,
                    inkKind: mergedPayload.inkKind ?? existing?.inkKind,
                    inkStyle: mergedPayload.inkStyle ?? existing?.inkStyle ?? InkStyle(),
                    labelText: mergedPayload.labelText ?? existing?.labelText,
                    payload: mergedPayload
                )

                // Annotation-only commands commit cleanly to local overlay without touching OS input
                if update.kind.isAnnotationOnly {
                    let timing = CommandTimingSample(
                        commandID: update.commandID,
                        kind: update.kind,
                        captureToReadyMS: pictureAgeMS,
                        readyToStartMS: LiveClock.elapsedMilliseconds(since: update.arrivedMonotonicNS, now: nowNS),
                        executionMS: 0,
                        pictureAgeAtResponseMS: pictureAgeMS
                    )
                    telemetry.timingSamples.append(timing)
                    return .annotationCommitted(finalized)
                }

                // Read-only guidance mode blocks OS input injection
                if preferences.guideOnly && (update.kind.injectsOSInput || update.kind == .openApp) {
                    telemetry.staleCommandsRejected += 1
                    recordEventLocked("reject", "[\(update.commandID)] blocked by read-only guidance mode")
                    return .rejected(commandID: update.commandID, reason: .readOnlyModeActive)
                }

                // Pending Action Review blocks further OS actions (except explicit cancelConfirmation)
                if pendingReview != nil && update.kind != .cancelConfirmation {
                    telemetry.staleCommandsRejected += 1
                    return .rejected(commandID: update.commandID, reason: .pendingReviewBlocksExecution)
                }

                // Quiet period check against recent physical user input
                if isInsideQuietPeriodLocked(for: update.kind, nowNS: inputClock()) {
                    telemetry.staleCommandsRejected += 1
                    recordEventLocked("reject", "[\(update.commandID)] blocked by physical input quiet period")
                    return .rejected(commandID: update.commandID, reason: .quietPeriodActive)
                }

                // Mandatory live observation re-validation (window bounds + target crop hash + lease + AX token)
                let currentLive = liveObservation ?? latestObservation
                guard let currentLive,
                      currentLive.epoch == stateEpoch,
                      sourceObs.matchesLiveTarget(currentLive)
                else {
                    telemetry.staleCommandsRejected += 1
                    recordEventLocked("reject", "[\(update.commandID)] Skipped command: stale input context (target changed)")
                    return .rejected(commandID: update.commandID, reason: .targetMovedOrContentChanged)
                }

                // Map target point in CoreGraphics desktop coordinates (falling back to AX element center)
                let targetCG: CGPoint? = mergedPayload.points.last.map { pt in
                    mergedPayload.normalizedCoordinates
                        ? sourceObs.transform.normalizedToCGDesktop(pt)
                        : pt
                } ?? mergedPayload.elementToken.flatMap { sourceObs.elementCenterCG(forToken: $0) }

                // Check Action Review policy for external/destructive clicks and guarded keyboard shortcuts
                if shouldRequireActionReview(kind: update.kind, payload: mergedPayload) {
                    let hotkeySummary = update.kind == .hotkey
                        ? mergedPayload.hotkeyChord.flatMap(Self.guardedHotkeySummary(for:))
                        : nil
                    let review = ActionReviewRequest(
                        commandID: update.commandID,
                        kind: update.kind,
                        title: mergedPayload.targetLabel ?? (hotkeySummary != nil ? "Keyboard shortcut" : update.kind.rawValue.capitalized),
                        summary: mergedPayload.reviewSummary ?? hotkeySummary ?? "Review before executing \(update.kind.rawValue) on \(mergedPayload.targetLabel ?? sourceObs.windowTitle)",
                        targetDescription: mergedPayload.targetLabel ?? mergedPayload.hotkeyChord ?? sourceObs.windowTitle,
                        sourceObservation: sourceObs
                    )
                    pendingReview = review
                    pendingReviewPayload = (finalized, targetCG)
                    activeTaskLabel = "Review required"
                    recordEventLocked("review", "Action review requested for \(update.commandID): \(review.summary)")
                    return .reviewRequired(review)
                }

                let proposal = ValidatedActionProposal(
                    commandID: update.commandID,
                    toolCallID: mergedPayload.toolCallID ?? "live-\(connectionNamespace)-\(update.sequenceID)-\(update.commandID)",
                    kind: update.kind,
                    sourceObservation: sourceObs,
                    validatedAtMonotonicNS: nowNS,
                    payload: mergedPayload,
                    targetPointCG: targetCG,
                    approvedByReview: nil
                )
                return .actionReady(proposal)

            case .cancelled:
                return .cancelled(commandID: update.commandID)
            }
        }
    }

    // MARK: - Action Review Resolution

    public func resolvePendingReview(
        decision: ReviewDecision,
        liveObservation: Observation? = nil
    ) -> Result<ValidatedActionProposal, SessionRejectionReason> {
        withLock {
            guard let review = pendingReview, let stashed = pendingReviewPayload else {
                return .failure(.cancelled)
            }
            pendingReview = nil
            pendingReviewPayload = nil

            guard decision == .approved || decision == .approvedWithVoice else {
                recordEventLocked("review", "User \(decision.rawValue) action \(review.commandID)")
                return .failure(.cancelled)
            }

            let currentLive = liveObservation ?? latestObservation
            guard let currentLive,
                  currentLive.epoch == stateEpoch,
                  review.sourceObservation.matchesLiveTarget(currentLive)
            else {
                telemetry.staleCommandsRejected += 1
                recordEventLocked("reject", "[\(review.commandID)] target changed during review")
                return .failure(.targetMovedOrContentChanged)
            }

            let proposal = ValidatedActionProposal(
                commandID: review.commandID,
                toolCallID: stashed.command.payload.toolCallID ?? "live-reviewed-\(connectionNamespace)-\(review.commandID)",
                kind: stashed.command.kind,
                sourceObservation: review.sourceObservation,
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                payload: stashed.command.payload,
                targetPointCG: stashed.targetPointCG,
                approvedByReview: decision
            )
            recordEventLocked("review", "Approved (\(decision.rawValue)) \(review.commandID)")
            return .success(proposal)
        }
    }

    // MARK: - Dispatch Lifecycle & Typing Tracking

    public func markActionDispatched(_ commandID: String, kind: CommandKind, plannedText: String? = nil) {
        withLock {
            inFlightDispatchedCommandIDs.insert(commandID)
            if kind == .text, let plannedText {
                activeTyping = LiveTypingTracker(commandID: commandID, plannedText: plannedText)
                periodGuard.reset()
            }
        }
    }

    public func sanitizeAndRecordTypingChunk(commandID: String, rawChunk: String) -> String? {
        withLock {
            guard var tracker = activeTyping, tracker.commandID == commandID, !tracker.interrupted else {
                return nil
            }
            let safe = periodGuard.sanitizeChunk(rawChunk)
            tracker.recordChunkSent(safe)
            activeTyping = tracker
            telemetry.charactersTyped += UInt64(safe.count)
            return safe
        }
    }

    public func markActionCompleted(
        _ commandID: String,
        kind: CommandKind,
        executionMS: Double,
        sourceObservation: Observation
    ) {
        withLock {
            inFlightDispatchedCommandIDs.remove(commandID)
            telemetry.executedActions += 1
            if kind == .click || kind == .doubleClick || kind == .rightClick {
                telemetry.clicks += 1
            } else if kind == .hotkey {
                telemetry.keyPresses += 1
            }
            let nowNS = LiveClock.monotonicNanoseconds()
            let pictureAgeMS = LiveClock.elapsedMilliseconds(since: sourceObservation.captureMonotonicNS, now: nowNS)
            telemetry.timingSamples.append(
                CommandTimingSample(
                    commandID: commandID,
                    kind: kind,
                    captureToReadyMS: pictureAgeMS,
                    readyToStartMS: 0,
                    executionMS: executionMS,
                    pictureAgeAtResponseMS: pictureAgeMS
                )
            )
        }
    }

    public func recordRenderFrame(durationMS: Double, fps: Double) {
        withLock {
            telemetry.renderFPS = fps
            telemetry.renderFrameSamplesMS.append(durationMS)
            if telemetry.renderFrameSamplesMS.count > 240 {
                telemetry.renderFrameSamplesMS.removeFirst()
            }
        }
    }

    public func recordCaptureStats(captured: UInt64, dropped: UInt64, dispatched: UInt64) {
        withLock {
            telemetry.capturedFrames = captured
            telemetry.droppedFrames = dropped
            telemetry.dispatchedFrames = dispatched
        }
    }

    public func snapshotTelemetry() -> LiveTelemetrySnapshot {
        withLock { telemetry }
    }

    // MARK: - Helpers

    private func isInsideQuietPeriodLocked(for kind: CommandKind, nowNS: UInt64) -> Bool {
        if lastPhysicalPointerNS > 0 {
            let elapsed = LiveClock.elapsedMilliseconds(since: lastPhysicalPointerNS, now: nowNS)
            if elapsed < Double(preferences.pointerQuietPeriodMS) { return true }
        }
        if lastPhysicalClickNS > 0 {
            let elapsed = LiveClock.elapsedMilliseconds(since: lastPhysicalClickNS, now: nowNS)
            if elapsed < Double(preferences.clickQuietPeriodMS) { return true }
        }
        if lastPhysicalKeyboardNS > 0 && (kind == .text || kind == .hotkey) {
            let elapsed = LiveClock.elapsedMilliseconds(since: lastPhysicalKeyboardNS, now: nowNS)
            if elapsed < Double(preferences.keyboardQuietPeriodMS) { return true }
        }
        return false
    }

    /// Returns a human-readable confirmation prompt when a key chord (or any step in a comma-separated run)
    /// quits an app, closes a window/tab, deletes/empties Trash, or triggers a send shortcut.
    public static func guardedHotkeySummary(for chordRun: String) -> String? {
        for rawStep in chordRun.split(separator: ",") {
            let tokens = rawStep
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
                .split(separator: "+")
                .map { token -> String in
                    switch String(token) {
                    case "command", "meta", "super", "⌘": return "cmd"
                    case "option", "alt", "⌥": return "opt"
                    case "control", "⌃": return "ctrl"
                    case "shift", "⇧": return "shift"
                    case "backspace", "delete", "del", "⌫": return "backspace"
                    case "escape", "esc", "⎋": return "esc"
                    default: return String(token)
                    }
                }
            guard !tokens.isEmpty else { continue }
            let mods = Set(tokens.dropLast())
            let key = tokens.last ?? ""
            guard mods.contains("cmd") else { continue }
            if key == "q" && mods == ["cmd"] {
                return "Quit app (⌘Q)?"
            }
            if key == "w" && (mods == ["cmd"] || mods == ["cmd", "shift"]) {
                return "Close window or tab (⌘W)?"
            }
            if key == "esc" && mods == ["cmd", "opt"] {
                return "Force quit app (⌥⌘⎋)?"
            }
            if key == "backspace" && mods.contains("shift") {
                return "Empty Trash (⇧⌘⌫)?"
            }
            if key == "backspace" && mods == ["cmd"] {
                return "Delete or move to Trash (⌘⌫)?"
            }
            if key == "d" && mods == ["cmd", "shift"] {
                return "Send message or email (⇧⌘D)?"
            }
        }
        return nil
    }

    func shouldRequireActionReview(kind: CommandKind, payload: CommandPayload) -> Bool {
        if payload.requiresReview {
            return true
        }
        if kind == .hotkey, let chord = payload.hotkeyChord, Self.guardedHotkeySummary(for: chord) != nil {
            return true
        }
        // Only what is being clicked or pressed counts; ordinary typed prose never triggers a review.
        guard ([.click, .doubleClick, .rightClick] as [CommandKind]).contains(kind) else { return false }
        let corpus = [payload.targetLabel, payload.reviewSummary]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        for kw in Self.guardedKeywords {
            if corpus.range(of: "\\b\(kw)\\b", options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }
}

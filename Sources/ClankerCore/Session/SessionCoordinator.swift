import CoreGraphics
import Foundation

/// Serializes all observation registration, streaming command ingestion, steering invalidation,
/// physical input takeover, Action review gating, and Computah action validation.
public final class LiveSessionCoordinator: @unchecked Sendable {
    private let lock = NSLock()

    // Independent monotonic generations & revisions
    public private(set) var stateEpoch: UInt64 = 0
    public private(set) var steeringRevision: UInt64 = 0
    public private(set) var displayGeneration: UInt64 = 0
    public private(set) var connectionNamespace: UInt64 = 1

    public private(set) var preferences: CompanionPreferences
    public private(set) var activeTaskLabel: String = "Ready"
    public private(set) var isPausedForLockOrSecureInput: Bool = false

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
    var pendingReviewToolCallID: String? {
        withLock { pendingReviewPayload?.command.payload.toolCallID ?? pendingReview?.commandID }
    }
    public var pendingReviewTargetPointCG: CGPoint? {
        withLock { pendingReviewPayload?.targetPointCG }
    }
    public private(set) var activeTyping: LiveTypingTracker?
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
        "pay", "checkout", "publish", "post", "transfer", "wire", "discard",
        "gönder", "sil", "öde", "yayınla", "paylaş",
        "enviar", "borrar", "eliminar", "comprar", "pagar", "publicar", "excluir", "apagar",
        "envoyer", "supprimer", "acheter", "payer", "publier",
        "senden", "löschen", "kaufen", "bezahlen", "veröffentlichen",
        "invia", "elimina", "acquista", "paga", "pubblica"
    ]
    /// Words that are harmless apart.
    private static let guardedPhrases = ["place order", "place your order", "order now", "confirm order", "complete order", "don't save", "don’t save"]
    /// Names that are the whole button. "Close" alone is not one: it puts away popups and panels all day.
    private static let guardedNames: Set<String> = [
        "quit", "quit anyway", "force quit", "close window", "çık", "beenden", "quitter", "salir", "sair", "esci", "終了", "退出", "종료"]
    // Written without spaces, so any place in the name counts.
    private static let guardedParts = ["发送", "刪除", "删除", "购买", "支付", "发布", "送信", "削除", "購入", "投稿", "보내기", "삭제", "구매", "결제"]

    /// The keys that come next go to an Open or Save panel.
    var inFilePanel = false

    var inputClock: @Sendable () -> UInt64

    public convenience init(preferences: CompanionPreferences = CompanionPreferences()) {
        self.init(preferences: preferences, inputClock: { LiveClock.monotonicNanoseconds() })
    }

    init(preferences: CompanionPreferences, inputClock: @escaping @Sendable () -> UInt64) {
        self.inputClock = inputClock
        self.preferences = preferences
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

    // MARK: - Immediate Local Takeover, Steering & Cancellation

    /// Triggered synchronously when the user speaks/types a steering instruction (e.g. "actually, the other one").
    /// Cancels active previews and bumps `steeringRevision` BEFORE any network cancellation.
    @discardableResult
    public func steer(instruction: String) -> (steeringRevision: UInt64, cancelledIDs: [String], cancelLatencyMS: Double) {
        let startNS = LiveClock.monotonicNanoseconds()
        return withLock {
            steeringRevision += 1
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
                    update, source: sourceObs, startedMonotonicNS: nowNS, inkKind: update.payload.inkKind,
                    inkStyle: update.payload.inkStyle ?? InkStyle(smoothing: preferences.rasterSmoothing,
                                                                  speedMultiplier: preferences.rasterSpeedMultiplier),
                    labelText: update.payload.labelText)
                activePreviews[update.commandID] = active
                telemetry.lastFirstVisibleMarkMS = LiveClock.elapsedMilliseconds(since: update.arrivedMonotonicNS, now: nowNS)
                return .previewUpdated(active)

            case .delta:
                guard var existing = activePreviews[update.commandID] else {
                    // Treat delta without begin as implicit begin for resilience on partial SSE chunks
                    let active = ActivePreviewCommand(
                        update, source: sourceObs, startedMonotonicNS: nowNS, inkKind: update.payload.inkKind,
                        inkStyle: update.payload.inkStyle ?? InkStyle(), labelText: update.payload.labelText)
                    activePreviews[update.commandID] = active
                    return .previewUpdated(active)
                }
                if update.kind == .showWidget {
                    existing.payload = update.payload
                    existing.points = update.payload.points
                } else if !update.payload.points.isEmpty {
                    existing.points.append(contentsOf: update.payload.points)
                    existing.payload.points = existing.points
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
                    update, source: sourceObs, startedMonotonicNS: existing?.startedMonotonicNS ?? nowNS, payload: mergedPayload,
                    inkKind: mergedPayload.inkKind ?? existing?.inkKind,
                    inkStyle: mergedPayload.inkStyle ?? existing?.inkStyle ?? InkStyle(),
                    labelText: mergedPayload.labelText ?? existing?.labelText)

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
                if preferences.guideOnly && update.kind.actsInApps {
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
                        ? mergedPayload.hotkeyChord.flatMap { Self.guardedHotkeySummary(for: $0, inFilePanel: inFilePanel) }
                        : nil
                    // Keep the local warning first. The call may also name recipients or affected files.
                    var summary = hotkeySummary ?? mergedPayload.reviewSummary
                    if let warning = hotkeySummary, let detail = mergedPayload.reviewSummary,
                       !detail.isEmpty, detail != warning {
                        summary = "\(warning) \(detail)"
                    }
                    let review = ActionReviewRequest(
                        commandID: update.commandID,
                        kind: update.kind,
                        title: mergedPayload.targetLabel ?? (hotkeySummary != nil ? "Keyboard shortcut" : update.kind.rawValue.capitalized),
                        summary: summary ?? "Review before executing \(update.kind.rawValue) on \(mergedPayload.targetLabel ?? sourceObs.windowTitle)",
                        targetDescription: mergedPayload.targetLabel ?? mergedPayload.hotkeyChord ?? sourceObs.windowTitle,
                        sourceObservation: sourceObs
                    )
                    pendingReview = review
                    pendingReviewPayload = (finalized, targetCG)
                    activeTaskLabel = "Review required"
                    recordEventLocked("review", "Action review requested for \(update.kind.rawValue) [\(update.commandID)]")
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

    /// A process-bound quit has no screenshot or focus target. Apply the same session
    /// and physical-input gates as a shortcut without allowing a provider to claim user intent.
    var allowsNamedAppQuit: Bool {
        withLock {
            !preferences.guideOnly && !isPausedForLockOrSecureInput && pendingReview == nil &&
                !isInsideQuietPeriodLocked(for: .hotkey, nowNS: inputClock())
        }
    }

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

    /// A run's chords by the spellings the driver's normalize_key_chord accepts.
    private static func chords(in run: String?) -> [(mods: Set<String>, key: String)] {
        (run ?? "").split(separator: ",").compactMap { step in
            let tokens = step.lowercased().filter { !$0.isWhitespace }.split(separator: "+").map { token -> String in
                switch String(token) {
                case "command", "meta", "super", "super_l", "super_r", "win", "⌘": "cmd"
                case "option", "alt", "alt_l", "alt_r", "⌥": "opt"
                case "control", "control_l", "control_r", "⌃": "ctrl"
                case "shift_l", "shift_r", "⇧": "shift"
                case "delete", "del", "⌫", "forward_delete", "forward-delete", "forwarddelete", "fwd_delete", "fwddelete": "backspace"
                case "escape", "⎋": "esc"
                case "enter", "numpadenter", "kp_enter", "kpenter": "return"
                default: String(token)
                }
            }
            return tokens.last.map { (Set(tokens.dropLast()), $0) }
        }
    }

    /// Returns a human-readable confirmation prompt when a key chord (or any step in a comma-separated run)
    /// quits an app, closes a window/tab, deletes/empties Trash, or triggers a send shortcut.
    public static func guardedHotkeySummary(for chordRun: String, inFilePanel: Bool = false) -> String? {
        for (mods, key) in chords(in: chordRun) where mods.contains("cmd") {
            // With Option too: ⌥⌘Q quits, ⌥⌘W closes every window. ⌃⌘Q locks the screen, and the driver never sends it.
            if key == "q" && !mods.contains("ctrl") {
                return "Quit app (⌘Q)?"
            }
            if key == "w" {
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
            if key == "d" && mods == ["cmd", "shift"] && !inFilePanel {
                return "Send message or email (⇧⌘D)?"
            }
        }
        return nil
    }

    /// Whether pressing a control with this name sends, buys, posts or deletes something. A long name is a headline
    /// or a message that happens to use the word, not the button that does it.
    static func isConsequential(label: String) -> Bool {
        let words = label.lowercased().split { !$0.isLetter }.map(String.init)
        if guardedNames.contains(label.lowercased()) { return true }
        return words.count <= 5 && (words.contains { guardedKeywords.contains($0) } || guardedPhrases.contains(where: label.lowercased().contains)) || label.count <= 12 && guardedParts.contains(where: label.contains)
    }

    enum ReturnKey { case plain, withCommand }

    /// How a run of chords presses Return: alone or with ⌘ or ⌃, which is how most apps send. Nil when it doesn't.
    static func returnKey(in chordRun: String?) -> ReturnKey? {
        let found = chords(in: chordRun).filter { $0.key == "return" && $0.mods.isSubset(of: ["cmd", "ctrl"]) }
        return found.isEmpty ? nil : found.allSatisfy(\.mods.isEmpty) ? .plain : .withCommand
    }

    /// Whether a run ends on a shortcut that brings up an Open or Save panel, or the folder box in one.
    static func opensPanel(_ chordRun: String?) -> Bool {
        guard let last = chords(in: chordRun).last else { return false }
        return last.mods == ["cmd"] && ["o", "s"].contains(last.key) || last.mods == ["cmd", "shift"] && ["s", "g"].contains(last.key)
    }

    /// Whether a run presses this key with nothing held: Space, or Delete.
    static func presses(_ key: String, in chordRun: String?) -> Bool { chords(in: chordRun).contains { $0.key == key && $0.mods.isEmpty } }

    private static let messageWords: Set<String> = [
        "message", "messages", "imessage", "reply", "comment", "chat", "tweet", "mesaj", "yanıt", "yanıtla", "yorum", "sohbet",
        "mensaje", "respuesta", "responder", "comentario", "mensagem", "resposta", "comentário", "répondre", "réponse", "commentaire",
        "nachricht", "antwort", "antworten", "kommentar", "messaggio", "risposta", "rispondi", "commento"]

    /// The parts of a mail. Return in them is harmless; ⌘Return sends it from any of them.
    private static let mailWords: Set<String> = [
        "body", "subject", "recipients", "to", "cc", "bcc", "konu", "kime", "asunto", "para", "assunto", "objet", "à", "betreff", "an", "oggetto"]

    /// Whether Return in a field with this name sends what is in it: a chat, a reply, a comment. Not a search through messages.
    static func returnSends(from field: String, by key: ReturnKey = .plain) -> Bool {
        let words = Set(field.lowercased().split { !$0.isLetter }.map(String.init))
        if key == .withCommand, !words.isDisjoint(with: mailWords) { return true }
        guard words.isDisjoint(with: ["body", "subject", "search", "find", "filter", "ara", "buscar", "suche", "rechercher", "cerca"]) else { return false }
        return !words.isDisjoint(with: messageWords) || ["消息", "留言", "评论", "メッセージ", "コメント", "메시지", "댓글"].contains(where: field.contains)
    }

    func shouldRequireActionReview(kind: CommandKind, payload: CommandPayload) -> Bool {
        if payload.requiresReview {
            return true
        }
        if kind == .hotkey, let chord = payload.hotkeyChord, Self.guardedHotkeySummary(for: chord, inFilePanel: inFilePanel) != nil {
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

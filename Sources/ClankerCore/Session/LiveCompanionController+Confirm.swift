import CoreGraphics
import Foundation

/// Confirmations and action reviews: the on-screen well, click/Tab/voice answers, and review approval.
extension LiveCompanionController {
    private func resolveActiveConfirm(approved: Bool) {
        guard let active = activeConfirm else { return }
        _ = overlayEngine.resolveConfirm(id: active.id, approved: approved)
        redrawOverlay()
    }

    /// Clicks that land on our own composer or floating widget panels must never be intercepted
    /// as an accidental confirmation approval (e.g., clicking Stop or a widget button near the well).
    public nonisolated static func shouldInterceptConfirmClick(
        windowNumber: Int?,
        excludedControlWindowNumbers: Set<CGWindowID>
    ) -> Bool {
        guard let num = windowNumber, num > 0 else { return true }
        return !excludedControlWindowNumbers.contains(CGWindowID(num))
    }

    /// Approves a waiting confirmation if `pointCG` is near its target.
    @discardableResult
    public func handleConfirmClick(atCGPoint pointCG: CGPoint) -> Bool {
        guard let active = activeConfirm, overlayEngine.confirmState(id: active.id)?.hasTarget == true,
              hypot(pointCG.x - active.anchorCG.x, pointCG.y - active.anchorCG.y) <= confirmClickApproveRadiusPts
        else { return false }
        resolveActiveConfirm(approved: true)
        return true
    }

    /// Approves the waiting confirmation (Tab).
    @discardableResult
    public func handleConfirmTabKey() -> Bool {
        guard activeConfirm != nil else { return false }
        resolveActiveConfirm(approved: true)
        return true
    }

    /// Cancels a waiting confirmation (Stop, Esc, or `cancel_confirm`).
    @discardableResult
    public func cancelConfirm(id: String? = nil) -> Bool {
        let resolved = overlayEngine.resolveConfirm(id: id ?? activeConfirm?.id, approved: false)
        redrawOverlay()
        return resolved != nil
    }

    /// Only the visible decision being read can extend its deadline.
    public func notePendingReviewScrolled(expected review: ActionReviewRequest) {
        guard pendingReview == review, coordinator.pendingReview == review,
              activeConfirm?.id == review.commandID else { return }
        overlayEngine.extendReviewForReading(id: review.commandID)
    }

    /// Shows a confirmation well/pill and waits for it. Only `.approved` lets the action proceed; timeout cancels.
    /// Without a `target` it sits in the middle of the window it is about.
    func awaitOverlayConfirm(id: String, target: CGPoint?, on source: Observation, label: String, startEpoch: UInt64, usesComposerCard: Bool = false,
                             targetRectCG: CGRect? = nil, ownerID: String? = nil, accentColor: AgentColor = .cobalt) async -> ConfirmToolOutcome {
        let target = target ?? targetRectCG.map { CGPoint(x: $0.midX, y: $0.midY) }
        let anchorCG = target ?? CGPoint(x: source.windowBoundsCG.midX, y: source.windowBoundsCG.midY)
        let slotOwner = ownerID ?? "main"
        let connection = coordinator.connectionNamespace
        guard await confirmTurn.acquire(ownerID: slotOwner, isMain: ownerID == nil) else { return .cancelled }
        defer { Task { await self.confirmTurn.release(ownerID: slotOwner) } }
        var stillAsked: Bool { isCurrent(startEpoch) && coordinator.connectionNamespace == connection }
        guard stillAsked, !usesComposerCard || coordinator.pendingReview?.commandID == id else { return .cancelled }

        if ownerID == nil {
            // A visible question ends the speech continuation window, even after refusal.
            lastVoiceSubmit?.hasVisibleAction = true
            if usesComposerCard { voiceReviewCount?.policy += 1 } else { voiceReviewCount?.tool += 1 }
        }
        activeConfirm = (id: id, anchorCG: anchorCG, label: label)
        overlayEngine.presentConfirm(id: id, anchorCG: anchorCG, text: label, durationMS: defaultConfirmDurationMS, hasTarget: target != nil,
                                     usesComposerCard: usesComposerCard, targetRectCG: targetRectCG, ownerID: ownerID, accentColor: accentColor)
        redrawOverlay()
        taskLabel = usesComposerCard ? "Waiting for you" : "Confirm: \(label)"
        refreshUIState()
        var outcome: ConfirmToolOutcome?
        let start = LiveClock.monotonicNanoseconds()
        let wake = AsyncStream<Void>.makeStream()
        let previousOnResolved = overlayEngine.onConfirmResolved
        overlayEngine.onConfirmResolved = {
            previousOnResolved?()
            wake.continuation.yield()
        }
        defer {
            overlayEngine.onConfirmResolved = previousOnResolved
            wake.continuation.finish()
        }
        var iterator = wake.stream.makeAsyncIterator()
        while outcome == nil, stillAsked {
            let state = overlayEngine.confirmState(id: id)
            switch state?.outcome {
            case .waiting?:
                let remaining = (state!.createdAtSec + state!.durationSec) - LiveClock.monotonicSeconds()
                if remaining <= 0 {
                    redrawOverlay()
                    continue
                }
                let slice = min(0.15, max(0.005, remaining))
                let timer = Task {
                    guard (try? await Task.sleep(for: .seconds(slice))) != nil else { return }
                    wake.continuation.yield()
                }
                _ = await iterator.next()
                timer.cancel()
            case .approved?: outcome = .approved
            case .cancelled?: outcome = .cancelled
            case .elapsed?, nil: outcome = .timeout
            }
        }
        if outcome == nil {
            overlayEngine.resolveConfirm(id: id, approved: false)
        }
        redrawOverlay()
        if activeConfirm?.id == id { activeConfirm = nil }
        let answer = outcome ?? .cancelled
        Self.log("review source=\(usesComposerCard ? "policy" : "tool") target=\(target != nil) outcome=\(answer.rawValue) "
            + "duration=\(Int(LiveClock.elapsedMilliseconds(since: start)))ms")
        return answer
    }

    public func approvePendingReview(viaVoice: Bool = false, expected: ActionReviewRequest? = nil) {
        guard let review = coordinator.pendingReview, expected == nil || review == expected else { return }
        let id = review.commandID
        guard activeConfirm?.id == id else { return }
        // The input monitor may have resolved this prompt before the controller woke up.
        let resultAtInput = overlayEngine.resolveConfirm(id: id, approved: true)
            ?? overlayEngine.confirmState(id: id)?.outcome
        guard resultAtInput == .approved else {
            return denyPendingReview(outcome: resultAtInput == .cancelled ? .cancelled : .timeout, expected: review)
        }
        activeConfirm = nil
        executeApprovedReview(review, viaVoice: viaVoice)
    }

    /// Only reached from the live card or the completed wait for this exact review.
    func executeApprovedReview(_ review: ActionReviewRequest, viaVoice: Bool = false) {
        guard coordinator.pendingReview == review else { return }
        let callID = coordinator.pendingReviewToolCallID
        switch coordinator.resolvePendingReview(decision: viaVoice ? .approvedWithVoice : .approved, liveObservation: anyObservation) {
        case .success(let proposal):
            taskLabel = "Running approved action"
            execute(proposal)
        case .failure(let reason):
            // Approval is not delivery. Close the provider's call even if revalidation failed.
            taskLabel = "Cancelled"
            reply(callID, Self.json(ok: false, error: "\(reason.rawValue): \(Self.plainProblem(reason.rawValue))"))
        }
        refreshUIState()
    }

    public func denyPendingReview(outcome: ConfirmToolOutcome = .cancelled, expected: ActionReviewRequest? = nil) {
        guard expected == nil || expected == coordinator.pendingReview else { return }
        let callID = coordinator.pendingReviewToolCallID
        if let denied = coordinator.pendingReview?.commandID {
            overlayEngine.resolveConfirm(id: denied, approved: false)
            if activeConfirm?.id == denied { activeConfirm = nil }
        }
        _ = coordinator.resolvePendingReview(decision: .denied)
        taskLabel = outcome == .timeout ? "Timed out" : "Review cancelled"
        if outcome == .timeout { lastProblem = "Nobody answered the approval, so that step didn’t run." }
        replyToDecision(callID, outcome, Self.json(["approved": false, "ok": false, "outcome": outcome.rawValue]))
        refreshUIState()
    }

    nonisolated static func json(_ outcome: ConfirmToolOutcome) -> String {
        json(["approved": outcome == .approved, "outcome": outcome.rawValue])
    }

    // A decision without input still goes back to the model. Time that round trip
    // separately from the countdown, without displacing an action in the same batch.
    private func replyToDecision(_ callID: String?, _ outcome: ConfirmToolOutcome, _ json: String) {
        guard let callID else { return }
        if isLive, !stoppedByUser, coordinator.latestObservation != nil, pendingStep == nil {
            var step = StepTiming(kind: "review_\(outcome.rawValue)", actionMS: 0, doneNS: LiveClock.monotonicNanoseconds())
            step.actions = 0
            pendingStep = step
        }
        reply(callID, json)
    }

    func executeConfirmTool(_ proposal: ValidatedActionProposal) {
        let epoch = coordinator.stateEpoch, source = proposal.sourceObservation
        let label = (proposal.payload.labelText ?? proposal.payload.targetLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        inOrder(proposal.toolCallID) { this in
            guard this.isCurrent(epoch) else { return }
            let outcome = await this.awaitOverlayConfirm(
                id: proposal.commandID, target: proposal.targetPointCG, on: source, label: label.isEmpty ? "Confirm action" : label,
                startEpoch: epoch, targetRectCG: proposal.payload.targetRectCG(on: source))
            if outcome != .approved {
                this.confirmDenials += 1
                this.lastProblem = outcome == .timeout ? "The confirmation timed out, so that step didn't run." : "You declined that step."
            }
            if this.isCurrent(epoch) { this.replyToDecision(proposal.toolCallID, outcome, Self.json(outcome)) }
        }
    }
}

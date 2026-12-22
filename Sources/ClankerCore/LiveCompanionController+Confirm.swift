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

    /// A spoken approval ("yes", "go ahead") or refusal ("no", "cancel") while a confirmation waits.
    @discardableResult
    public func handleConfirmVoiceTranscript(_ text: String) -> Bool {
        guard activeConfirm != nil || pendingReview != nil else { return false }
        let normalized = text.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        let approve: Set<String> = ["yes", "yeah", "yep", "yup", "confirm", "confirmed", "approve", "approved", "do it", "go ahead",
                                    "proceed", "ok", "okay", "sure", "send it", "post it", "delete it"]
        let deny: Set<String> = ["no", "nope", "cancel", "stop", "abort", "dont", "don't", "never mind", "nevermind", "deny"]
        guard approve.contains(normalized) || deny.contains(normalized) else { return false }
        let approved = approve.contains(normalized)
        if activeConfirm != nil {
            resolveActiveConfirm(approved: approved)
        } else if !approved {
            // A refusal can cancel a queued review. A yes only counts once it is presented.
            denyPendingReview()
        }
        return true
    }

    /// Only the visible decision being read can extend its deadline.
    public func notePendingReviewScrolled(expected review: ActionReviewRequest) {
        guard pendingReview == review, coordinator.pendingReview == review,
              activeConfirm?.id == review.commandID else { return }
        overlayEngine.extendReviewForReading(id: review.commandID)
    }

    /// Shows a confirmation well/pill and waits for it. Only `.approved` lets the action proceed; timeout cancels.
    internal func awaitOverlayConfirm(
        id: String,
        anchorCG: CGPoint,
        label: String,
        durationMS: Int,
        startEpoch: UInt64,
        hasTarget: Bool = true,
        usesComposerCard: Bool = false,
        targetRectCG: CGRect? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) async -> ConfirmToolOutcome {
        if ownerID == nil { trail?.unusable = true }
        let slotOwner = ownerID ?? "main"
        let connection = coordinator.connectionNamespace
        guard await arbitrator.acquireConfirm(ownerID: slotOwner, isMain: ownerID == nil) else { return .cancelled }
        defer { Task { await self.arbitrator.releaseConfirm(ownerID: slotOwner) } }
        guard !Task.isCancelled, !stoppedByUser, coordinator.stateEpoch == startEpoch,
              coordinator.connectionNamespace == connection,
              !usesComposerCard || coordinator.pendingReview?.commandID == id else { return .cancelled }

        if ownerID == nil {
            // A visible question ends the speech continuation window, even after refusal.
            lastVoiceSubmit?.hasVisibleAction = true
            if usesComposerCard { voiceReviewCount?.policy += 1 }
            else { voiceReviewCount?.tool += 1 }
        }
        activeConfirm = (id: id, anchorCG: anchorCG, label: label)
        // The tool sends prose, not a reliable item count. Budget about 20 characters per
        // second for an action review. The caller's duration stays the floor for short labels.
        let readingMS = usesComposerCard ? label.prefix(600).count * 50 : 0
        overlayEngine.presentConfirm(
            id: id,
            anchorCG: anchorCG,
            text: label,
            durationMS: min(30_000, max(200, durationMS, readingMS)),
            hasTarget: hasTarget, usesComposerCard: usesComposerCard,
            targetRectCG: targetRectCG,
            ownerID: ownerID,
            accentColor: accentColor
        )
        redrawOverlay()
        taskLabel = usesComposerCard ? "Waiting for you" : "Confirm: \(label)"
        refreshUIState()
        var outcome = ConfirmToolOutcome.cancelled
        let start = LiveClock.monotonicNanoseconds()
        defer {
            if activeConfirm?.id == id { activeConfirm = nil }
            let ms = Int(LiveClock.elapsedMilliseconds(since: start, now: LiveClock.monotonicNanoseconds()))
            let source = usesComposerCard ? "policy" : "tool"
            Self.log("review source=\(source) target=\(hasTarget) outcome=\(outcome.rawValue) duration=\(ms)ms")
        }
        waiting: while !Task.isCancelled && !stoppedByUser && coordinator.stateEpoch == startEpoch && coordinator.connectionNamespace == connection {
            redrawOverlay()
            switch overlayEngine.confirmState(id: id)?.outcome {
            case .waiting?:
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue waiting
            case .approved?: outcome = .approved
            case .cancelled?: outcome = .cancelled
            case .elapsed?, nil: outcome = .timeout
            }
            lastConfirmOutcome = outcome
            return outcome
        }
        _ = overlayEngine.resolveConfirm(id: id, approved: false)
        redrawOverlay()
        lastConfirmOutcome = .cancelled
        return .cancelled
    }

    public func approvePendingReview(viaVoice: Bool = false, expected: ActionReviewRequest? = nil) {
        guard let review = coordinator.pendingReview, expected == nil || review == expected else { return }
        let id = review.commandID
        guard activeConfirm?.id == id else { return }
        // The input monitor may have resolved this prompt before the controller woke up.
        let resultAtInput = overlayEngine.resolveConfirm(id: id, approved: true)
            ?? overlayEngine.confirmState(id: id)?.outcome
        guard resultAtInput == .approved else {
            denyPendingReview(outcome: resultAtInput == .cancelled ? .cancelled : .timeout, expected: review)
            return
        }
        activeConfirm = nil
        executeApprovedReview(review, viaVoice: viaVoice)
    }

    /// Only reached from the live card or the completed wait for this exact review.
    func executeApprovedReview(_ review: ActionReviewRequest, viaVoice: Bool = false) {
        guard coordinator.pendingReview == review else { return }
        let callID = coordinator.pendingReviewToolCallID
        let result = coordinator.resolvePendingReview(
            decision: viaVoice ? .approvedWithVoice : .approved,
            liveObservation: coordinator.latestObservation ?? publishFreshFixtureObservation()
        )
        pendingReview = nil
        switch result {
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
        let deniedID = coordinator.pendingReview?.commandID
        if let deniedID {
            _ = overlayEngine.resolveConfirm(id: deniedID, approved: false)
            if activeConfirm?.id == deniedID { activeConfirm = nil }
        }
        _ = coordinator.resolvePendingReview(decision: .denied)
        pendingReview = nil
        taskLabel = outcome == .timeout ? "Timed out" : "Review cancelled"
        replyToDecision(callID, outcome, "{\"approved\":false,\"ok\":false,\"outcome\":\"\(outcome.rawValue)\"}")
        refreshUIState()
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
        let epoch = coordinator.stateEpoch
        let bounds = proposal.sourceObservation.windowBoundsCG
        let targetRectCG = proposal.payload.targetRect.map { r in
            proposal.payload.normalizedCoordinates ? proposal.sourceObservation.transform.normalizedRectToCGDesktop(r).standardized : r.standardized
        }
        let target = proposal.targetPointCG ?? targetRectCG.map { CGPoint(x: $0.midX, y: $0.midY) }
        let anchorCG = target ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let label = (proposal.payload.labelText ?? proposal.payload.targetLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        inOrder(proposal.toolCallID) { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            let outcome = await self.awaitOverlayConfirm(id: proposal.commandID, anchorCG: anchorCG, label: label.isEmpty ? "Confirm action" : label,
                                                         durationMS: self.defaultConfirmDurationMS, startEpoch: epoch,
                                                         hasTarget: target != nil, targetRectCG: targetRectCG)
            if outcome != .approved {
                self.confirmDenials += 1
                self.lastProblem = outcome == .timeout ? "The confirmation timed out, so that step didn't run." : "You declined that step."
            }
            guard self.isCurrent(epoch) else { return }
            self.replyToDecision(proposal.toolCallID, outcome, "{\"approved\":\(outcome == .approved),\"outcome\":\"\(outcome.rawValue)\"}")
        }
    }
}

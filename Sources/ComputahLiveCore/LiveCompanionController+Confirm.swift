import CoreGraphics
import Foundation

/// Confirmations and action reviews: the on-screen well, click/Tab/voice answers, and review approval.
extension LiveCompanionController {
    private func resolveActiveConfirm(approved: Bool) {
        guard let active = activeConfirm else { return }
        _ = overlayEngine.resolveConfirm(id: active.id, approved: approved)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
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
        guard let active = activeConfirm,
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
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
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
        } else if approved {
            approvePendingReview(viaVoice: true)
        } else {
            denyPendingReview()
        }
        return true
    }

    /// Shows a confirmation well/pill and waits for it. Only `.approved` lets the action proceed; timeout cancels.
    internal func awaitOverlayConfirm(
        id: String,
        anchorCG: CGPoint,
        label: String,
        durationMS: Int,
        startEpoch: UInt64,
        targetRectCG: CGRect? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) async -> ConfirmToolOutcome {
        let slotOwner = ownerID ?? "main"
        let connection = coordinator.connectionNamespace
        guard await arbitrator.acquireConfirm(ownerID: slotOwner, isMain: ownerID == nil) else { return .cancelled }
        defer { Task { await self.arbitrator.releaseConfirm(ownerID: slotOwner) } }
        guard !Task.isCancelled, !stoppedByUser, coordinator.stateEpoch == startEpoch,
              coordinator.connectionNamespace == connection else { return .cancelled }

        activeConfirm = (id: id, anchorCG: anchorCG, label: label)
        overlayEngine.presentConfirm(
            id: id,
            anchorCG: anchorCG,
            text: label,
            durationMS: max(200, min(30_000, durationMS)),
            targetRectCG: targetRectCG,
            ownerID: ownerID,
            accentColor: accentColor
        )
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        taskLabel = "Confirm: \(label)"
        refreshUIState()
        defer { if activeConfirm?.id == id { activeConfirm = nil } }

        var outcome = ConfirmToolOutcome.cancelled
        waiting: while !Task.isCancelled && !stoppedByUser && coordinator.stateEpoch == startEpoch && coordinator.connectionNamespace == connection {
            renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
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
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        lastConfirmOutcome = .cancelled
        return .cancelled
    }

    public func approvePendingReview(viaVoice: Bool = false) {
        if let id = coordinator.pendingReview?.commandID {
            _ = overlayEngine.resolveConfirm(id: id, approved: true)
            if activeConfirm?.id == id { activeConfirm = nil }
        }
        let result = coordinator.resolvePendingReview(
            decision: viaVoice ? .approvedWithVoice : .approved,
            liveObservation: coordinator.latestObservation ?? publishFreshFixtureObservation()
        )
        pendingReview = nil
        switch result {
        case .success(let proposal):
            taskLabel = "Running approved action"
            execute(proposal)
        case .failure:
            taskLabel = "Cancelled"
        }
        refreshUIState()
    }

    public func denyPendingReview(outcome: ConfirmToolOutcome = .cancelled) {
        let deniedID = coordinator.pendingReview?.commandID
        if let deniedID {
            _ = overlayEngine.resolveConfirm(id: deniedID, approved: false)
            if activeConfirm?.id == deniedID { activeConfirm = nil }
        }
        _ = coordinator.resolvePendingReview(decision: .denied)
        pendingReview = nil
        taskLabel = outcome == .timeout ? "Timed out" : "Review cancelled"
        reply(deniedID, "{\"approved\":false,\"ok\":false,\"outcome\":\"\(outcome.rawValue)\"}")
        refreshUIState()
    }

    func executeConfirmTool(_ proposal: ValidatedActionProposal) {
        let epoch = coordinator.stateEpoch
        let bounds = proposal.sourceObservation.windowBoundsCG
        let anchorCG = proposal.targetPointCG ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let targetRectCG = proposal.payload.targetRect.map { r in
            proposal.payload.normalizedCoordinates ? proposal.sourceObservation.transform.normalizedRectToCGDesktop(r).standardized : r.standardized
        }
        let label = (proposal.payload.labelText ?? proposal.payload.targetLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        inOrder(proposal.toolCallID) { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            let outcome = await self.awaitOverlayConfirm(id: proposal.commandID, anchorCG: anchorCG, label: label.isEmpty ? "Confirm action" : label,
                                                         durationMS: self.defaultConfirmDurationMS, startEpoch: epoch, targetRectCG: targetRectCG)
            if outcome != .approved {
                self.confirmDenials += 1
                self.lastProblem = outcome == .timeout ? "The confirmation timed out, so that step didn't run." : "You declined that step."
            }
            guard self.isCurrent(epoch) else { return }
            self.reply(proposal.toolCallID, "{\"approved\":\(outcome == .approved),\"outcome\":\"\(outcome.rawValue)\"}")
        }
    }
}

import CoreGraphics
import Foundation

/// Helper agents: spawning, steering and stopping them, and passing their results to the main agent.
extension LiveCompanionController {
    /// Handles the main model's `spawn_helper` tool call.
    internal func handleSpawnHelperCommand(_ cmd: ActivePreviewCommand) -> String {
        let name = (cmd.payload.helperName ?? "Helper").trimmingCharacters(in: .whitespacesAndNewlines)
        let task = (cmd.payload.helperTask ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            return "{\"ok\":false,\"error\":\"spawn_helper requires a non-empty task\"}"
        }
        switch spawnHelper(name: name.isEmpty ? "Helper" : name, task: task) {
        case .success(let summary):
            let safeName = summary.name.replacingOccurrences(of: "\"", with: "\\\"")
            return "{\"ok\":true,\"helper_id\":\"\(summary.id)\",\"name\":\"\(safeName)\",\"color\":\"\(summary.color.rawValue)\",\"status\":\"running\"}"
        case .failure(let err):
            let safeErr = err.localizedDescription.replacingOccurrences(of: "\"", with: "\\\"")
            return "{\"ok\":false,\"error\":\"\(safeErr)\"}"
        }
    }

    public enum HelperSpawnError: LocalizedError, Equatable {
        case capacityReached(limit: Int)
        case emptyTask

        public var errorDescription: String? {
            switch self {
            case .capacityReached(let limit):
                return "At most \(limit) helper cursors can run at the same time."
            case .emptyTask:
                return "Helper task cannot be empty."
            }
        }
    }

    /// Spawns a concurrent helper agent with its own tinted shard cursor, color, and Terra session.
    @discardableResult
    public func spawnHelper(name: String, task: String) -> Result<HelperSummary, HelperSpawnError> {
        let cleanTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTask.isEmpty else { return .failure(.emptyTask) }

        // Reserve every slot currently visible on the orb (including fading `.done` marbles)
        // so spawning a replacement never creates 4 entries sharing a single slot.
        let usedColors = Set(activeHelpers.map(\.color))
        guard let color = AgentColor.helperPalette.first(where: { !usedColors.contains($0) }) else {
            return .failure(.capacityReached(limit: AgentColor.helperPalette.count))
        }

        let helperID = "helper-\(nextHelperSeq)"
        nextHelperSeq += 1
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
        let displayName = cleanName.isEmpty ? "Helper" : cleanName

        let summary = HelperSummary(id: helperID, name: displayName, task: cleanTask, color: color, phase: .spawning)
        activeHelpers.append(summary)

        let marble = marbleHomeCG(for: helperID)
        overlayEngine.registerHelper(id: helperID, name: displayName, color: color, orbOriginCG: marble)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)

        let runner = HelperSessionRunner(
            id: helperID,
            name: displayName,
            task: cleanTask,
            color: color,
            controller: self
        )
        helperRunners[helperID] = runner
        runner.start()
        return .success(summary)
    }

    /// The helper with this ID or display name.
    private func helperID(matching query: String) -> String? {
        guard !query.isEmpty else { return nil }
        return helperRunners[query]?.id
            ?? activeHelpers.first(where: { $0.id == query || $0.name.caseInsensitiveCompare(query) == .orderedSame })?.id
    }

    /// Steers a running helper by ID or display name with a follow-up direction.
    @discardableResult
    public func steerHelper(idOrName: String, instruction: String) -> Bool {
        let query = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let targetID = helperID(matching: query), let runner = helperRunners[targetID] else { return false }
        runner.steer(text)
        return true
    }

    /// Stops one helper by ID or display name without disturbing the main agent or other helpers.
    @discardableResult
    public func stopHelper(idOrName: String) -> Bool {
        guard let targetID = helperID(matching: idOrName.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        stopHelper(id: targetID)
        return true
    }

    /// Stops one helper agent cleanly: cancels its model session, arbitrator locks,
    /// overlay visuals, and widgets owned by it.
    public func stopHelper(id: String) {
        let runner = helperRunners.removeValue(forKey: id)
        runner?.cancel()
        activeWidgets.removeAll { $0.ownerID == id }
        overlayEngine.cancelOwner(id, toOrbCG: marbleHomeCG(for: id), reduceMotion: effectiveReduceMotion)
        activeHelpers.removeAll { $0.id == id }
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        Task { await self.arbitrator.cancelAll(for: id) }
    }

    /// Stops every active helper (called on global Stop / Esc / physical takeover).
    public func stopAllHelpers() {
        let runners = Array(helperRunners.values)
        helperRunners.removeAll()
        let ids = activeHelpers.map(\.id)
        for runner in runners { runner.cancel() }
        for id in ids {
            activeWidgets.removeAll { $0.ownerID == id }
            overlayEngine.cancelOwner(id, toOrbCG: marbleHomeCG(for: id), reduceMotion: effectiveReduceMotion)
            Task { await self.arbitrator.cancelAll(for: id) }
        }
        activeHelpers.removeAll()
    }

    internal func updateHelperState(id: String, phase: HelperPhase, note: String? = nil) {
        if let idx = activeHelpers.firstIndex(where: { $0.id == id }) {
            activeHelpers[idx].phase = phase
            if let note { activeHelpers[idx].statusNote = note }
        }
        overlayEngine.setHelperPhase(id: id, phase: phase)
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
    }

    /// The helper's own marble beside the orb: its cursor launches from there and shrinks back into it.
    func marbleHomeCG(for id: String) -> CGPoint? {
        guard let orb = orbHomeCG?() else { return nil }
        guard let index = activeHelpers.firstIndex(where: { $0.id == id }) else { return orb }
        return TeammateSlots.point(around: orb, index: index, count: activeHelpers.count)
    }

    internal func helperDidFinish(id: String, name: String, summary: String) {
        updateHelperState(id: id, phase: .done, note: summary)
        helperRunners.removeValue(forKey: id)
        enqueueHelperReport(name: name, summary: summary)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self else { return }
            self.overlayEngine.retireHelper(id: id, toOrbCG: self.marbleHomeCG(for: id), reduceMotion: self.effectiveReduceMotion)
            self.activeHelpers.removeAll { $0.id == id }
            self.renderSnapshot = self.overlayEngine.tick(reduceMotion: self.effectiveReduceMotion)
        }
    }

    /// Queues a helper's finished result and delivers it to the main agent at the next idle pause
    /// (never cutting off user speech or an active main-agent reply).
    internal func enqueueHelperReport(name: String, summary: String) {
        let clean = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = clean.isEmpty ? "\(name) finished." : "\(name) finished: \(clean)"
        pendingHelperReports.append(line)
        flushHelperReportsIfIdle()
    }

    internal func flushHelperReportsIfIdle() {
        guard !pendingHelperReports.isEmpty,
              !isUserSpeaking,
              !audioPipeline.meter.isSpeaking,
              !isSessionRunning,
              !hasWaitingConfirm,
              let adapter = modelAdapter as? LiveModelLifecycle,
              !adapter.isBusy,
              preferences.model.allowNetworkTransmission || helperTransportFactory != nil || helperHTTPTransportFactory != nil else { return }
        let reports = pendingHelperReports
        pendingHelperReports.removeAll()
        let note = "Helper update (summarize briefly for the user if helpful, or leave quiet if already visible):\n"
            + reports.joined(separator: "\n")
        let obs = coordinator.latestObservation ?? publishFreshFixtureObservation(signature: "helper-report")
        let rev = coordinator.steeringRevision
        let dispGen = coordinator.displayGeneration
        let ns = coordinator.connectionNamespace
        Task {
            await adapter.submitInstruction(
                note,
                observation: obs,
                frame: nil,
                deicticCrop: nil,
                steeringRevision: rev,
                displayGeneration: dispGen,
                connectionNamespace: ns
            )
        }
    }
}

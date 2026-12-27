import CoreGraphics
import Foundation

/// Helper agents: spawning, steering and stopping them, and passing their results to the main agent.
extension LiveCompanionController {
    /// Handles the main model's `spawn_helper` tool call.
    func spawnHelperReply(_ payload: CommandPayload) -> String {
        switch spawnHelper(name: payload.helperName ?? "", task: payload.helperTask ?? "") {
        case .success(let helper):
            Self.json(["ok": true, "helper_id": helper.id, "name": helper.name, "color": helper.color.rawValue, "status": "running"])
        case .failure(let error): Self.json(ok: false, error: error.localizedDescription)
        }
    }

    public enum HelperSpawnError: LocalizedError, Equatable {
        case capacityReached(limit: Int)
        case emptyTask

        public var errorDescription: String? {
            switch self {
            case .capacityReached(let limit): "At most \(limit) helper cursors can run at the same time."
            case .emptyTask: "Helper task cannot be empty."
            }
        }
    }

    /// Spawns a concurrent helper agent with its own tinted shard cursor, color, and Terra session.
    @discardableResult
    public func spawnHelper(name: String, task: String) -> Result<HelperSummary, HelperSpawnError> {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return .failure(.emptyTask) }

        // Reserve every slot currently visible on the orb (including fading `.done` marbles)
        // so spawning a replacement never creates 4 entries sharing a single slot.
        let used = Set(activeHelpers.map(\.color))
        guard let color = AgentColor.helperPalette.first(where: { !used.contains($0) }) else {
            return .failure(.capacityReached(limit: AgentColor.helperPalette.count))
        }

        let id = "helper-\(nextHelperSeq)"
        nextHelperSeq += 1
        let short = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
        let helper = HelperSummary(id: id, name: short.isEmpty ? "Helper" : short, task: task, color: color, phase: .spawning)
        activeHelpers.append(helper)
        overlayEngine.registerHelper(id: id, name: helper.name, color: color, orbOriginCG: marbleHomeCG(for: id))
        redrawOverlay()

        let runner = HelperSessionRunner(id: id, name: helper.name, task: task, color: color, controller: self)
        helperRunners[id] = runner
        runner.start()
        return .success(helper)
    }

    /// Helpers reach a model, or a test stands in for one.
    var helpersCanConnect: Bool {
        preferences.model.allowNetworkTransmission || helperTransportFactory != nil || helperHTTPTransportFactory != nil
    }

    /// What a helper's message goes with: the screen just taken for it, its last pinned screen, or the last one seen.
    func helperContext(_ screen: (observation: Observation, frame: CapturedFrame)? = nil, fallback: Observation? = nil) -> TurnContext {
        coordinator.context(on: screen?.observation ?? fallback ?? anyObservation)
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

    /// Stops one helper agent cleanly: cancels its model session, its place in line to ask,
    /// overlay visuals, and widgets owned by it.
    public func stopHelper(id: String) { stopHelpers([id]) }

    /// Stops every active helper (called on global Stop / Esc / physical takeover).
    public func stopAllHelpers() { stopHelpers(activeHelpers.map(\.id)) }

    private func stopHelpers(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            helperRetireTasks.removeValue(forKey: id)?.cancel()
            helperRunners.removeValue(forKey: id)?.cancel()
            activeWidgets.removeAll { $0.ownerID == id }
            if let active = activeConfirm, overlayEngine.confirmState(id: active.id)?.ownerID == id {
                clearCardReading()
                activeConfirm = nil
            }
            overlayEngine.cancelOwner(id, toOrbCG: marbleHomeCG(for: id), reduceMotion: effectiveReduceMotion)
            Task { await self.confirmTurn.cancelWaiting(for: id) }
        }
        activeHelpers.removeAll { ids.contains($0.id) }
        redrawOverlay()
    }

    func updateHelperState(id: String, phase: HelperPhase) {
        if let idx = activeHelpers.firstIndex(where: { $0.id == id }) {
            activeHelpers[idx].phase = phase
        }
        overlayEngine.setHelperPhase(id: id, phase: phase)
        redrawOverlay()
    }

    /// The helper's own marble beside the orb: its cursor launches from there and shrinks back into it.
    func marbleHomeCG(for id: String) -> CGPoint? {
        guard let orb = orbHomeCG?() else { return nil }
        guard let index = activeHelpers.firstIndex(where: { $0.id == id }) else { return orb }
        let o = helperSlotOffset?(index, activeHelpers.count) ?? TeammateSlots.offset(index: index, count: activeHelpers.count)
        return CGPoint(x: orb.x + o.dx, y: orb.y + o.dy)
    }

    func helperDidFinish(id: String, name: String, summary: String) {
        updateHelperState(id: id, phase: .done)
        helperRunners.removeValue(forKey: id)?.cancel()
        enqueueHelperReport(name: name, summary: summary)
        helperRetireTasks[id]?.cancel()
        helperRetireTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, !Task.isCancelled else { return }
            self.helperRetireTasks.removeValue(forKey: id)
            self.overlayEngine.retireHelper(id: id, toOrbCG: self.marbleHomeCG(for: id), reduceMotion: self.effectiveReduceMotion)
            self.activeHelpers.removeAll { $0.id == id }
            self.redrawOverlay()
        }
    }

    /// Queues a helper's finished result and delivers it to the main agent at the next idle pause
    /// (never cutting off user speech or an active main-agent reply).
    func enqueueHelperReport(name: String, summary: String) {
        let clean = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingHelperReports.append(clean.isEmpty ? "\(name) finished." : "\(name) finished: \(clean)")
        flushHelperReportsIfIdle()
    }

    func flushHelperReportsIfIdle() {
        guard !pendingHelperReports.isEmpty, !stoppedByUser, !isUserSpeaking, !audioPipeline.meter.isSpeaking,
              !isSessionRunning, !hasWaitingConfirm, budget?.allowsMore != false,
              let adapter = modelAdapter as? LiveModelLifecycle, !adapter.isBusy, helpersCanConnect else { return }
        let note = "Helper update (summarize briefly for the user if helpful, or leave quiet if already visible):\n"
            + pendingHelperReports.joined(separator: "\n")
        pendingHelperReports.removeAll()
        isSessionRunning = true
        refreshUIState()
        let revision = coordinator.steeringRevision
        let context = helperContext()
        trackTask { this in
            if !Task.isCancelled {
                await adapter.submit(note, in: context)
            }
            guard this.modelAdapter === adapter,
                  this.coordinator.steeringRevision == revision,
                  this.isSessionRunning,
                  !adapter.isBusy else { return }
            this.isSessionRunning = false
            this.refreshUIState()
        }
    }
}

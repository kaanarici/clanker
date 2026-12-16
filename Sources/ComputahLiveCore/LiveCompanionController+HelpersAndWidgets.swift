import CoreGraphics
import Foundation

// MARK: - Interactive Glass Widgets & Multi-Cursor Helper Orchestration

extension LiveCompanionController {

    // MARK: - Interactive Glass Widgets

    /// Finds a non-overlapping anchor for a new widget so two cards never stack directly on top of each other.
    private func nonOverlappingWidgetAnchor(
        near desired: CGPoint,
        size: CGSize,
        excludingID: String
    ) -> CGPoint {
        let others = activeWidgets.filter { $0.id != excludingID && $0.phase != .dismissing }
        guard others.contains(where: { hypot($0.anchorCG.x - desired.x, $0.anchorCG.y - desired.y) < 100 }) else {
            return desired
        }
        let home = overlayEngine.displayBoundsCG.first { $0.contains(desired) }
        let gap: CGFloat = 18
        let dx = size.width + gap
        let dy = size.height + gap
        let candidates = [
            CGPoint(x: desired.x + dx, y: desired.y),
            CGPoint(x: desired.x - dx, y: desired.y),
            CGPoint(x: desired.x, y: desired.y + dy),
            CGPoint(x: desired.x, y: desired.y - dy),
            CGPoint(x: desired.x + dx / 2, y: desired.y + 44)
        ]
        for candidate in candidates {
            let rect = CGRect(x: candidate.x - size.width / 2, y: candidate.y - size.height / 2,
                              width: size.width, height: size.height)
            if let home, !home.insetBy(dx: 16, dy: 16).contains(rect) { continue }
            let overlaps = others.contains { other in
                let otherRect = CGRect(x: other.anchorCG.x - other.size.width / 2,
                                       y: other.anchorCG.y - other.size.height / 2,
                                       width: other.size.width, height: other.size.height)
                return otherRect.insetBy(dx: -8, dy: -8).intersects(rect)
            }
            if !overlaps { return candidate }
        }
        return CGPoint(x: desired.x + 36, y: desired.y + 36)
    }

    /// Resolves an existing widget to update in place (by explicit id, command id, or matching unpinned title).
    private func matchingWidgetIndex(id: String, explicitID: String?, title: String, ownerID: String?) -> Int? {
        if let idx = activeWidgets.firstIndex(where: { $0.id == id }) { return idx }
        if explicitID == nil, !title.isEmpty {
            let norm = title.lowercased()
            if let idx = activeWidgets.firstIndex(where: {
                !$0.pinned && $0.ownerID == ownerID && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == norm
            }) {
                return idx
            }
        }
        return nil
    }

    /// Opens or updates a floating glass widget in `.building` phase while arguments stream (never raw HTML).
    internal func previewWidgetBuilding(from cmd: ActivePreviewCommand) {
        // Keep the existing card usable until a replacement is complete. Never open a
        // second placeholder over it. Only complete top-level ids arrive from the adapter.
        let widgetID = cmd.payload.drawingID ?? "widget-\(cmd.commandID)"
        if activeWidgets.contains(where: { $0.id == widgetID && $0.buildingCallID != cmd.commandID }) { return }
        let title = (cmd.payload.widgetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAnchorCG: CGPoint = {
            if let pt = cmd.points.first {
                return cmd.payload.normalizedCoordinates
                    ? cmd.sourceObservation.transform.normalizedToCGDesktop(pt)
                    : pt
            }
            let b = cmd.sourceObservation.windowBoundsCG
            return CGPoint(x: b.midX, y: b.midY)
        }()
        let size = OverlayWidgetState.clampedSize(cmd.payload.widgetSize ?? OverlayWidgetState.defaultSize)
        let streamedBlocks = cmd.payload.widgetBlocks ?? []
        if let idx = activeWidgets.firstIndex(where: { $0.buildingCallID == cmd.commandID }) {
            var next = activeWidgets[idx]
            if !title.isEmpty { next.title = title }
            if !streamedBlocks.isEmpty { next.blocks = streamedBlocks }
            if cmd.payload.widgetSize != nil { next.size = size }
            if next != activeWidgets[idx] { activeWidgets[idx] = next }
        } else {
            let anchor = nonOverlappingWidgetAnchor(near: rawAnchorCG, size: size, excludingID: widgetID)
            var preview = OverlayWidgetState(id: widgetID, title: title, blocks: streamedBlocks,
                                             anchorCG: anchor, size: size, phase: .building)
            preview.buildingCallID = cmd.commandID
            activeWidgets.append(preview)
        }
    }

    /// Commits a complete HTML/SVG/JS widget and transitions its glass card from `.building` to `.ready`.
    @discardableResult
    internal func commitWidget(
        from cmd: ActivePreviewCommand,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) -> String {
        let widgetID = cmd.payload.drawingID ?? "widget-\(cmd.commandID)"
        let title = (cmd.payload.widgetTitle ?? "Interactive view").trimmingCharacters(in: .whitespacesAndNewlines)
        let blocks = cmd.payload.widgetBlocks ?? []
        let html = cmd.payload.widgetHTML ?? ""
        let rawAnchorCG: CGPoint = {
            if let pt = cmd.points.first {
                return cmd.payload.normalizedCoordinates
                    ? cmd.sourceObservation.transform.normalizedToCGDesktop(pt)
                    : pt
            }
            let b = cmd.sourceObservation.windowBoundsCG
            return CGPoint(x: b.midX, y: b.midY)
        }()
        let size = OverlayWidgetState.fittedSize(cmd.payload.widgetSize ?? OverlayWidgetState.defaultSize, blocks: blocks)
        let now = LiveClock.monotonicSeconds()

        let previewID = "widget-\(cmd.commandID)"
        if ownerID == nil, let preview = activeWidgets.firstIndex(where: { $0.id == previewID && $0.phase == .building }) {
            let replacesCard = activeWidgets.contains { $0.phase == .ready && $0.ownerID == nil && !$0.pinned &&
                $0.title.caseInsensitiveCompare(title) == .orderedSame }
            if widgetID != previewID || replacesCard { activeWidgets.remove(at: preview) }
        }
        if let idx = matchingWidgetIndex(id: widgetID, explicitID: cmd.payload.drawingID, title: title, ownerID: ownerID) {
            var next = activeWidgets[idx]
            if !title.isEmpty { next.title = title }
            next.blocks = blocks
            next.html = html
            next.size = OverlayWidgetState.fittedSize(cmd.payload.widgetSize ?? next.size, blocks: blocks)
            next.phase = .ready
            next.buildingCallID = nil
            next.readyAtSec = now
            next.ownerID = ownerID ?? next.ownerID
            next.accentColor = accentColor
            activeWidgets[idx] = next
            return next.id
        } else {
            let anchorCG = nonOverlappingWidgetAnchor(near: rawAnchorCG, size: size, excludingID: widgetID)
            activeWidgets.append(OverlayWidgetState(
                id: widgetID,
                title: title.isEmpty ? "Interactive view" : title,
                blocks: blocks,
                html: html,
                anchorCG: anchorCG,
                size: size,
                phase: .ready,
                createdAtSec: now,
                readyAtSec: now,
                ownerID: ownerID,
                accentColor: accentColor
            ))
            return widgetID
        }
    }

    /// Programmatically present or update an interactive glass widget (useful for practice demos & tests).
    @discardableResult
    public func presentWidget(
        id: String = UUID().uuidString,
        title: String,
        blocks: [WidgetBlock] = [],
        html: String = "",
        anchorCG: CGPoint,
        size: CGSize = OverlayWidgetState.defaultSize,
        phase: WidgetPhase = .ready,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) -> String {
        let now = LiveClock.monotonicSeconds()
        let widget = OverlayWidgetState(
            id: id,
            title: title,
            blocks: blocks,
            html: html,
            anchorCG: anchorCG,
            size: size,
            phase: phase,
            createdAtSec: now,
            readyAtSec: phase == .ready ? now : nil,
            ownerID: ownerID,
            accentColor: accentColor
        )
        if let idx = activeWidgets.firstIndex(where: { $0.id == id }) {
            activeWidgets[idx] = widget
        } else {
            activeWidgets.append(widget)
        }
        return id
    }

    /// Dismisses one floating glass widget (from its × button, `dismiss_widget`, or `clear`).
    public func dismissWidget(id: String) {
        activeWidgets.removeAll { $0.id == id }
    }

    public func dismissAllWidgets() {
        activeWidgets.removeAll()
    }

    /// Receives an interaction payload from native widget action buttons or `window.computah.send(...)`.
    /// When no custom test/embed callback is installed, forwards the user's choice back to the live agent.
    public func handleWidgetMessage(widgetID: String, payload: String) {
        if let onWidgetInteraction {
            onWidgetInteraction(widgetID, payload)
            return
        }
        guard preferences.model.allowNetworkTransmission || isSessionRunning else { return }
        let title = activeWidgets.first(where: { $0.id == widgetID })?.title ?? "widget"
        submitOrSteerPrompt("From widget \"\(title)\": \(payload)")
    }

    // MARK: - Multi-Cursor Helper Orchestration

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

    /// Steers a running helper by ID or display name with a follow-up direction.
    @discardableResult
    public func steerHelper(idOrName: String, instruction: String) -> Bool {
        let query = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !text.isEmpty else { return false }
        let targetID: String? = helperRunners[query]?.id
            ?? activeHelpers.first(where: { $0.id == query || $0.name.caseInsensitiveCompare(query) == .orderedSame })?.id
        guard let targetID, let runner = helperRunners[targetID] else { return false }
        runner.steer(text)
        return true
    }

    /// Stops one helper by ID or display name without disturbing the main agent or other helpers.
    @discardableResult
    public func stopHelper(idOrName: String) -> Bool {
        let query = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return false }
        let targetID: String? = helperRunners[query]?.id
            ?? activeHelpers.first(where: { $0.id == query || $0.name.caseInsensitiveCompare(query) == .orderedSame })?.id
        guard let targetID else { return false }
        stopHelper(id: targetID)
        return true
    }

    /// Stops one helper agent cleanly: cancels its Terra session, `computah` leases, arbitrator locks,
    /// overlay visuals, and widgets owned by it.
    public func stopHelper(id: String) {
        let runner = helperRunners.removeValue(forKey: id)
        runner?.cancel(reason: "helper_stopped")
        activeWidgets.removeAll { $0.ownerID == id }
        overlayEngine.cancelOwner(id, toOrbCG: marbleHomeCG(for: id), reduceMotion: effectiveReduceMotion)
        activeHelpers.removeAll { $0.id == id }
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        Task { await self.arbitrator.cancelAll(for: id) }
    }

    /// Stops every active helper (called on global Stop / Esc / physical takeover).
    public func stopAllHelpers(reason: String) {
        let runners = Array(helperRunners.values)
        helperRunners.removeAll()
        let ids = activeHelpers.map(\.id)
        for runner in runners { runner.cancel(reason: reason) }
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

// MARK: - Isolated Helper Session Runner

/// Runs one helper agent's Terra session with its own `CursorMotionEngine` shard, color, and
/// `computah` leases, using `controller.arbitrator` whenever foreground focus or `Tab` confirm is needed.
@MainActor
internal final class HelperSessionRunner {
    let id: String
    let name: String
    let taskText: String
    let color: AgentColor
    private weak var controller: LiveCompanionController?
    private var adapter: LiveModelLifecycle?
    private var runTask: Task<Void, Never>?
    private var helperLeases: [String] = []
    private var cancelled = false
    private var lastSummaryNote: String?

    init(id: String, name: String, task: String, color: AgentColor, controller: LiveCompanionController) {
        self.id = id
        self.name = name
        self.taskText = task
        self.color = color
        self.controller = controller
    }

    func start() {
        guard let controller else { return }
        let helperInstructions = OpenAIResponsesWebSocketAdapter.instructions
            + "\nYou are helper agent \"\(name)\" working in parallel on a focused sub-task."
            + "\nAll drawings, frost spotlights, and labels you create are tinted \(color.rawValue)."
            + "\nFinish concisely and stop calling tools once your sub-task is done."

        let config = controller.preferences.model.modelID.contains("realtime")
            ? ModelConfiguration.preferredTerraFast
            : controller.preferences.model
        let adapter: LiveModelLifecycle
        if config.provider == .openAIResponses || config.provider == .offlineRehearsal {
            let wsAdapter = OpenAIResponsesWebSocketAdapter(
                configuration: config,
                runtimeAPIKey: controller.runtimeAPIKey,
                transport: controller.helperTransportFactory?(),
                instructions: helperInstructions,
                allowHelpers: false
            )
            wsAdapter.budget = controller.budget
            adapter = wsAdapter
        } else {
            let httpAdapter = HTTPStreamingModelAdapter(
                configuration: config,
                runtimeAPIKey: controller.runtimeAPIKey,
                transport: controller.helperHTTPTransportFactory?(),
                instructions: helperInstructions,
                allowHelpers: false
            )
            httpAdapter.budget = controller.budget
            adapter = httpAdapter
        }
        self.adapter = adapter

        adapter.onTaskFinished = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.cancelled else { return }
                let summary = self.lastSummaryNote ?? "Completed \(self.taskText.prefix(60))"
                self.controller?.helperDidFinish(id: self.id, name: self.name, summary: summary)
            }
        }
        adapter.onServerError = { [weak self] _, message in
            Task { @MainActor [weak self] in
                guard let self, !self.cancelled else { return }
                self.controller?.helperDidFinish(id: self.id, name: self.name, summary: message)
            }
        }

        runTask = Task { @MainActor [weak self] in
            guard let self, let controller = self.controller else { return }
            guard controller.preferences.model.allowNetworkTransmission || controller.helperTransportFactory != nil || controller.helperHTTPTransportFactory != nil else {
                // Offline practice mode: move shard cleanly onto the practice window and stay active until stopped.
                let bounds = controller.targetWindowBoundsCG
                let pt = CGPoint(x: bounds.midX + 90, y: bounds.midY - 30)
                controller.overlayEngine.moveHelperCursor(id: self.id, to: pt, preset: controller.preferences.cursorSpeed,
                                                          reduceMotion: controller.effectiveReduceMotion)
                controller.updateHelperState(id: self.id, phase: .acting)
                return
            }

            do {
                adapter.setUpdateHandler { [weak self] update in
                    Task { @MainActor [weak self] in
                        await self?.handleHelperUpdate(update)
                    }
                }
                if let wsAdapter = adapter as? OpenAIResponsesWebSocketAdapter {
                    try await wsAdapter.ensureConnected()
                }
                guard !self.cancelled else { return }
                controller.updateHelperState(id: self.id, phase: .thinking)
                let obs = controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
                await adapter.submitInstruction(
                    taskText,
                    observation: obs,
                    frame: nil,
                    deicticCrop: nil,
                    steeringRevision: controller.coordinator.steeringRevision,
                    displayGeneration: controller.coordinator.displayGeneration,
                    connectionNamespace: controller.coordinator.connectionNamespace
                )
            } catch {
                guard !self.cancelled else { return }
                controller.helperDidFinish(id: self.id, name: self.name, summary: error.localizedDescription)
            }
        }
    }

    func steer(_ direction: String) {
        guard !cancelled, let controller, let adapter else { return }
        let obs = controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
        let rev = controller.coordinator.steeringRevision
        let dispGen = controller.coordinator.displayGeneration
        let ns = controller.coordinator.connectionNamespace
        controller.updateHelperState(id: id, phase: .thinking, note: direction)
        Task {
            await adapter.submitInstruction(
                direction,
                observation: obs,
                frame: nil,
                deicticCrop: nil,
                steeringRevision: rev,
                displayGeneration: dispGen,
                connectionNamespace: ns
            )
        }
    }

    func cancel(reason: String) {
        guard !cancelled else { return }
        cancelled = true
        runTask?.cancel()
        runTask = nil
        let activeAdapter = adapter
        let leasesToStop = helperLeases
        let driver = controller?.activeDriver
        helperLeases.removeAll()
        adapter?.silenceImmediately()
        Task {
            await activeAdapter?.cancelInFlight(steeringRevision: 0)
            await activeAdapter?.disconnect()
            if let driver {
                for lease in leasesToStop {
                    await driver.emergencyStop(leaseID: lease, reason: reason)
                }
            }
        }
    }

    private func handleHelperUpdate(_ update: CommandUpdate) async {
        guard !cancelled, let controller, let adapter else { return }
        let callID = update.payload.toolCallID ?? update.commandID
        let obs = controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
        let transform = obs.transform
        let mappedCG = update.payload.points.map {
            update.payload.normalizedCoordinates ? transform.normalizedToCGDesktop($0) : $0
        }
        let reduceMotion = controller.effectiveReduceMotion

        if update.op == .delta {
            if update.kind == .showWidget {
                let previewCmd = ActivePreviewCommand(
                    commandID: "\(id)-\(update.commandID)",
                    connectionNamespace: update.connectionNamespace,
                    sequenceID: update.sequenceID,
                    kind: update.kind,
                    sourceObservation: obs,
                    steeringRevision: update.steeringRevision,
                    displayGeneration: update.displayGeneration,
                    startedMonotonicNS: update.arrivedMonotonicNS,
                    points: update.payload.points,
                    inkKind: update.payload.inkKind,
                    inkStyle: update.payload.inkStyle ?? InkStyle(colorHex: color.hex),
                    labelText: update.payload.labelText,
                    payload: update.payload
                )
                controller.previewWidgetBuilding(from: previewCmd)
            } else if let pt = mappedCG.first {
                controller.overlayEngine.moveHelperCursor(id: id, to: pt, preset: controller.preferences.cursorSpeed, reduceMotion: reduceMotion)
            }
            return
        }

        guard update.op == .ready else { return }

        if let pt = mappedCG.last {
            controller.overlayEngine.moveHelperCursor(id: id, to: pt, preset: controller.preferences.cursorSpeed, reduceMotion: reduceMotion)
        }

        let itemID = "\(id)-\(update.payload.drawingID ?? update.commandID)"
        switch update.kind {
        case .frost:
            let rect: CGRect? = {
                if mappedCG.count >= 2 {
                    return CGRect(x: mappedCG[0].x, y: mappedCG[0].y,
                                  width: mappedCG[1].x - mappedCG[0].x, height: mappedCG[1].y - mappedCG[0].y).standardized
                }
                if let c = mappedCG.first { return CGRect(x: c.x - 130, y: c.y - 32, width: 260, height: 64) }
                return nil
            }()
            if let rect {
                controller.overlayEngine.upsertFrost(id: itemID, targetRectCG: rect, ownerID: id, accentColor: color)
            }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .label, .platter:
            if let anchor = mappedCG.first, let text = update.payload.labelText, !text.isEmpty {
                lastSummaryNote = text
                controller.overlayEngine.upsertLabel(
                    id: itemID,
                    anchorCG: anchor,
                    text: text,
                    colorHex: update.payload.requestedColorHex ?? color.hex,
                    fontSize: update.payload.labelFontSize ?? 15,
                    style: update.payload.labelStyle ?? .light,
                    tetherAnchorCG: anchor,
                    ownerID: id,
                    accentColor: color,
                    reduceMotion: reduceMotion
                )
            }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .circle, .polyline, .ink:
            if !mappedCG.isEmpty {
                var style = update.payload.inkStyle ?? InkStyle(colorHex: color.hex)
                if update.payload.requestedColorHex == nil { style.colorHex = color.hex }
                controller.overlayEngine.upsertStroke(
                    id: itemID,
                    kind: update.payload.inkKind ?? (update.kind == .circle ? .circle : .polyline),
                    pointsCG: mappedCG,
                    style: style,
                    isFinalized: true,
                    fillHex: update.payload.fillHex,
                    highlighter: update.payload.highlighter,
                    ownerID: id,
                    accentColor: color,
                    reduceMotion: reduceMotion
                )
            }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .showWidget:
            let readyCmd = ActivePreviewCommand(
                commandID: "\(id)-\(update.commandID)",
                connectionNamespace: update.connectionNamespace,
                sequenceID: update.sequenceID,
                kind: .showWidget,
                sourceObservation: obs,
                steeringRevision: update.steeringRevision,
                displayGeneration: update.displayGeneration,
                startedMonotonicNS: update.arrivedMonotonicNS,
                points: update.payload.points,
                inkKind: nil,
                inkStyle: InkStyle(colorHex: color.hex),
                labelText: nil,
                payload: update.payload
            )
            let wid = controller.commitWidget(from: readyCmd, ownerID: id, accentColor: color)
            if let t = update.payload.widgetTitle, !t.isEmpty { lastSummaryNote = "Showed \(t)" }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true,\"id\":\"\(wid)\"}")

        case .dismissWidget:
            if let wid = update.payload.drawingID { controller.dismissWidget(id: wid) }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .confirm:
            let anchor = mappedCG.first ?? CGPoint(x: obs.windowBoundsCG.midX, y: obs.windowBoundsCG.midY)
            let rect = update.payload.targetRect.map {
                update.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop($0).standardized : $0.standardized
            }
            controller.updateHelperState(id: id, phase: .waitingForConfirm)
            let outcome = await controller.awaitOverlayConfirm(
                id: itemID,
                anchorCG: anchor,
                label: update.payload.labelText ?? "Confirm \(name)",
                durationMS: controller.defaultConfirmDurationMS,
                startEpoch: controller.coordinator.stateEpoch,
                targetRectCG: rect,
                ownerID: id,
                accentColor: color
            )
            guard !cancelled else { return }
            controller.updateHelperState(id: id, phase: .thinking)
            await acknowledge(adapter, callID: callID, json: "{\"approved\":\(outcome == .approved),\"outcome\":\"\(outcome.rawValue)\"}")

        case .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey:
            let needsForeground = update.payload.activateTarget || update.kind == .hotkey || update.kind == .text
            if needsForeground {
                controller.updateHelperState(id: id, phase: .waitingForQueue)
                let acquired = await controller.arbitrator.acquireForeground(ownerID: id, isMain: false)
                guard acquired, !cancelled else { return }
            }
            defer {
                if needsForeground {
                    Task { await controller.arbitrator.releaseForeground(ownerID: self.id) }
                }
            }
            controller.updateHelperState(id: id, phase: .acting)
            let freshObs = controller.coordinator.latestObservation ?? obs
            let proposal = ValidatedActionProposal(
                commandID: itemID,
                toolCallID: callID,
                kind: update.kind,
                sourceObservation: freshObs,
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                payload: update.payload,
                targetPointCG: mappedCG.first,
                approvedByReview: nil
            )
            let receipt = await controller.executeHelperAction(proposal: proposal, pointsCG: mappedCG)
            if receipt.ok, let pt = mappedCG.first, [.click, .doubleClick, .rightClick].contains(update.kind) {
                controller.overlayEngine.emitHelperClickRipple(id: id, at: pt, isRightClick: update.kind == .rightClick)
            }
            guard !cancelled else { return }
            controller.updateHelperState(id: id, phase: .thinking)
            let msg = (receipt.message ?? "").replacingOccurrences(of: "\"", with: "\\\"")
            await acknowledge(adapter, callID: callID, json: "{\"ok\":\(receipt.ok),\"message\":\"\(msg)\"}")

        case .move, .clearAnnotations, .wait:
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .task:
            if let title = update.payload.taskTitle, !title.isEmpty { lastSummaryNote = title }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        default:
            await acknowledge(adapter, callID: callID, json: "{\"ok\":false,\"error\":\"unsupported helper tool\"}")
        }
        controller.renderSnapshot = controller.overlayEngine.tick(reduceMotion: reduceMotion)
    }

    private func acknowledge(_ adapter: LiveModelLifecycle, callID: String, json: String) async {
        guard let controller else { return }
        let obs = controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
        await adapter.submitToolOutput(
            callID: callID,
            outputJSON: json,
            postActionFrame: nil,
            observation: obs,
            steeringRevision: controller.coordinator.steeringRevision,
            displayGeneration: controller.coordinator.displayGeneration,
            connectionNamespace: controller.coordinator.connectionNamespace
        )
    }
}

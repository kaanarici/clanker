import CoreGraphics
import Foundation
import Synchronization

/// Runs one helper agent's model session with its own cursor shard and color. It works in the background only: the front belongs to the person.
@MainActor
final class HelperSessionRunner {
    let id: String
    let name: String
    let taskText: String
    let color: AgentColor
    private weak var controller: LiveCompanionController?
    private var adapter: LiveModelLifecycle?
    private let activeTasks = Mutex<(tail: Task<Void, Never>?, start: Task<Void, Never>?, tasks: [UUID: Task<Void, Never>])?>((nil, nil, [:]))
    private var cancelled = false
    /// The window it last clicked.
    private var workWindow: ComputahWindowInfo?
    private var lastSummaryNote: String?
    /// Points sent ahead while a call was still streaming in. Its last update doesn't repeat them.
    private var aimed: [String: [CGPoint]] = [:]
    /// Observations captured for this helper, keyed by frameID, so a main-agent display switch never re-grounds its clicks.
    private var observations: [UInt64: Observation] = [:]
    private var latestObservation: Observation?
    /// The display this helper was launched on, kept pinned even if the main agent later switches displays.
    private var pinnedDisplayID: UInt32?

    init(id: String, name: String, task: String, color: AgentColor, controller: LiveCompanionController) {
        self.id = id
        self.name = name
        self.taskText = task
        self.color = color
        self.controller = controller
    }

    // Serialize onto a per-helper tail task on the caller's thread so multi-step tool calls
    // (e.g. click then type, or delta then ready) run strictly in order without racing `workWindow`.
    private nonisolated func submit(isStart: Bool = false, _ operation: @escaping @MainActor @Sendable (HelperSessionRunner) async -> Void) {
        activeTasks.withLock { state in
            guard var current = state else { return }
            let token = UUID()
            let previous = current.tail
            let task = Task { @MainActor [weak self] in
                await previous?.value
                guard let self else { return }
                defer {
                    self.activeTasks.withLock { state in
                        state?.tasks[token] = nil
                    }
                }
                guard !self.cancelled, !Task.isCancelled else { return }
                await operation(self)
            }
            current.tail = task
            if isStart { current.start = task }
            current.tasks[token] = task
            state = current
        }
    }

    func start() {
        guard !cancelled, let controller else { return }
        // Helpers act one tool at a time: their loop doesn't check that a later target is still there.
        let instructions = TerraToolCatalog.opening + TerraToolCatalog.desktopInstructions(scripted: false)
            + "\nYou are helper agent \"\(name)\" working in parallel on a focused sub-task."
            + "\nAll drawings, frost spotlights, and labels you create are tinted \(color.rawValue)."
            + "\nFinish concisely and stop calling tools once your sub-task is done."
        let model = controller.preferences.model
        var helperModel = model.modelID.contains("realtime") ? ModelConfiguration.preferredTerraFast : model
        helperModel.allowNetworkTransmission = model.allowNetworkTransmission
        let adapter = LiveCompanionController.liveAdapter(
            helperModel, key: controller.runtimeAPIKey, budget: controller.budget,
            helperInstructions: instructions, webSocket: controller.helperTransportFactory?(), http: controller.helperHTTPTransportFactory?())
        self.adapter = adapter

        // Without a word on every way it can end, a lost helper would be shown working forever.
        // Dispatch both text replies and completion on DispatchQueue.main so FIFO order guarantees
        // `lastSummaryNote` is stored before `onTaskFinished` reads it.
        let finish: @Sendable (@escaping @MainActor @Sendable (HelperSessionRunner) -> String) -> Void = { [weak self] summary in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let self, !self.cancelled { self.finish(summary(self)) }
                }
            }
        }
        adapter.onTaskFinished = {
            finish { $0.lastSummaryNote ?? "Stopped without saying what it did. Check the screen: \($0.taskText.prefix(60))" }
        }
        if let httpAdapter = adapter as? HTTPStreamingModelAdapter {
            httpAdapter.onTextReply = { [weak self] text, _ in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let self, !self.cancelled { self.lastSummaryNote = String(trimmed.prefix(240)) }
                    }
                }
            }
        }
        adapter.onDisconnected = { finish { _ in "Not finished: its connection dropped." } }
        adapter.onConnectionReset = { _ in finish { _ in "Not finished: its connection was reset." } }
        adapter.onAuthRejected = { finish { _ in "Not finished: the API key was refused." } }
        adapter.onServerError = { _, message in finish { _ in message } }

        submit(isStart: true) { runner in
            guard let controller = runner.controller else { return }
            guard controller.helpersCanConnect else {
                // Offline practice mode: move shard cleanly onto the practice window and stay active until stopped.
                let bounds = controller.targetWindowBoundsCG
                runner.moveCursor(to: CGPoint(x: bounds.midX + 90, y: bounds.midY - 30))
                controller.updateHelperState(id: runner.id, phase: .acting)
                return
            }
            adapter.setUpdateHandler { [weak runner] update in
                runner?.submit { await $0.handleHelperUpdate(update) }
            }
            do {
                try await Self.connect(adapter)
                guard !runner.cancelled, !Task.isCancelled else { return }
                controller.updateHelperState(id: runner.id, phase: .thinking)
                let screen = await controller.helperScreen(displayID: runner.pinnedDisplayID)
                guard !runner.cancelled, !Task.isCancelled else { return }
                if let obs = screen?.observation {
                    runner.pinnedDisplayID = obs.transform.displayID
                    runner.remember(obs)
                }
                await adapter.submit(runner.taskText, frame: screen?.frame, in: controller.helperContext(screen, fallback: runner.latestObservation))
            } catch {
                if !runner.cancelled, !Task.isCancelled { runner.finish(error.localizedDescription) }
            }
        }
    }

    private static func connect(_ adapter: LiveModelLifecycle) async throws {
        try await (adapter as? OpenAIResponsesWebSocketAdapter)?.ensureConnected()
    }

    private func finish(_ summary: String) { controller?.helperDidFinish(id: id, name: name, summary: summary) }

    private func moveCursor(to point: CGPoint) {
        guard let controller else { return }
        controller.overlayEngine.moveHelperCursor(id: id, to: point, preset: controller.preferences.cursorSpeed, reduceMotion: controller.effectiveReduceMotion)
        controller.onOverlayActivity?()
    }

    func steer(_ direction: String) {
        guard !cancelled, let adapter else { return }
        // Wait only for initial startup (not an in-flight `.confirm`/`.wait` on `tail`) so steering
        // reaches the model immediately without head-of-line blocking or snapshotting stale context.
        activeTasks.withLock { state in
            guard var current = state else { return }
            let token = UUID()
            let startTask = current.start
            let task = Task { @MainActor [weak self] in
                await startTask?.value
                guard let self else { return }
                defer {
                    self.activeTasks.withLock { state in
                        state?.tasks[token] = nil
                    }
                }
                guard !self.cancelled, !Task.isCancelled, let controller = self.controller else { return }
                guard (try? await Self.connect(adapter)) != nil, !self.cancelled, !Task.isCancelled else { return }
                let context = controller.helperContext(fallback: self.latestObservation)
                if controller.activeHelpers.first(where: { $0.id == self.id })?.phase != .waitingForConfirm {
                    controller.updateHelperState(id: self.id, phase: .thinking)
                }
                await adapter.submit(direction, in: context)
            }
            current.tasks[token] = task
            state = current
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        let tasks = activeTasks.withLock { pending -> [Task<Void, Never>] in
            let all = pending.map { Array($0.tasks.values) } ?? []
            pending = nil
            return all
        }
        // Cancellation handlers may re-enter the runner. Never call them under the lock.
        tasks.forEach { $0.cancel() }
        let activeAdapter = adapter
        adapter = nil
        activeAdapter?.setUpdateHandler { _ in }
        activeAdapter?.silenceImmediately()
        Task {
            await activeAdapter?.cancelInFlight(steeringRevision: 0)
            await activeAdapter?.disconnect()
        }
    }

    private func remember(_ obs: Observation) {
        observations[obs.frameID] = obs
        latestObservation = obs
        if observations.count > 16, let oldest = observations.keys.min() { observations.removeValue(forKey: oldest) }
    }

    private func handleHelperUpdate(_ update: CommandUpdate) async {
        guard !cancelled, !Task.isCancelled, let controller, let adapter else { return }
        let source = observations[update.sourceFrameID] ?? latestObservation ?? controller.anyObservation
        var payload = update.payload
        // A widget's last update has its place in full.
        if update.kind != .showWidget { payload.points = (aimed.removeValue(forKey: update.commandID) ?? []) + payload.points }
        if update.op == .delta { aimed[update.commandID] = payload.points }
        let command = ActivePreviewCommand(commandID: "\(id)-\(update.commandID)", kind: update.kind, sourceObservation: source, payload: payload)
        let points = payload.pointsCG(on: source)

        if update.op == .delta {
            if update.kind == .showWidget { controller.previewWidgetBuilding(from: command, ownerID: id, accentColor: color) } else if let point = points.first { moveCursor(to: point) }
            return
        }
        guard update.op == .ready else { return }
        if let point = update.kind == .drag ? points.first : points.last { moveCursor(to: point) }

        let itemID = "\(id)-\(payload.drawingID ?? update.commandID)"
        var reply = LiveCompanionController.json(ok: true), withScreen = false
        switch update.kind {
        case .frost, .label, .platter, .circle, .polyline, .ink:
            controller.putMark(command, id: itemID, isFinalized: true, owner: (id, color))
            if update.kind == .label || update.kind == .platter, !points.isEmpty, let text = payload.labelText, !text.isEmpty { lastSummaryNote = text }

        case .showWidget:
            reply = LiveCompanionController.json(["ok": true, "id": controller.commitWidget(from: command, ownerID: id, accentColor: color)])
            if let title = payload.widgetTitle, !title.isEmpty { lastSummaryNote = "Showed \(title)" }

        case .confirm:
            controller.updateHelperState(id: id, phase: .waitingForConfirm)
            let outcome = await controller.awaitOverlayConfirm(
                id: itemID, target: points.first, on: source, label: payload.labelText ?? "Confirm \(name)",
                startEpoch: controller.coordinator.stateEpoch, targetRectCG: payload.targetRectCG(on: source), ownerID: id, accentColor: color)
            guard !cancelled, !Task.isCancelled else { return }
            controller.updateHelperState(id: id, phase: .thinking)
            reply = LiveCompanionController.json(outcome)

        case .hover, .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey:
            if source.displayGeneration != controller.coordinator.displayGeneration {
                reply = LiveCompanionController.json(ok: false, error: "display_changed: the display changed since your screenshot")
                withScreen = true
                break
            }
            controller.updateHelperState(id: id, phase: .acting)
            let proposal = ValidatedActionProposal(commandID: itemID, toolCallID: payload.toolCallID ?? update.commandID, kind: update.kind,
                                                   sourceObservation: source, payload: payload, targetPointCG: points.first, approvedByReview: nil)
            let (receipt, window) = await controller.executeHelperAction(proposal, workWindow: workWindow)
            workWindow = window
            guard !cancelled, !Task.isCancelled else { return }
            if receipt.ok, update.kind.isClick, let point = points.first {
                controller.overlayEngine.emitHelperClickRipple(id: id, at: point, isRightClick: update.kind == .rightClick)
            }
            controller.updateHelperState(id: id, phase: .thinking)
            (reply, withScreen) = (LiveCompanionController.json(receipt), true)

        case .wait:
            try? await Task.sleep(for: .milliseconds(min(30_000, max(0, payload.durationMS ?? 1_000))))
            withScreen = true

        case .clearAnnotations:
            controller.activeWidgets.removeAll { $0.ownerID == id }
            controller.overlayEngine.clearOwnerAnnotations(id)
        case .move: break
        case .task: if let title = payload.taskTitle, !title.isEmpty { lastSummaryNote = title }
        default: reply = LiveCompanionController.json(ok: false, error: "unsupported helper tool")
        }

        guard !cancelled, !Task.isCancelled else { return }
        // A moment for what it did to show.
        let settleMS = controller.outcomeTimeScale == 0 ? 0 : 250
        if withScreen, settleMS > 0 { try? await Task.sleep(for: .milliseconds(settleMS)) }
        let screen = withScreen ? await controller.helperScreen(displayID: pinnedDisplayID) : nil
        if let obs = screen?.observation {
            pinnedDisplayID = obs.transform.displayID
            remember(obs)
        }
        guard !cancelled, !Task.isCancelled else { return }
        await adapter.answer(payload.toolCallID ?? update.commandID, reply, frame: screen?.frame,
                             in: controller.helperContext(screen, fallback: latestObservation))
        guard !cancelled, !Task.isCancelled else { return }
        controller.redrawOverlay()
    }
}

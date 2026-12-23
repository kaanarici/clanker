import CoreGraphics
import Foundation
import Synchronization

/// Runs one helper agent's model session with its own cursor shard and color, using `controller.arbitrator` whenever foreground focus or `Tab` confirm is needed.
@MainActor
internal final class HelperSessionRunner {
    let id: String
    let name: String
    let taskText: String
    let color: AgentColor
    private weak var controller: LiveCompanionController?
    private var adapter: LiveModelLifecycle?
    private let activeTasks = Mutex<[UUID: Task<Void, Never>]?>([:])
    private var cancelled = false
    /// The window it last clicked.
    private var workWindow: ComputahWindowInfo?
    private var lastSummaryNote: String?

    init(id: String, name: String, task: String, color: AgentColor, controller: LiveCompanionController) {
        self.id = id
        self.name = name
        self.taskText = task
        self.color = color
        self.controller = controller
    }

    // Register on the caller's thread so model updates take exactly one hop to MainActor.
    // Closing the registry prevents late callbacks from launching any more work.
    private nonisolated func submit(_ operation: @escaping @MainActor @Sendable (HelperSessionRunner) async -> Void) {
        activeTasks.withLock { tasks in
            guard tasks != nil else { return }
            let token = UUID()
            tasks?[token] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.activeTasks.withLock { $0?[token] = nil } }
                guard !self.cancelled, !Task.isCancelled else { return }
                await operation(self)
            }
        }
    }

    func start() {
        guard !cancelled, let controller else { return }
        // Helpers act one tool at a time: their loop doesn't check that a later target is still there.
        let helperInstructions = OpenAIResponsesWebSocketAdapter.opening + OpenAIResponsesWebSocketAdapter.desktopInstructions(scripted: false)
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
                allowHelpers: false,
                scripted: false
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
                let summary = self.lastSummaryNote ?? "Stopped without saying what it did. Check the screen: \(self.taskText.prefix(60))"
                self.controller?.helperDidFinish(id: self.id, name: self.name, summary: summary)
            }
        }
        // Without these a lost helper would be shown working forever.
        let lost: @Sendable (String) -> Void = { [weak self] why in
            Task { @MainActor [weak self] in
                guard let self, !self.cancelled else { return }
                self.controller?.helperDidFinish(id: self.id, name: self.name, summary: "Not finished: \(why)")
            }
        }
        adapter.onDisconnected = { lost("its connection dropped.") }
        adapter.onConnectionReset = { _ in lost("its connection was reset.") }
        adapter.onAuthRejected = { lost("the API key was refused.") }
        adapter.onServerError = { [weak self] _, message in
            Task { @MainActor [weak self] in
                guard let self, !self.cancelled else { return }
                self.controller?.helperDidFinish(id: self.id, name: self.name, summary: message)
            }
        }

        submit { runner in
            guard let controller = runner.controller else { return }
            guard controller.preferences.model.allowNetworkTransmission || controller.helperTransportFactory != nil || controller.helperHTTPTransportFactory != nil else {
                // Offline practice mode: move shard cleanly onto the practice window and stay active until stopped.
                let bounds = controller.targetWindowBoundsCG
                let pt = CGPoint(x: bounds.midX + 90, y: bounds.midY - 30)
                controller.overlayEngine.moveHelperCursor(id: runner.id, to: pt, preset: controller.preferences.cursorSpeed,
                                                          reduceMotion: controller.effectiveReduceMotion)
                controller.updateHelperState(id: runner.id, phase: .acting)
                return
            }

            do {
                adapter.setUpdateHandler { [weak runner] update in
                    runner?.submit { await $0.handleHelperUpdate(update) }
                }
                if let wsAdapter = adapter as? OpenAIResponsesWebSocketAdapter {
                    try await wsAdapter.ensureConnected()
                }
                guard !runner.cancelled, !Task.isCancelled else { return }
                controller.updateHelperState(id: runner.id, phase: .thinking)
                let screen = await controller.helperScreen()
                let obs = screen?.observation ?? controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
                await adapter.submitInstruction(
                    runner.taskText,
                    observation: obs,
                    frame: screen?.frame,
                    deicticCrop: nil,
                    steeringRevision: controller.coordinator.steeringRevision,
                    displayGeneration: controller.coordinator.displayGeneration,
                    connectionNamespace: controller.coordinator.connectionNamespace
                )
            } catch {
                guard !runner.cancelled, !Task.isCancelled else { return }
                controller.helperDidFinish(id: runner.id, name: runner.name, summary: error.localizedDescription)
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
        submit { runner in
            if let wsAdapter = adapter as? OpenAIResponsesWebSocketAdapter {
                guard (try? await wsAdapter.ensureConnected()) != nil else { return }
                guard !runner.cancelled, !Task.isCancelled else { return }
            }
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

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        let tasks = activeTasks.withLock { pending in
            defer { pending = nil }
            return pending
        }
        // Cancellation handlers may re-enter the runner. Never call them under the lock.
        tasks?.values.forEach { $0.cancel() }
        let activeAdapter = adapter
        adapter = nil
        activeAdapter?.setUpdateHandler { _ in }
        activeAdapter?.silenceImmediately()
        Task {
            await activeAdapter?.cancelInFlight(steeringRevision: 0)
            await activeAdapter?.disconnect()
        }
    }

    private func handleHelperUpdate(_ update: CommandUpdate) async {
        guard !cancelled, !Task.isCancelled, let controller, let adapter else { return }
        let callID = update.payload.toolCallID ?? update.commandID
        let obs = controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
        let transform = obs.transform
        let mappedCG = update.payload.points.map {
            update.payload.normalizedCoordinates ? transform.normalizedToCGDesktop($0) : $0
        }
        let reduceMotion = controller.effectiveReduceMotion

        if update.op == .delta {
            if update.kind == .showWidget {
                controller.previewWidgetBuilding(from: widgetCommand(update, obs: obs, inkKind: update.payload.inkKind,
                                                                     inkStyle: update.payload.inkStyle ?? InkStyle(colorHex: color.hex),
                                                                     labelText: update.payload.labelText))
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
                    return CGRect(spanning: mappedCG[0], mappedCG[1])
                }
                if let c = mappedCG.first { return CGRect(x: c.x - 130, y: c.y - 32, width: 260, height: 64) }
                return nil
            }()
            if let rect {
                controller.overlayEngine.upsertFrost(id: itemID, targetRectCG: rect, colorHex: update.payload.requestedColorHex,
                                                     cornerRadius: update.payload.cornerRadius, ownerID: id, accentColor: color)
            }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .label, .platter:
            if let anchor = mappedCG.first, let text = update.payload.labelText, !text.isEmpty {
                lastSummaryNote = text
                let p = update.payload
                controller.overlayEngine.upsertLabel(
                    id: itemID,
                    anchorCG: anchor,
                    text: text,
                    colorHex: p.requestedColorHex ?? color.hex,
                    fillHex: p.fillHex,
                    fontSize: p.labelFontSize ?? 15,
                    weight: p.labelWeight ?? .regular,
                    baseOpacity: p.requestedOpacity ?? 1,
                    fontName: p.labelFontName,
                    cornerRadius: p.cornerRadius,
                    style: p.labelStyle ?? .light,
                    tetherAnchorCG: mappedCG.count >= 2 ? mappedCG[1] : nil,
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
            let readyCmd = widgetCommand(update, obs: obs, inkKind: nil, inkStyle: InkStyle(colorHex: color.hex), labelText: nil)
            let wid = controller.commitWidget(from: readyCmd, ownerID: id, accentColor: color)
            if let t = update.payload.widgetTitle, !t.isEmpty { lastSummaryNote = "Showed \(t)" }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true,\"id\":\"\(wid)\"}")

        case .dismissWidget:
            if let wid = update.payload.drawingID { controller.dismissWidget(id: wid) }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .confirm:
            let rect = update.payload.targetRect.map {
                update.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop($0).standardized : $0.standardized
            }
            let target = mappedCG.first ?? rect.map { CGPoint(x: $0.midX, y: $0.midY) }
            let anchor = target ?? CGPoint(x: obs.windowBoundsCG.midX, y: obs.windowBoundsCG.midY)
            controller.updateHelperState(id: id, phase: .waitingForConfirm)
            let outcome = await controller.awaitOverlayConfirm(
                id: itemID,
                anchorCG: anchor,
                label: update.payload.labelText ?? "Confirm \(name)",
                durationMS: controller.defaultConfirmDurationMS,
                startEpoch: controller.coordinator.stateEpoch,
                hasTarget: target != nil,
                targetRectCG: rect,
                ownerID: id,
                accentColor: color
            )
            guard !cancelled, !Task.isCancelled else { return }
            controller.updateHelperState(id: id, phase: .thinking)
            await acknowledge(adapter, callID: callID, json: "{\"approved\":\(outcome == .approved),\"outcome\":\"\(outcome.rawValue)\"}")

        case .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey:
            let needsForeground = update.payload.activateTarget || update.kind == .hotkey || update.kind == .text
            if needsForeground {
                controller.updateHelperState(id: id, phase: .waitingForQueue)
                guard await controller.arbitrator.acquireForeground(ownerID: id, isMain: false) else { return }
            }
            defer {
                if needsForeground {
                    let ownerID = id
                    Task { await controller.arbitrator.releaseForeground(ownerID: ownerID) }
                }
            }
            guard !cancelled, !Task.isCancelled else { return }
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
            let (receipt, window) = await controller.executeHelperAction(proposal: proposal, pointsCG: mappedCG, workWindow: workWindow)
            workWindow = window
            guard !cancelled, !Task.isCancelled else { return }
            if receipt.ok, let pt = mappedCG.first, [.click, .doubleClick, .rightClick].contains(update.kind) {
                controller.overlayEngine.emitHelperClickRipple(id: id, at: pt, isRightClick: update.kind == .rightClick)
            }
            controller.updateHelperState(id: id, phase: .thinking)
            let problem = [receipt.refusalCode, receipt.message].compactMap { $0 }.joined(separator: ": ")
            await acknowledge(adapter, callID: callID, json: LiveCompanionController.json(ok: receipt.ok, error: receipt.ok ? nil : problem), withScreen: true)

        case .wait:
            try? await Task.sleep(for: .milliseconds(min(30_000, max(0, update.payload.durationMS ?? 1_000))))
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}", withScreen: true)

        case .move, .clearAnnotations:
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        case .task:
            if let title = update.payload.taskTitle, !title.isEmpty { lastSummaryNote = title }
            await acknowledge(adapter, callID: callID, json: "{\"ok\":true}")

        default:
            await acknowledge(adapter, callID: callID, json: "{\"ok\":false,\"error\":\"unsupported helper tool\"}")
        }
        guard !cancelled, !Task.isCancelled else { return }
        controller.renderSnapshot = controller.overlayEngine.tick(reduceMotion: reduceMotion)
    }

    /// A `show_widget` call as a command the controller's widget code takes, under this helper's id.
    private func widgetCommand(_ update: CommandUpdate, obs: Observation, inkKind: InkPrimitiveKind?,
                               inkStyle: InkStyle, labelText: String?) -> ActivePreviewCommand {
        ActivePreviewCommand(update, commandID: "\(id)-\(update.commandID)", kind: .showWidget, source: obs,
                             startedMonotonicNS: update.arrivedMonotonicNS, inkKind: inkKind, inkStyle: inkStyle, labelText: labelText)
    }

    private func acknowledge(_ adapter: LiveModelLifecycle, callID: String, json: String, withScreen: Bool = false) async {
        guard !cancelled, !Task.isCancelled, let controller else { return }
        // A moment for what it did to show.
        if withScreen { try? await Task.sleep(for: .milliseconds(250)) }
        let screen = withScreen ? await controller.helperScreen() : nil
        guard !cancelled, !Task.isCancelled else { return }
        let obs = screen?.observation ?? controller.coordinator.latestObservation ?? controller.publishFreshFixtureObservation()
        await adapter.submitToolOutput(
            callID: callID,
            outputJSON: json,
            postActionFrame: screen?.frame,
            observation: obs,
            steeringRevision: controller.coordinator.steeringRevision,
            displayGeneration: controller.coordinator.displayGeneration,
            connectionNamespace: controller.coordinator.connectionNamespace
        )
    }
}

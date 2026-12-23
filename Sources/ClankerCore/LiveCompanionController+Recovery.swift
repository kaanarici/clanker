import AppKit
import Foundation
import Network

/// Recovery and issues: connection drops, takeovers, permissions, the spend limit, and driver restarts.
extension LiveCompanionController {
    /// Watches the network path (the app turns this on; tests drive `networkPathChanged`).
    public func startNetworkWatch() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkPathChanged(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "clanker.network"))
        pathMonitor = monitor
    }

    public func networkPathChanged(online: Bool) {
        guard online != internetAvailable else { return }
        internetAvailable = online
        guard autoRecover, usesInternet else { return }
        if online {
            if issue?.kind == .offline { scheduleReconnect() }
        } else {
            reconnectTask?.cancel()
            reconnectTask = nil
            pauseForConnection()
            var offline = LiveIssue(.offline)
            if voiceStoppedForConnection {
                offline = LiveIssue(kind: .offline, title: offline.title, detail: "Voice is off until you're back online. The task picks up when you are.")
            }
            issue = offline
        }
    }

    /// The socket dropped while the network looks fine: reconnect after a short countdown.
    func handleSocketDropped(immediate: Bool = false) {
        guard autoRecover, isOnline, reconnectTask == nil else { return }
        pauseForConnection()
        scheduleReconnect(countdown: immediate ? 0 : nil)
    }

    /// Pauses the task for a lost connection: actions stop, held keys and buttons are released, voice stops.
    func pauseForConnection(keepingVoice: Bool = false) {
        stopReply()
        if isSessionRunning, !waitingForDialog, let text = taskText { resumeTaskText = text }
        releaseAndQuiet()
        if micIsOn, !keepingVoice {
            Task { await self.capturePipeline.stopWarmStream() }
            stopListening(playCue: false)
            voiceStoppedForConnection = true
        }
        let adapter = modelAdapter
        Task { await adapter.disconnect() }
        taskLabel = "Paused · Waiting for the connection"
        refreshUIState()
    }

    /// Stops what's running without ending the session: actions, queued drawing, held input.
    private func releaseAndQuiet() {
        cancelAllInFlightTasks()
        actionTail = nil
        drawQueue.removeAll()
        modelAdapter.silenceImmediately()
        isSessionRunning = false
        let driver = activeDriver
        let ids = leases.values.map(\.leaseID)
        leases.removeAll()
        Task { for id in ids { await driver.emergencyStop(leaseID: id, reason: "paused") } }
    }

    private func scheduleReconnect(countdown: Int? = nil) {
        reconnectTask?.cancel()
        let seconds = countdown ?? min(30, reconnectCountdownSeconds << min(reconnectFailures, 4))
        let tick = countdownTickNS
        reconnectTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            for left in stride(from: seconds, to: 0, by: -1) {
                self?.issue = LiveIssue(.reconnecting(secondsLeft: left))
                try? await Task.sleep(nanoseconds: tick)
                if Task.isCancelled { return }
            }
            await self?.attemptReconnect()
        }
    }

    private func attemptReconnect() async {
        guard !Task.isCancelled, isOnline, let adapter = modelAdapter as? LiveModelLifecycle else { return }
        issue = LiveIssue(.reconnecting(secondsLeft: 0))
        let ok = await adapter.reconnect(timeoutMS: reconnectTimeoutMS)
        guard !Task.isCancelled, isOnline, modelAdapter === adapter else { return }
        reconnectTask = nil
        if ok {
            reconnectFailures = 0
            issue = nil
            resumeAfterConnection()
        } else {
            reconnectFailures += 1
            if reconnectFailures >= maxReconnectAttempts { issue = LiveIssue(.connectionFailed) } else { scheduleReconnect() }
        }
    }

    func retryConnection() {
        reconnectFailures = 0
        if issue?.kind == .captureFailed {
            issue = nil
            submitOrSteerPrompt()
        } else if isOnline {
            scheduleReconnect(countdown: 0)
        }
    }

    func resetRecovery() {
        priorDialogContext = nil
        clearDialogWait()
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectFailures = 0
        voiceStoppedForConnection = false
        resumeTaskText = nil
    }

    func cancelReconnect() {
        resetRecovery()
        issue = nil
        taskLabel = "Paused"
    }

    private func resumeAfterConnection() {
        if voiceStoppedForConnection {
            voiceStoppedForConnection = false
            toggleVoice()
        }
        guard let text = resumeTaskText else { return }
        resumeTaskText = nil
        var note = "The connection dropped and came back, so earlier context is gone. "
            + "Actions you took before may already have taken effect: check this screenshot before repeating any."
        if let priorDialogContext {
            self.priorDialogContext = nil
            note += "\nPrior request for context only: \(priorDialogContext)\nDo not resume it. Follow only the current task below."
        }
        resumeTask(text, note: note)
    }

    /// Continues a task with a fresh screenshot and a note for the model, keeping the task's text.
    func resumeTask(_ text: String, note: String) {
        stoppedByUser = false
        haltState = .active
        isSessionRunning = true
        taskLabel = PillSummarizer.localTaskLabel(for: text)
        let rev = coordinator.steer(instruction: text).steeringRevision
        let epoch = coordinator.stateEpoch
        let live = isLive
        trackTask { [weak self] in
            guard let self else { return }
            let screen: (observation: Observation, frame: CapturedFrame?)
            if live {
                guard let shot = try? await self.observeScreen() else { return self.handleCaptureFailure() }
                screen = (shot.observation, shot.frame)
            } else {
                screen = (self.publishFreshFixtureObservation(), self.capturePipeline.mailbox.peekLatest())
            }
            guard self.isCurrent(epoch), self.coordinator.steeringRevision == rev,
                  self.isSessionRunning, self.budget?.allowsMore != false else { return }
            await self.modelAdapter.submitInstruction(
                "\(note)\nThe task: \(text)", observation: screen.observation, frame: screen.frame, deicticCrop: nil,
                steeringRevision: rev, displayGeneration: self.coordinator.displayGeneration,
                connectionNamespace: self.coordinator.connectionNamespace)
        }
    }

    /// After a takeover, waits until the person has left the mouse and keyboard alone, then continues.
    func resumeAfterQuiet() {
        guard let text = taskText else { return }
        takeoverResumeTask?.cancel()
        let quiet = takeoverQuietSeconds
        takeoverResumeTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                if self.userIdleSeconds() >= quiet { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, !Task.isCancelled, self.haltState == .pausedByTakeover else { return }
            self.takeoverResumeTask = nil
            self.resumeTask(text, note: "You were paused because the person used the mouse or keyboard. "
                + "The rest of your last reply was skipped and held keys were released. Check this screenshot, then continue.")
        }
    }

    func noteReplyLatency(_ ms: Double) {
        guard !modelAdapter.configuration.isLocalEndpoint else { return }
        lostReplies = 0
        outages = 0
        if ms > slowReplyMS {
            slowStreak += 1
            if slowStreak >= 2, issue == nil { issue = LiveIssue(.slowConnection) }
        } else {
            slowStreak = 0
        }
        gotAnswer()
    }

    /// Something was sent and an answer is due: says so if it takes too long, while it is still being waited for.
    func awaitAnswer() {
        guard usesInternet else { return }
        slowWatch = Task { @MainActor [weak self] in
            guard let ms = self?.slowReplyMS else { return }
            try? await Task.sleep(for: .milliseconds(ms))
            guard let self, !Task.isCancelled, !self.stoppedByUser, self.issue == nil else { return }
            self.issue = LiveIssue(.slowConnection)
        }
        guard modelAdapter is OpenAIResponsesWebSocketAdapter else { return }
        lostReplyWatch = Task { @MainActor [weak self] in
            guard let ms = self?.lostReplyMS else { return }
            try? await Task.sleep(for: .milliseconds(ms))
            guard let self, !Task.isCancelled else { return }
            self.handleLostReply()
        }
    }

    /// The request went out and nothing at all came back. Waiting longer doesn't help: ask again on a new connection.
    private func handleLostReply() {
        guard autoRecover, isOnline, reconnectTask == nil, isSessionRunning, !stoppedByUser,
              (modelAdapter as? OpenAIResponsesWebSocketAdapter)?.isAwaitingFirstWord == true else { return }
        lostReplies += 1
        Self.log("model: no answer, asking again (\(lostReplies))")
        pauseForConnection(keepingVoice: true)
        if lostReplies >= maxReconnectAttempts {
            lostReplies = 0
            issue = LiveIssue(.connectionFailed)
        } else {
            scheduleReconnect(countdown: 0)
        }
    }

    /// The answer came, or is no longer wanted. One slow answer is forgotten at once; a run of them keeps the notice up.
    func gotAnswer() {
        slowWatch = nil
        lostReplyWatch = nil
        if slowStreak < 2, issue?.kind == .slowConnection { issue = nil }
    }

    func handleServerError(code: String, message: String) {
        let lower = (code + " " + message).lowercased()
        if ["context_length_exceeded", "string_above_max_length", "request_too_large"].contains(code)
            || lower.contains("too long") || lower.contains("maximum context") {
            // Usually it is the conversation that got too long, not the request: carry on without it, once.
            let hadMore = (modelAdapter as? LiveModelLifecycle)?.forgetConversation() == true
            if hadMore, isSessionRunning, let text = taskText, startedOverFor != text {
                startedOverFor = text
                return resumeTask(text, note: "The conversation got too long, so earlier context is gone. "
                    + "Actions you took before may already have taken effect: check this screenshot before repeating any.")
            }
            unsentText = taskText
            issue = LiveIssue(.requestTooLong)
        } else if code == "turn_validation_error" {
            guard !stoppedByUser, isSessionRunning, let adapter = modelAdapter as? OpenAIResponsesWebSocketAdapter,
                  !adapter.isBusy else { return }
            unsentText = taskText
            issue = LiveIssue(.modelUnavailable)
        } else if code == "output_truncated" {
            issue = LiveIssue(kind: .modelUnavailable, title: "Reply cut short",
                              detail: "The model hit its output limit. Check the last step before continuing.", dismissible: true)
        } else if code == "insufficient_quota" {
            issue = LiveIssue.quotaExhausted(for: preferences.model.provider)
        } else if ["server_error", "service_unavailable", "overloaded", "rate_limit_exceeded"].contains(code)
                    || lower.contains("overloaded") || lower.contains("try again") {
            // The task waits: a moment on its own, then for "Try again".
            resumeTaskText = isSessionRunning ? taskText : nil
            if autoRecover, isOnline, resumeTaskText != nil, outages < 2 {
                outages += 1
                releaseAndQuiet()
                taskLabel = "Paused · Waiting for the model"
                scheduleReconnect(countdown: 2 * outages)
                return refreshUIState()
            }
            issue = LiveIssue(.serviceUnavailable)
        } else if preferences.model.provider != .openAIResponses && preferences.model.provider != .offlineRehearsal {
            unsentText = taskText
            if code == "model_not_found" {
                issue = LiveIssue(kind: .modelUnavailable, title: "Model not found",
                                  detail: "Check the model name and server address.", actions: [.chooseModel], dismissible: true)
            } else {
                issue = LiveIssue(.modelUnavailable)
            }
        } else {
            return
        }
        activeWidgets.removeAll { $0.phase == .building }
        isSessionRunning = false
        taskLabel = "Stopped"
        refreshUIState()
    }

    func handleCaptureFailure() {
        isSessionRunning = false
        unsentText = taskText
        if !CGPreflightScreenCaptureAccess() {
            pauseForPermission(.screenRecordingOff)
        } else {
            if let app = capturePipeline.sharedApplicationID {
                issue = LiveIssue(kind: .captureFailed, title: "Can’t see the shared app",
                                  detail: "Show a window of \(app) on this display and retry.", actions: [.retry])
            } else {
                issue = LiveIssue(.captureFailed)
            }
            taskLabel = "Couldn't capture the screen"
        }
    }

    func pauseForPermission(_ kind: LiveIssue.Kind) {
        if isSessionRunning, !waitingForDialog, let text = taskText { resumeTaskText = text }
        halt(.pausedByTakeover, reason: .permissionRevoked)
        issue = LiveIssue(kind)
        taskLabel = "Paused · Needs a permission"
        refreshUIState()
    }

    /// At the spend cap the task pauses: what couldn't be sent waits until the cap is raised.
    func checkSpendLimit() {
        guard let budget, !budget.allowsMore, issue?.kind != .limitReached else { return }
        issue = LiveIssue(.limitReached)
        if isSessionRunning { taskLabel = "Paused · Spending limit reached" }
    }

    func spendLimitRaised() {
        guard issue?.kind == .limitReached, budget?.allowsMore != false else { return }
        issue = nil
        guard let adapter = modelAdapter as? LiveModelLifecycle, adapter.hasUnsentTurn else { return }
        isSessionRunning = true
        taskLabel = taskText ?? "Continuing"
        Task { _ = await adapter.resendUnsent() }
    }

    /// The driver process exited: say so, start a new one, and continue the task.
    func handleDriverExit() {
        guard autoRecover else { return }
        if isSessionRunning, !waitingForDialog, let text = taskText { resumeTaskText = text }
        releaseAndQuiet()
        computahClient = nil
        isLiveCapture = false
        issue = LiveIssue(.driverRestarting)
        taskLabel = "Restarting the controls"
        driverRestarts += 1
        let attempt = driverRestarts
        trackTask { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(min(attempt, 5)) * 500_000_000)
            await self.startLiveSession(driver: self.makeDriver?())
            guard self.isLiveCapture else {
                self.issue = LiveIssue(kind: .driverRestarting, title: "The controls stopped",
                                       detail: "Quit and reopen Clanker.", actions: [])
                return
            }
            self.issue = nil
            if let text = self.resumeTaskText {
                self.resumeTaskText = nil
                self.resumeTask(text, note: "The controls restarted. Check this screenshot before repeating any action.")
            }
        }
    }

    /// A local action can finish during setup. Show its result briefly without losing the
    /// setup reminder or displacing a connection, permission or spending warning.
    func showBriefly(_ brief: LiveIssue, seconds: Double = 4) {
        guard issue == nil || (brief.kind == .appStillOpen && issue?.kind == .keyMissing) else { return }
        let setup = issue
        briefIssue?.timer.cancel()
        issue = brief
        let timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.clearBriefIssue()
        }
        briefIssue = (brief, setup, timer)
    }

    func clearBriefIssue() {
        guard let current = briefIssue else { return }
        briefIssue = nil
        current.timer.cancel()
        guard issue == current.shown else { return }
        let model = preferences.model
        issue = model.requiresAPIKey && !model.allowNetworkTransmission ? current.setup : nil
    }

    /// Hides a dismissible issue. A slow connection comes and goes by itself, so that one stays hidden until something else
    /// comes up. Anything else that fails again is news: the mic must not look dead.
    public func dismissIssue() {
        guard let current = issue, current.dismissible else { return }
        dismissedIssueKind = current.kind == .slowConnection ? current.kind : nil
        if briefIssue?.shown == current { clearBriefIssue() } else { issue = nil }
    }

    /// Acts on an issue's button.
    public func perform(_ action: LiveIssue.Action) {
        if let url = action.settingsURL {
            NSWorkspace.shared.open(url)
            return
        }
        switch action {
        case .enterKey, .chooseModel: NotificationCenter.default.post(name: .liveIssueEnterKey, object: nil)
        case .openSpendLimit: NotificationCenter.default.post(name: .openClankerSettings, object: nil)
        case .retry: retryConnection()
        case .cancelReconnect: cancelReconnect()
        default: break
        }
    }

    /// The server refused the API key: stop and say so.
    func handleKeyRejected() {
        let provider = preferences.model.provider
        issue = LiveIssue.keyRejected(for: provider)
        isSessionRunning = false
        taskLabel = "Your \(provider == .offlineRehearsal ? "OpenAI" : provider.shortName) key was rejected. Check Settings."
        refreshUIState()
    }
}

/// A failed action in a smaller window over a document. Geometry alone never
/// authorizes an action. It only identifies which dismissal to check.
struct DialogBlock {
    var window: ComputahWindowInfo
    let parent: ComputahWindowInfo
    var epoch: UInt64
    let call: String
    var blocked = false
}

extension LiveCompanionController {
    public var waitingForDialog: Bool { dialogTimeout != nil }

    /// The action receipt must still establish that the candidate actually blocked input.
    func dialogCandidate(for target: ComputahWindowInfo, in windows: [ComputahWindowInfo],
                         prior: DialogBlock?, epoch: UInt64, call: String) -> DialogBlock? {
        guard let index = windows.firstIndex(where: { $0.windowID == target.windowID }) else { return nil }
        // Trying the covered document must not forget a sheet still in front of it.
        if let prior, prior.blocked, prior.epoch == epoch,
           target.pid == prior.parent.pid, target.windowID == prior.parent.windowID,
           let sheet = windows.prefix(index).first(where: {
               $0.pid == target.pid && $0.windowID == prior.window.windowID && actionable($0)
           }) {
            return DialogBlock(window: sheet, parent: target, epoch: epoch, call: call)
        }
        let rect = target.bounds.cgRect
        guard let parent = windows.dropFirst(index + 1).first(where: {
            $0.pid == target.pid && $0.layer == 0 && actionable($0)
                && $0.bounds.cgRect.contains(CGPoint(x: rect.midX, y: rect.midY))
                && $0.bounds.cgRect.width * $0.bounds.cgRect.height > rect.width * rect.height
        }) else { return nil }
        return DialogBlock(window: target, parent: parent, epoch: epoch, call: call)
    }

    func clearDialogWait() {
        dialogTimeout?.cancel()
        dialogTimeout = nil
        dialogCheck?.cancel()
        dialogCheck = nil
        dialogBlock = nil
    }

    // A latency warning is informational. Errors, approvals and spending limits still stop recovery.
    private var canRecoverDialog: Bool {
        autoRecover && isLive && activeConfirm == nil && pendingReview == nil &&
            (issue == nil || issue?.kind == .slowConnection || issue?.kind == .displayChanged) && budget?.allowsMore != false
    }

    func waitForDialogIfBlocked() -> Bool {
        guard let block = dialogBlock, block.blocked, isCurrent(block.epoch),
              canRecoverDialog, taskText != nil else { return false }
        if waitingForDialog { return true }
        taskLabel = "Waiting for dialog"
        dialogTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled else { return }
            self.clearDialogWait()
            self.isSessionRunning = false
            self.taskLabel = "Paused"
            self.refreshUIState()
        }
        refreshUIState()
        return true
    }

    public func dialogClick(at point: CGPoint) {
        guard waitingForDialog, let block = dialogBlock,
              let hit = systemWindowAt?(point), hit.pid == block.window.pid else { return }
        // A sheet may have expanded. If it closed before hit testing, require the
        // original footprint and the exact parent underneath the click.
        if hit.windowID == block.window.windowID {
            guard hit.bounds.cgRect.contains(point) else { return }
        } else {
            guard hit.windowID == block.parent.windowID, block.window.bounds.cgRect.contains(point) else { return }
        }
        checkDialogDismissal(block)
    }

    public func dialogReturn() {
        guard waitingForDialog, let block = dialogBlock, systemFocusedPID?() == block.window.pid,
              systemFrontWindow?(block.window.pid)?.windowID == block.window.windowID else { return }
        checkDialogDismissal(block)
    }

    func refreshDialogWaitAfterDisplayChange() {
        dialogBlock?.epoch = coordinator.stateEpoch
        // A layout change invalidates the query, not the person's dismissal.
        if let block = dialogBlock, dialogCheck != nil { checkDialogDismissal(block) }
    }

    private func checkDialogDismissal(_ block: DialogBlock) {
        dialogCheck?.cancel()
        dialogCheck = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.dialogCheck = nil } }
            // Mouse-down precedes the actual dismissal and AppKit's close animation.
            try? await Task.sleep(for: .milliseconds(150))
            while let self, !Task.isCancelled, self.userIdleSeconds() < self.takeoverQuietSeconds {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, let parent = await self.dismissedDialogParent(block),
                  self.isCurrent(block.epoch), self.waitingForDialog, self.isSessionRunning, !self.isUserSpeaking,
                  self.systemFocusedPID?() == parent.pid,
                  self.userIdleSeconds() >= self.takeoverQuietSeconds, self.canRecoverDialog,
                  let text = self.taskText else { return }
            self.dialogCheck = nil
            self.clearDialogWait()
            self.computahClient?.invalidateWindowListCache()
            self.windowSnapshots.removeAll()
            self.keyboardTarget = parent
            self.keysFollowFocus = false
            self.followWorkWindow = true
            self.lastProblem = nil
            self.resumeTask(text, note: "The person dismissed the blocking window. Check the fresh screenshot and continue only the remaining steps. Do not replay the blocked action or infer approval from the dismissal.")
        }
    }

    /// A sheet can still be listed during its closing animation. Retry only while
    /// that same sheet remains in front. Losing focus ends this click's check.
    private func dismissedDialogParent(_ block: DialogBlock) async -> ComputahWindowInfo? {
        for delay in [0, 250, 600] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard isCurrent(block.epoch), waitingForDialog, isSessionRunning, !isUserSpeaking,
                  systemFocusedPID?() == block.parent.pid, userIdleSeconds() >= takeoverQuietSeconds,
                  let windows = try? await computahClient?.listWindows(bypassCache: true),
                  isCurrent(block.epoch),
                  let front = windows.first(where: { $0.pid == block.parent.pid && actionable($0) })
            else { return nil }
            if front.windowID == block.window.windowID { continue }
            guard front.windowID == block.parent.windowID,
                  !windows.contains(where: { $0.windowID == block.window.windowID }) else { return nil }
            return front
        }
        return nil
    }
}

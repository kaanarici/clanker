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
        monitor.start(queue: DispatchQueue(label: "computah-live.network"))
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
    func pauseForConnection() {
        stopReply()
        if isSessionRunning, let text = taskText { resumeTaskText = text }
        releaseAndQuiet()
        if voiceState == .listening || voiceState == .muted {
            Task { await self.capturePipeline.stopWarmStream() }
            audioPipeline.stopMicrophone(playCue: false)
            let active = transcriber
            Task { await active.stop() }
            voiceState = .off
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
        resumeTask(text, note: "The connection dropped and came back, so earlier context is gone. "
            + "Actions you took before may already have taken effect: check this screenshot before repeating any.")
    }

    /// Continues a task with a fresh screenshot and a note for the model, keeping the task's text.
    func resumeTask(_ text: String, note: String) {
        stoppedByUser = false
        haltState = .active
        isSessionRunning = true
        taskLabel = text
        let rev = coordinator.steer(instruction: text).steeringRevision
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
        if ms > slowReplyMS {
            slowStreak += 1
            if slowStreak >= 2, issue == nil { issue = LiveIssue(.slowConnection) }
        } else {
            slowStreak = 0
            if issue?.kind == .slowConnection { issue = nil }
        }
    }

    func handleServerError(code: String, message: String) {
        let lower = (code + " " + message).lowercased()
        if ["context_length_exceeded", "string_above_max_length", "request_too_large"].contains(code)
            || lower.contains("too long") || lower.contains("maximum context") {
            unsentText = taskText
            issue = LiveIssue(.requestTooLong)
        } else if code == "output_truncated" {
            issue = LiveIssue(kind: .modelUnavailable, title: "Reply cut short",
                              detail: "The model hit its output limit. Check the last step before continuing.", dismissible: true)
        } else if code == "insufficient_quota" {
            issue = LiveIssue.quotaExhausted(for: preferences.model.provider)
        } else if ["server_error", "service_unavailable", "overloaded", "rate_limit_exceeded"].contains(code)
                    || lower.contains("overloaded") || lower.contains("try again") {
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
        if isSessionRunning, let text = taskText { resumeTaskText = text }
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
        if isSessionRunning, let text = taskText { resumeTaskText = text }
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
                                       detail: "Quit and reopen Computah Live.", actions: [])
                return
            }
            self.issue = nil
            if let text = self.resumeTaskText {
                self.resumeTaskText = nil
                self.resumeTask(text, note: "The controls restarted. Check this screenshot before repeating any action.")
            }
        }
    }

    /// Shows a dismissible issue for a few seconds.
    func showBriefly(_ brief: LiveIssue, seconds: Double = 4) {
        guard issue == nil else { return }
        issue = brief
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if self?.issue == brief { self?.issue = nil }
        }
    }

    /// Hides a dismissible issue; the same kind stays hidden until a different issue comes up.
    public func dismissIssue() {
        guard let current = issue, current.dismissible else { return }
        dismissedIssueKind = current.kind
        issue = nil
    }

    /// Acts on an issue's button.
    public func perform(_ action: LiveIssue.Action) {
        if let url = action.settingsURL {
            NSWorkspace.shared.open(url)
            return
        }
        switch action {
        case .enterKey, .chooseModel: NotificationCenter.default.post(name: .liveIssueEnterKey, object: nil)
        case .openSpendLimit: NotificationCenter.default.post(name: .liveIssueOpenSpendLimit, object: nil)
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

import Foundation

/// Voice latency: the screen goes ahead at speech onset or the first typed key, and is re-checked at speech end.
extension LiveCompanionController {
    /// The adapter when it talks to the native-audio realtime model.
    var nativeAdapter: OpenAIResponsesWebSocketAdapter? {
        (modelAdapter as? OpenAIResponsesWebSocketAdapter).flatMap { $0.configuration.isRealtime ? $0 : nil }
    }

    private var adapterIsIdle: Bool {
        (modelAdapter as? OpenAIResponsesWebSocketAdapter).map { !$0.isBusy } ?? false
    }

    /// Speech onset or the first typed character of a new task: start timing and send the screen ahead.
    func beginTurn(mode: String) {
        guard adapterIsIdle else { return }
        timeline = TurnTimeline()
        timeline.mode = mode
        beginPreload()
    }

    /// End of speech: commit the turn first (transcriber or native model), then re-check the preloaded screen.
    func handleSpeechEnd(_ endNS: UInt64) {
        let waitedMS = audioPipeline.meter.lastEndSilenceMS
        if timeline.speechEndNS == nil {
            let waited = UInt64(waitedMS) * 1_000_000
            timeline.speechEndNS = endNS > waited ? endNS - waited : endNS
            timeline.endpointMS = waitedMS
        }
        if nativeAdapter != nil {
            finishNativeSpokenTurn()
        } else {
            let active = transcriber
            audioLine.add { await active.commitTurn(endedAtMonotonicNS: endNS) }
            if active.backend == .gptLiveTranscribe, !isSessionRunning { awaitAnswer() }
            // If speech held a prior partial/continuation and the new tail produced no extra words, flush cleanly.
            if pendingVoiceContinuation != nil {
                continuationFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard let self, !Task.isCancelled, !self.isUserSpeaking, !self.audioPipeline.meter.isSpeaking,
                          let pending = self.pendingVoiceContinuation else { return }
                    self.pendingVoiceContinuation = nil
                    self.lastVoiceSubmit = (text: pending.text, submittedAtNS: LiveClock.monotonicNanoseconds(), crop: pending.crop, hasVisibleAction: false)
                    self.submitOrSteerPrompt(pending.text, deicticCrop: pending.crop, preserveVoiceContinuationState: true)
                }
            }
        }
        refreshPreload()
    }

    /// Captures the screen and sends it (with the desk map) to the model while the user is still talking or typing.
    func beginPreload() {
        guard isLive, preloadTask == nil, let adapter = modelAdapter as? OpenAIResponsesWebSocketAdapter, !adapter.isBusy else { return }
        shownDisplayID = nil
        preloadedScreen = nil
        preloadChecked = false
        preloadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let screen = try? await self.observeScreen(), !Task.isCancelled else { return }
            if await adapter.preload(observation: screen.observation, frame: screen.frame), !Task.isCancelled {
                self.preloadedScreen = screen
            }
        }
    }

    /// A background app can start or quit without changing a pixel. Keep the current desk map
    /// and target, sending only the map with the words if the earlier upload was acknowledged.
    private func updatedMap(_ pre: (observation: Observation, frame: CapturedFrame),
                            _ now: (observation: Observation, frame: CapturedFrame)) -> CapturedFrame? {
        let a = pre.observation, b = now.observation
        guard nativeAdapter == nil, a.desktopContext != b.desktopContext,
              a.epoch == b.epoch, a.windowID == b.windowID, a.transform == b.transform,
              let bytes = pre.frame.jpegData, !bytes.isEmpty, bytes == now.frame.jpegData else { return nil }
        var frame = now.frame
        frame.identicalPreloadID = pre.frame.frameID
        return frame
    }

    /// Speech end: if the screen changed since the preload, send only a fresh screenshot; otherwise keep the preload.
    func refreshPreload() {
        guard let first = preloadTask, preloadRefreshTask == nil else { return }
        preloadRefreshTask = Task { @MainActor [weak self] in
            await first.value
            guard let self, !Task.isCancelled, let pre = self.preloadedScreen, let adapter = self.modelAdapter as? OpenAIResponsesWebSocketAdapter,
                  let now = try? await self.observeScreen(), !Task.isCancelled else { return }
            if let frame = self.updatedMap(pre, now) {
                self.preloadedScreen = (now.observation, frame)
                self.timeline.preload = "hit"
            } else if !ScreenChange.differs(pre, now) {
                // Actions stay grounded on the screenshot the model already has.
                self.coordinator.registerObservation(pre.observation)
                self.timeline.preload = "hit"
            } else if await adapter.preload(observation: now.observation, frame: now.frame) {
                guard !Task.isCancelled else { return }
                self.preloadedScreen = now
                self.timeline.preload = "refresh"
            } else {
                guard !Task.isCancelled else { return }
                self.preloadedScreen = nil
            }
            self.preloadChecked = true
        }
    }

    /// The screen a new turn is grounded on, from the preload when it is still current. Typed turns are checked
    /// here; a changed screen comes back fresh (and goes with the words). Nil when nothing was preloaded.
    func takePreloadedScreen() async -> (observation: Observation, frame: CapturedFrame)? {
        let first = preloadTask, refresh = preloadRefreshTask
        preloadTask = nil
        preloadRefreshTask = nil
        await first?.value
        await refresh?.value
        let pre = preloadedScreen, checked = preloadChecked
        preloadedScreen = nil
        preloadChecked = false
        guard let pre, pre.observation.epoch == coordinator.stateEpoch,
              pre.observation.displayGeneration == coordinator.displayGeneration else {
            timeline.preload = "miss"
            return nil
        }
        if checked { return pre }
        guard let now = try? await observeScreen() else { return nil }
        if let frame = updatedMap(pre, now) {
            timeline.preload = "hit"
            return (now.observation, frame)
        }
        if ScreenChange.differs(pre, now) {
            timeline.preload = "miss"
            return now
        }
        coordinator.registerObservation(pre.observation)
        timeline.preload = "hit"
        return pre
    }

    /// Native audio: speech end starts a task (or, while one runs, adds to it) with the audio the model heard.
    func finishNativeSpokenTurn() {
        guard let adapter = nativeAdapter else { return }
        startVoiceReviewCount(spoken: true)
        let busy = adapter.isBusy
        var rev = coordinator.steeringRevision
        if !busy {
            cancelAllInFlightTasks()
            stoppedByUser = false
            haltState = .active
            lastProblem = nil
            isSessionRunning = true
            taskLabel = "Working on it"
            if preloadTask == nil { shownDisplayID = nil }
            refreshUIState()
            rev = coordinator.steer(instruction: "Spoken task").steeringRevision
            timeline.submitNS = timeline.speechEndNS ?? LiveClock.monotonicNanoseconds()
        }
        let live = isLive
        Task { @MainActor [weak self] in
            guard let self else { return }
            var screen: (observation: Observation, frame: CapturedFrame)?
            if !busy {
                screen = live ? await self.takePreloadedScreen() : nil
                if screen == nil, live { screen = try? await self.observeScreen() }
                // No-op when this exact screen already went ahead.
                if let screen { await adapter.preload(observation: screen.observation, frame: screen.frame) }
            }
            let obs = screen?.observation ?? self.coordinator.latestObservation ?? self.publishFreshFixtureObservation(signature: "voice-turn")
            await adapter.submitAudioTurn(observation: obs, steeringRevision: rev, displayGeneration: self.coordinator.displayGeneration,
                                          connectionNamespace: self.coordinator.connectionNamespace)
        }
    }

    /// Logs the pending step once its outputs went out and the model answered.
    func logStep(nextNS: UInt64, next: String) {
        guard let step = pendingStep, step.sentNS != nil else { return }
        pendingStep = nil
        Self.log(step.logLine(nextNS: nextNS, next: next))
    }

    func markFirstActionDone() {
        guard timeline.firstToolCallNS != nil, timeline.firstActionDoneNS == nil else { return }
        timeline.firstActionDoneNS = LiveClock.monotonicNanoseconds()
        if let line = timeline.logLine { Self.log(line) }
    }
}

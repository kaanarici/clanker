import Foundation

/// The screen sent ahead of a request, at speech onset or the first typed key.
struct Preload {
    typealias Screen = (observation: Observation, frame: CapturedFrame)
    /// Gives the screen once the model has it.
    var sending: Task<Screen?, Never>?
    /// At speech end: the same screen, or the newer one that replaced it. Not `compared` when no new look was possible.
    var checking: Task<(screen: Screen?, compared: Bool), Never>?

    func cancel() {
        sending?.cancel()
        checking?.cancel()
    }
}

/// Voice latency: the screen goes ahead at speech onset or the first typed key, and is re-checked at speech end.
extension LiveCompanionController {
    /// The model is answering, or its actions are still running.
    var modelIsBusy: Bool { (modelAdapter as? LiveModelLifecycle)?.isBusy == true }

    /// The adapter when it talks to the native-audio realtime model.
    var nativeAdapter: OpenAIResponsesWebSocketAdapter? {
        (modelAdapter as? OpenAIResponsesWebSocketAdapter).flatMap { $0.configuration.isRealtime ? $0 : nil }
    }

    /// Cancels any speculative preload that will not be used (e.g. withdrawn speech or cleared draft).
    func cancelPreload() {
        preload.cancel()
        preload = Preload()
    }

    /// Speech onset or the first typed character of a new task: start timing and send the screen ahead.
    func beginTurn(mode: String) {
        guard modelAdapter is OpenAIResponsesWebSocketAdapter, !modelIsBusy else { return }
        timeline = TurnTimeline()
        timeline.mode = mode
        beginPreload()
    }

    /// End of speech: commit the turn first (transcriber or native model), then re-check the preloaded screen.
    func handleSpeechEnd(_ endNS: UInt64) {
        guard endNS >= speechWithdrawnNS else { return }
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
            wordsComing = true
            audioLine.add { await active.commitTurn(endedAtMonotonicNS: endNS) }
            if active.backend == .gptLiveTranscribe, !isSessionRunning { awaitAnswer() }
            // An empty final means silence. No reply at all might be a lost correction.
            if active.backend == .appleOnDevice || pendingVoiceContinuation != nil {
                let delay = continuationFlushDelay
                continuationFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: delay)
                    guard let self, !Task.isCancelled, self.transcriber === active, self.wordsComing else { return }
                    self.speechWithdrawnNS = max(self.speechWithdrawnNS, endNS)
                    self.missedSpeech()
                }
            }
        }
        refreshPreload()
    }

    /// Captures the screen and sends it (with the desk map) to the model while the user is still talking or typing.
    func beginPreload() {
        guard isLive, preload.sending == nil, let adapter = modelAdapter as? OpenAIResponsesWebSocketAdapter, !adapter.isBusy else { return }
        if !isSessionRunning { leaveWorkBehind() }
        shownDisplayID = nil
        preload.sending = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let screen = try? await self.observeScreen(), !Task.isCancelled,
                  await adapter.preload(observation: screen.observation, frame: screen.frame), !Task.isCancelled else { return nil }
            return screen
        }
    }

    /// A background app can start or quit without changing a pixel. Keep the current desk map
    /// and target, sending only the map with the words if the earlier upload was acknowledged.
    private func updatedMap(_ pre: Preload.Screen, _ now: Preload.Screen) -> CapturedFrame? {
        let a = pre.observation, b = now.observation
        guard nativeAdapter == nil, a.desktopContext != b.desktopContext,
              a.epoch == b.epoch, a.windowID == b.windowID, a.transform == b.transform,
              let bytes = pre.frame.jpegData, !bytes.isEmpty, bytes == now.frame.jpegData else { return nil }
        var frame = now.frame
        frame.identicalPreloadID = pre.frame.frameID
        return frame
    }

    /// The preload, if it still shows the screen as it is `now`. Actions stay grounded on the picture the model has.
    private func stillGood(_ pre: Preload.Screen, _ now: Preload.Screen) -> Preload.Screen? {
        var same = pre
        if let frame = updatedMap(pre, now) {
            same = (now.observation, frame)
        } else if ScreenChange.differs(pre, now) {
            return nil
        } else {
            coordinator.registerObservation(pre.observation)
        }
        timeline.preload = "hit"
        return same
    }

    /// Speech end: if the screen changed since the preload, send only a fresh screenshot; otherwise keep the preload.
    func refreshPreload() {
        guard let first = preload.sending, preload.checking == nil else { return }
        preload.checking = Task { @MainActor [weak self] in
            let pre = await first.value
            guard let self, !Task.isCancelled, let pre, let adapter = self.modelAdapter as? OpenAIResponsesWebSocketAdapter,
                  let now = try? await self.observeScreen(), !Task.isCancelled else { return (pre, false) }
            if let same = self.stillGood(pre, now) { return (same, true) }
            guard await adapter.preload(observation: now.observation, frame: now.frame), !Task.isCancelled else { return (nil, true) }
            self.timeline.preload = "refresh"
            return (now, true)
        }
    }

    /// The screen a new turn is grounded on, from the preload when it is still current. Typed turns are checked
    /// here; a changed screen comes back fresh (and goes with the words). Nil when nothing was preloaded.
    func takePreloadedScreen() async -> Preload.Screen? {
        let taken = preload
        preload = Preload()
        let first = await taken.sending?.value, checked = await taken.checking?.value
        guard let pre = checked.map({ $0.screen }) ?? first, pre.observation.epoch == coordinator.stateEpoch,
              pre.observation.displayGeneration == coordinator.displayGeneration else {
            timeline.preload = "miss"
            return nil
        }
        if checked?.compared == true { return pre }
        guard let now = try? await observeScreen() else { return nil }
        if let same = stillGood(pre, now) { return same }
        timeline.preload = "miss"
        return now
    }

    /// Native audio: speech end starts a task (or, while one runs, adds to it) with the audio the model heard.
    func finishNativeSpokenTurn() {
        guard let adapter = nativeAdapter else { return }
        startVoiceReviewCount(spoken: true)
        let busy = adapter.isBusy
        if !busy {
            cancelAllInFlightTasks()
            haltState = .active
            lastProblem = nil
            // Its words were only heard by the model, so there is nothing to resume from later.
            taskText = nil
            leaveWorkBehind()
            isSessionRunning = true
            taskLabel = "Working on it"
            if preload.sending == nil { shownDisplayID = nil }
            refreshUIState()
            coordinator.steer()
            timeline.submitNS = timeline.speechEndNS ?? LiveClock.monotonicNanoseconds()
        }
        let live = isLive, rev = coordinator.steeringRevision, epoch = coordinator.stateEpoch
        trackTask { this in
            var screen: Preload.Screen?
            if !busy, live {
                screen = await this.takePreloadedScreen()
                guard this.isCurrent(epoch) else { return }
                if screen == nil { screen = try? await this.observeScreen() }
                guard this.isCurrent(epoch) else { return }
                // No-op when this exact screen already went ahead.
                if let screen { await adapter.preload(observation: screen.observation, frame: screen.frame) }
                guard this.isCurrent(epoch) else { return }
            }
            guard this.isCurrent(epoch) else { return }
            let obs = screen?.observation ?? this.anyObservation
            await adapter.submitAudioTurn(observation: obs, steeringRevision: rev, displayGeneration: this.coordinator.displayGeneration,
                                          connectionNamespace: this.coordinator.connectionNamespace)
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

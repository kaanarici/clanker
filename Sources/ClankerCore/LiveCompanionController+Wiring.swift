import AppKit
import Foundation

/// Wiring: the driver session, the model adapter and transcriber, their callbacks, and spoken replies.
extension LiveCompanionController {
    /// Connects to the `computah` driver (inheriting the host app's TCC permissions).
    public func startLiveSession(driver: ComputahProcessClient? = nil) async {
        await capturePipeline.stop()
        guard let client = driver ?? ComputahProcessClient.locateBinary().map(ComputahProcessClient.init(binaryURL:)) else {
            driverHealth = ComputahHealthSummary(ok: false, protocolVersion: 1, backend: "computah-process", detail: "computah binary not found (run cargo build --release)")
            isLiveCapture = false
            taskLabel = "Couldn't start. Check Accessibility."
            refreshUIState()
            return
        }

        client.onAsyncEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch event {
                case .leaseStopped(let leaseID, let reason):
                    self.leases = self.leases.filter { $0.value.leaseID != leaseID }
                    if reason.lowercased().contains("escape") { self.pauseForPhysicalTakeover(reason: .escapeKey) }
                case .foregroundEnded(_, _, let reason):
                    if reason.lowercased().contains("escape") { self.pauseForPhysicalTakeover(reason: .escapeKey) }
                case .shutdownAck:
                    self.leases.removeAll()
                }
            }
        }
        client.foregroundPerAction = preferences.preferForegroundControl
        client.onUnexpectedExit = { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleDriverExit() }
        }

        computahClient = client
        activeDriver = client
        driverHealth = await client.health()
        isLiveCapture = driverHealth.ok

        screenLayout = .now
        KeyboardLayout.follow()
        if screenReconfigObserver == nil {
            screenReconfigObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // macOS also posts this when a screen only adjusts its brightness range, every few seconds on some.
                    let layout = ScreenLayout.now
                    guard let self, layout != self.screenLayout else { return }
                    self.screenLayout = layout
                    self.handleDisplayReconfiguration()
                }
            }
        }
        if isLiveCapture {
            await refreshDisplays()
            targetWindowTitle = "Ready (computah)"
        } else {
            primaryDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        }
        refreshUIState()
    }

    /// Stops every cached lease and shuts down the driver process.
    public func stopLiveSession() async {
        resetRecovery()
        cancelAllInFlightTasks()
        if let obs = screenReconfigObserver {
            NotificationCenter.default.removeObserver(obs)
            screenReconfigObserver = nil
        }
        if let client = computahClient {
            for lease in leases.values {
                _ = try? await client.stopLease(leaseID: lease.leaseID, reason: "app_shutdown", userInitiated: false)
            }
            leases.removeAll()
            await client.shutdown()
        }
        reviewScenes.removeAll()
        computahClient = nil
        isLiveCapture = false
    }

    /// Bumps the display generation (rejecting in-flight actions), refreshes displays and re-observes.
    public func handleDisplayReconfiguration() {
        coordinator.registerDisplayReconfiguration()
        // A local command has no pending model call to re-ground or resume.
        if localQuitTask != nil && !observingQuit {
            isSessionRunning = false
            taskLabel = "Paused"
        }
        cancelAllInFlightTasks(displayChanged: true)
        Task { await self.capturePipeline.stopWarmStream() }
        actionTail = nil
        overlayEngine.cancelActiveInProgress(immediateRemove: false)
        if let primary = NSScreen.screens.first?.frame.height {
            primaryDisplayHeight = primary
        }
        guard isLive, !stoppedByUser else { return refreshUIState() }
        let shownBefore = shownDisplayID
        trackTask { [weak self] in
            guard let self else { return }
            await self.refreshDisplays()
            if !Task.isCancelled, self.waitingForDialog, let block = self.dialogBlock,
               let current = self.systemFrontWindow?(block.window.pid),
               current.pid == block.window.pid, current.windowID == block.window.windowID {
                self.dialogBlock?.window = current
            }
            if let shownBefore, !self.cachedDisplays.contains(where: { $0.displayID == shownBefore }) {
                self.shownDisplayID = nil
                self.showBriefly(LiveIssue(.displayChanged))
            }
            if self.isSessionRunning && !self.waitingForDialog && !self.stoppedByUser && self.localQuitTask == nil, let screen = try? await self.observeScreen() {
                await (self.modelAdapter as? LiveModelLifecycle)?.answerPendingCalls(
                    Self.json(ok: false, error: "display_changed: the displays changed; check the desk map and screenshot again"),
                    observation: screen.observation, steeringRevision: self.coordinator.steeringRevision,
                    displayGeneration: self.coordinator.displayGeneration, connectionNamespace: self.coordinator.connectionNamespace)
            }
            self.refreshUIState()
        }
    }

    static func makeAdapter(_ config: ModelConfiguration, voiceMode: VoiceMode = .transcribe, allowHelpers: Bool = false, key: String?, budget: LiveBudget?, deltaIntervalMS: UInt64 = 24) -> LiveModelAdapter {
        guard config.provider != .offlineRehearsal else {
            return RehearsalScriptAdapter(configuration: config, deltaIntervalMS: deltaIntervalMS)
        }
        var config = config
        if config.provider == .openAIResponses {
            if voiceMode == .native {
                let network = config.allowNetworkTransmission
                config = .realtimeNative
                config.allowNetworkTransmission = network
            }
            log("model: \(config.modelID)")
            let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key, allowHelpers: allowHelpers)
            adapter.budget = budget
            return adapter
        }
        log("model: \(config.provider.rawValue)/\(config.modelID)")
        let adapter = HTTPStreamingModelAdapter(configuration: config, runtimeAPIKey: key, allowHelpers: allowHelpers)
        adapter.budget = budget
        return adapter
    }

    static func makeTranscriber(for backend: TranscriptionBackendKind, locale: String, allowNetwork: Bool, key: String?, budget: LiveBudget? = nil) -> StreamingTranscriber {
        log("voice: \(backend.rawValue)")
        switch backend {
        case .appleOnDevice: return AppleOnDeviceTranscriber(localeIdentifier: locale)
        case .gptLiveTranscribe:
            let client = GPTLiveTranscribeClient(allowNetworkTransmission: allowNetwork, runtimeAPIKey: key)
            client.budget = budget
            client.context = { SpeechContext.current(locale: locale) }
            return client
        case .offlineStub: return OfflineStubTranscriber()
        }
    }

    public func setModelAdapter(_ adapter: LiveModelAdapter) {
        let previous = modelAdapter
        Task { await previous.disconnect() }
        resetRecovery()
        modelAdapter = adapter
        slowStreak = 0
        switch issue?.kind {
        case .offline, .reconnecting, .connectionFailed, .slowConnection:
            issue = isOnline ? nil : LiveIssue(.offline)
        default: break
        }
        wireModelAdapterCallbacks()
    }

    /// Replaces the API key in place for the current provider (or switches from offline rehearsal to OpenAI).
    public func setAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var modelCfg = preferences.model
        if modelCfg.provider == .offlineRehearsal {
            modelCfg = .preferredTerraFast
        }
        setProviderConfiguration(modelCfg, apiKey: trimmed.isEmpty ? nil : trimmed)
    }

    /// Switches provider, model ID, endpoint URL, and key cleanly in place, keeping voice and visuals working.
    public func setProviderConfiguration(_ config: ModelConfiguration, apiKey: String?) {
        let switchingProvider = config.provider != preferences.model.provider
        if isSessionRunning || coordinator.pendingReview != nil || reconnectTask != nil || resumeTaskText != nil {
            halt(.stopped, reason: .stopButton)
        }
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        runtimeAPIKey = trimmed.isEmpty ? nil : trimmed
        if config.provider == .openAIResponses {
            openAIAPIKey = runtimeAPIKey
        }
        let hasValidTarget = config.provider == .offlineRehearsal
            ? false
            : (!config.requiresAPIKey || !trimmed.isEmpty) && !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var modelCfg = config
        modelCfg.allowNetworkTransmission = hasValidTarget

        if issue?.kind == .keyRejected || issue?.kind == .keyMissing || issue?.kind == .modelUnavailable {
            if config.requiresAPIKey && trimmed.isEmpty {
                issue = LiveIssue.keyMissing(for: config.provider)
            } else {
                issue = nil
            }
        } else if config.requiresAPIKey && trimmed.isEmpty && config.provider != .offlineRehearsal {
            issue = LiveIssue.keyMissing(for: config.provider)
        }

        var next = preferences
        next.model = modelCfg
        if !modelCfg.provider.supportsNativeAudio { next.voiceMode = .transcribe }
        next.useOfflinePractice = config.provider == .offlineRehearsal
        next.compatibleServerIsKeyless = config.provider == .customCompatible && trimmed.isEmpty
        if next.useOfflinePractice {
            next.transcriptionBackend = .offlineStub
        } else if modelCfg.provider == .openAIResponses {
            if !trimmed.isEmpty && (switchingProvider || next.transcriptionBackend == .offlineStub) { next.transcriptionBackend = .gptLiveTranscribe }
        } else if switchingProvider || modelCfg.isLocalEndpoint || (openAIAPIKey ?? "").isEmpty {
            next.transcriptionBackend = .appleOnDevice
        }
        applyPreferences(next, credentialsChanged: true)

        if hasValidTarget {
            if autoRecover && usesInternet { startNetworkWatch() }
            Task { @MainActor [weak self] in
                guard let self, self.preferences.model == modelCfg else { return }
                if !self.isLiveCapture { await self.startLiveSession() }
                guard self.preferences.model == modelCfg else { return }
                self.warmUpModelConnection()
            }
        } else if config.provider == .offlineRehearsal {
            halt(.stopped, reason: .stopButton)
            activeDriver = fixtureDriver
            Task { @MainActor [weak self] in
                guard let self, self.preferences.useOfflinePractice else { return }
                await self.stopLiveSession()
            }
        }
        refreshUIState()
    }

    public func setTranscriber(_ newTranscriber: StreamingTranscriber) {
        let previous = transcriber
        transcriber = newTranscriber
        wireTranscriberCallbacks()
        Task { [weak self] in
            await previous.stop()
            guard let self, self.transcriber === newTranscriber, self.nativeAdapter == nil,
                  self.micIsOn else { return }
            self.openEar()
        }
    }

    func startTranscriber(_ source: StreamingTranscriber) async {
        guard transcriber === source, micIsOn else { return }
        do {
            try await source.start()
            Self.log("voice on: \(type(of: source))")
        } catch {
            Self.log("voice failed to start: \(type(of: source)) \(error)")
            guard transcriber === source, micIsOn else { return }
            audioPipeline.stopMicrophone(playCue: false)
            voiceState = .unavailable
            isCompactVoiceMode = false
            switch error {
            case AppleOnDeviceTranscriber.StartError.permission:
                issue = LiveIssue(kind: .speechUnavailable, title: "Speech Recognition is off",
                                  detail: "Allow speech recognition to dictate on this Mac.",
                                  actions: [.openSpeechSettings], dismissible: true)
            case AppleOnDeviceTranscriber.StartError.language:
                issue = LiveIssue(kind: .speechUnavailable, title: "Language unavailable on this Mac",
                                  detail: "Choose another voice language or download it in Dictation settings.", dismissible: true)
            default:
                issue = LiveIssue(.speechUnavailable)
            }
            refreshUIState()
            await source.stop()
        }
    }

    func wireCallbacks() {
        wireModelAdapterCallbacks()
        wireTranscriberCallbacks()

        capturePipeline.setCallbacks(
            onFrame: { _ in },
            onStateChange: { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Locking halts everything; unlocking lets the next commands through again.
                    let locked = newState == .pausedScreenLocked || newState == .pausedSecureInput
                    self.coordinator.setScreenLockOrSecureInput(locked, reason: .screenLocked)
                    if locked { self.overlayEngine.cancelActiveInProgress(immediateRemove: false) }
                    self.refreshUIState()
                }
            }
        )

        // The main queue keeps these in the order the microphone sent them. A task each would not.
        let inOrder: @Sendable (@escaping @MainActor @Sendable (LiveCompanionController) -> Void) -> Void = { [weak self] body in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self { body(self) } } }
        }
        audioPipeline.onMeterUpdate = { level, bands, speaking in
            inOrder { $0.meter(level: level, bands: bands, speaking: speaking) }
        }
        // The mic is input only: audio goes to the transcriber, never to Terra.
        audioPipeline.onAudioChunk = { chunk, speechOnset in
            inOrder { this in
                if speechOnset {
                    Self.log("voice: speech started")
                    this.handleSpeechOnset(atMonotonicNS: chunk.captureMonotonicNS)
                    this.beginTurn(mode: this.nativeAdapter == nil ? "transcribe" : "native")
                }
                // Native: the realtime model hears the mic. Otherwise audio goes only to the transcriber.
                if let native = this.nativeAdapter {
                    native.streamAudio(chunk, speechOnset: speechOnset)
                } else {
                    let ear = this.transcriber
                    this.audioLine.add { await ear.appendAudioChunk(chunk, speechOnset: speechOnset) }
                }
            }
        }
        audioPipeline.onSpeechEnd = { endNS in
            Self.log("voice: speech ended")
            inOrder { $0.handleSpeechEnd(endNS) }
        }
        audioPipeline.onLost = {
            inOrder { this in
                guard this.micIsOn else { return }
                this.stopListening(playCue: false)
                this.voiceState = .unavailable
                this.isCompactVoiceMode = false
                this.issue = LiveIssue(kind: .speechUnavailable, title: "Microphone disconnected",
                                       detail: "Connect one, then turn voice on again.", dismissible: true)
                this.refreshUIState()
            }
        }
        fixtureDriver.onDocumentChanged = { [weak self] text in
            Task { @MainActor [weak self] in self?.practiceDocumentText = text }
        }
        fixtureDriver.onButtonClicked = { [weak self] label in
            Task { @MainActor [weak self] in self?.practiceLastButtonClicked = label }
        }
    }

    func stopReply() {
        guard replyID != nil else { return }
        replyID = nil
        replySpeech?.stop()
        audioPipeline.setPlayingReply(false)
        voiceSessionChanged()
    }

    func speakReply(_ text: String) {
        guard preferences.speakReplies, !isUserSpeaking, !stoppedByUser, !text.isEmpty else { return }
        stopReply()
        let id = UUID()
        replyID = id
        voiceSessionChanged()
        audioPipeline.setPlayingReply(true)
        if replySpeech == nil { replySpeech = MacReplySpeech() }
        replySpeech?.speak(String(text.prefix(1500)), language: preferences.speechLocaleIdentifier) { [weak self] in
            guard let self, self.replyID == id else { return }
            self.replyID = nil
            self.audioPipeline.setPlayingReply(false)
            self.voiceSessionChanged()
        }
    }

    private func showTextReply(_ text: String, context: TurnContext) {
        guard !stoppedByUser, isSessionRunning, context.rev == coordinator.steeringRevision,
              context.ns == coordinator.connectionNamespace, context.dispGen == coordinator.displayGeneration,
              let transform = context.obs?.transform else { return }
        let anchor = transform.normalizedToCGDesktop(CGPoint(x: 0.5, y: 0.28))
        overlayEngine.upsertLabel(id: "assistant-reply", anchorCG: anchor, text: text, reduceMotion: effectiveReduceMotion)
        speakReply(text)
        refreshUIState()
    }

    private func wireModelAdapterCallbacks() {
        // A provider can change between the network callback and its turn on the main actor.
        let deliver: @Sendable (@escaping @MainActor @Sendable (LiveCompanionController) -> Void) -> Void = {
            [weak self, weak source = modelAdapter] body in
            Task { @MainActor [weak self, weak source] in
                guard let self, let source, self.modelAdapter === source else { return }
                body(self)
            }
        }
        modelAdapter.setUpdateHandler { update in deliver { $0.handleIncomingUpdate(update) } }
        guard let live = modelAdapter as? LiveModelLifecycle else { return }
        live.onConnectionReset = { _ in
            deliver { controller in
                controller.coordinator.beginNewConnectionNamespace()
                controller.pendingReview = nil
                controller.cancelConfirm()
                controller.handleSocketDropped(immediate: true)
            }
        }
        (live as? HTTPStreamingModelAdapter)?.onTextReply = { text, context in
            deliver { $0.showTextReply(text, context: context) }
        }
        live.onTaskFinished = { deliver { $0.finishTask() } }
        live.onAuthRejected = { deliver { $0.handleKeyRejected() } }
        live.onDisconnected = { deliver { $0.handleSocketDropped() } }
        live.onServerError = { code, message in deliver { $0.handleServerError(code: code, message: message) } }
        live.onReplyLatency = { ms in deliver { $0.noteReplyLatency(ms) } }
        live.onOutputsSent = {
            let now = LiveClock.monotonicNanoseconds()
            deliver { controller in
                if controller.pendingStep?.sentNS == nil { controller.pendingStep?.sentNS = now }
                controller.awaitAnswer()
            }
        }
        live.onToolCallReady = { tool in
            let now = LiveClock.monotonicNanoseconds()
            deliver { $0.logStep(nextNS: now, next: tool) }
        }
        live.onToolCallStarted = {
            let now = LiveClock.monotonicNanoseconds()
            deliver { controller in
                controller.gotAnswer()
                guard controller.timeline.submitNS != nil, controller.timeline.firstToolCallNS == nil else { return }
                controller.timeline.firstToolCallNS = now
            }
        }
    }

    private func wireTranscriberCallbacks() {
        transcriber.setHandlers(
            onDelta: { [weak self, weak source = transcriber] partial in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let source, self.transcriber === source else { return }
                        self.audioPipeline.meter.transcriptLooksUnfinished = SpeechEndpointer.looksUnfinished(partial.text)
                        self.showSpoken(partial.text)
                        self.noticeSpokenWords(partial.text)
                    }
                }
            },
            onFinal: { [weak self, weak source = transcriber] utterance in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let source, self.transcriber === source else { return }
                        self.handleFinalTranscript(utterance)
                    }
                }
            }
        )
    }

    /// The microphone reports 50 times a second. Each report shown redraws the composer, so silence shows
    /// nothing new and speech is shown 30 times a second. Starting and stopping always come through at once.
    public func meter(level: Float, bands: [Float], speaking: Bool, now: Double = LiveClock.monotonicSeconds()) {
        let wasSpeaking = isUserSpeaking
        let quiet = !speaking && level < Self.quietLevel && voiceLevel < Self.quietLevel
        if speaking != wasSpeaking || !quiet && now - meterShownAt >= 0.03 {
            meterShownAt = now
            voiceLevel = level
            voiceBands = bands
            if speaking != wasSpeaking { isUserSpeaking = speaking }
        }
        if wasSpeaking && !speaking { flushHelperReportsIfIdle() }
    }

    static let quietLevel: Float = 0.08

}

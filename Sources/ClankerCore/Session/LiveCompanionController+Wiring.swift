import AppKit
import Foundation

/// Wiring: the driver session, the model adapter and transcriber, their callbacks, and spoken replies.
extension LiveCompanionController {
    /// Connects to the `computah` driver (inheriting the host app's TCC permissions).
    public func startLiveSession(driver: ComputahProcessClient? = nil) async {
        await startLiveSession(driver: driver, fromRestart: false)
    }

    func startLiveSession(driver: ComputahProcessClient? = nil, fromRestart: Bool) async {
        if !fromRestart { driverRestartTask = nil }
        await capturePipeline.stop()
        guard !Task.isCancelled else { return }
        guard let client = driver ?? ComputahProcessClient.locateBinary().map(ComputahProcessClient.init(binaryURL:)) else {
            driverHealth = ComputahHealthSummary(ok: false, protocolVersion: 1, backend: "computah-process", detail: "computah binary not found (run cargo build --release)")
            isLiveCapture = false
            taskLabel = "Couldn't start. Check Accessibility."
            refreshUIState()
            return
        }

        client.onAsyncEvent = { [weak self, weak client] event in
            Task { @MainActor [weak self, weak client] in
                guard let this = self, let client, this.computahClient === client else { return }
                let ended: String
                switch event {
                case .leaseStopped(let leaseID, let reason):
                    this.leases = this.leases.filter { $0.value.leaseID != leaseID }
                    ended = reason
                case .foregroundEnded(_, _, let reason): ended = reason
                case .shutdownAck: return this.leases.removeAll()
                case .unknown: return
                }
                if ended.lowercased().contains("escape") { this.pauseForPhysicalTakeover(reason: .escapeKey) }
            }
        }
        client.foregroundPerAction = preferences.preferForegroundControl
        client.onUnexpectedExit = { [weak self, weak client] _ in
            Task { @MainActor [weak self, weak client] in
                guard let this = self, let client, this.computahClient === client else { return }
                this.handleDriverExit()
            }
        }

        if let prior = computahClient, prior !== client {
            leases.removeAll()
            windowSnapshots.removeAll()
            prior.terminate()
        }
        computahClient = client
        activeDriver = client
        let health = await client.health()
        guard !Task.isCancelled, computahClient === client else {
            if computahClient === client {
                computahClient = nil
                activeDriver = fixtureDriver
                isLiveCapture = false
            }
            client.terminate()
            return
        }
        driverHealth = health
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
            guard !Task.isCancelled, computahClient === client else {
                if Task.isCancelled, computahClient === client {
                    computahClient = nil
                    activeDriver = fixtureDriver
                    isLiveCapture = false
                    client.terminate()
                    refreshUIState()
                }
                return
            }
            targetWindowTitle = "Ready (computah)"
        } else {
            primaryDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        }
        refreshUIState()
    }

    /// Stops every cached lease and shuts down the driver process.
    public func stopLiveSession() async {
        driverRestartTask = nil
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
        deferredReviewID = nil
        overlayEngine.cancelActiveInProgress(immediateRemove: false)
        if let primary = NSScreen.screens.first?.frame.height {
            primaryDisplayHeight = primary
        }
        guard isLive, !stoppedByUser else { return refreshUIState() }
        let shownBefore = shownDisplayID
        trackTask { this in
            await this.refreshDisplays()
            if !Task.isCancelled, this.waitingForDialog, let block = this.dialogBlock,
               let current = this.systemFrontWindow?(block.window.pid),
               current.pid == block.window.pid, current.windowID == block.window.windowID {
                this.dialogBlock?.window = current
            }
            if let shownBefore, this.displayBounds(shownBefore) == nil {
                this.shownDisplayID = nil
                this.showBriefly(LiveIssue(.displayChanged))
            }
            if this.isSessionRunning && !this.waitingForDialog && !this.stoppedByUser && this.localQuitTask == nil, let screen = try? await this.observeScreen() {
                await (this.modelAdapter as? LiveModelLifecycle)?.answerPendingCalls(
                    Self.json(ok: false, error: "display_changed: the displays changed; check the desk map and screenshot again"),
                    observation: screen.observation, steeringRevision: this.coordinator.steeringRevision,
                    displayGeneration: this.coordinator.displayGeneration, connectionNamespace: this.coordinator.connectionNamespace)
            }
            this.refreshUIState()
        }
    }

    static func makeAdapter(_ preferences: CompanionPreferences, key: String?, budget: LiveBudget?, deltaIntervalMS: UInt64 = 24) -> LiveModelAdapter {
        var config = preferences.model
        if config.provider == .offlineRehearsal { return RehearsalScriptAdapter(configuration: config, deltaIntervalMS: deltaIntervalMS) }
        if config.provider == .openAIResponses {
            if preferences.voiceMode == .native {
                config = .realtimeNative
                config.allowNetworkTransmission = preferences.model.allowNetworkTransmission
            }
            log("model: \(config.modelID)")
        } else {
            log("model: \(config.provider.rawValue)/\(config.modelID)")
        }
        return liveAdapter(config, key: key, budget: budget, allowHelpers: preferences.enableHelpers)
    }

    /// The connection to a model, for the main agent or, with `helperInstructions`, for a helper.
    static func liveAdapter(_ config: ModelConfiguration, key: String?, budget: LiveBudget?, allowHelpers: Bool = false, helperInstructions: String? = nil,
                            webSocket: LiveWebSocketTransport? = nil, http: LiveHTTPStreamTransport? = nil) -> LiveModelLifecycle {
        let adapter: LiveModelLifecycle = config.provider == .openAIResponses || config.provider == .offlineRehearsal
            ? OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key, transport: webSocket, instructions: helperInstructions,
                                              allowHelpers: allowHelpers, scripted: helperInstructions == nil)
            : HTTPStreamingModelAdapter(configuration: config, runtimeAPIKey: key, transport: http, instructions: helperInstructions, allowHelpers: allowHelpers)
        adapter.budget = budget
        return adapter
    }

    static func makeTranscriber(_ preferences: CompanionPreferences, key: String?, budget: LiveBudget? = nil) -> StreamingTranscriber {
        let locale = preferences.speechLocaleIdentifier
        log("voice: \(preferences.transcriptionBackend.rawValue)")
        switch preferences.transcriptionBackend {
        case .appleOnDevice: return AppleOnDeviceTranscriber(localeIdentifier: locale)
        case .gptLiveTranscribe:
            let client = GPTLiveTranscribeClient(allowNetworkTransmission: preferences.model.allowNetworkTransmission && key?.isEmpty == false, runtimeAPIKey: key)
            client.budget = budget
            let sharedApp = preferences.sharedApplicationID
            let excludedApps = preferences.excludedApplicationIDs
            client.context = {
                SpeechContext.current(locale: locale, sharedApplicationID: sharedApp, excludedApplicationIDs: excludedApps)
            }
            return client
        case .offlineStub: return OfflineStubTranscriber()
        }
    }

    public func setModelAdapter(_ adapter: LiveModelAdapter) {
        letGo("adapter_changed")
        stopAllHelpers()
        _ = cancelConfirm()
        if coordinator.pendingReview != nil { _ = coordinator.resolvePendingReview(decision: .denied) }
        pendingReview = nil
        let previous = modelAdapter
        Task { await previous.disconnect() }
        resetRecovery()
        coordinator.beginNewConnectionNamespace()
        modelAdapter = adapter
        slowStreak = 0
        switch issue?.kind {
        case .offline, .reconnecting, .connectionFailed, .slowConnection:
            issue = isOnline ? nil : LiveIssue(.offline)
        default: break
        }
        wireModelAdapterCallbacks()
        refreshUIState()
    }

    /// Replaces the API key in place for the current provider (or switches from offline rehearsal to OpenAI).
    public func setAPIKey(_ key: String) {
        setProviderConfiguration(preferences.model.provider == .offlineRehearsal ? .preferredTerraFast : preferences.model, apiKey: key)
    }

    /// Switches provider, model ID, endpoint URL, and key cleanly in place, keeping voice and visuals working.
    public func setProviderConfiguration(_ config: ModelConfiguration, apiKey: String?) {
        let switchingProvider = config.provider != preferences.model.provider
        if isSessionRunning || coordinator.pendingReview != nil || reconnectTask != nil || resumeTaskText != nil {
            halt(.stopped, reason: .stopButton)
        }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", isPractice = config.provider == .offlineRehearsal
        runtimeAPIKey = key.isEmpty ? nil : key
        if config.provider == .openAIResponses { openAIAPIKey = runtimeAPIKey }
        let lacksKey = config.requiresAPIKey && key.isEmpty
        let hasValidTarget = !isPractice && !lacksKey && !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if issue?.kind == .keyRejected || issue?.kind == .keyMissing || issue?.kind == .modelUnavailable { issue = nil }
        if lacksKey { issue = LiveIssue.keyMissing(for: config.provider) }

        var next = preferences
        next.model = config
        next.model.allowNetworkTransmission = hasValidTarget
        if !config.provider.supportsNativeAudio { next.voiceMode = .transcribe }
        next.useOfflinePractice = isPractice
        next.compatibleServerIsKeyless = config.provider == .customCompatible && key.isEmpty
        if isPractice {
            next.transcriptionBackend = .offlineStub
        } else if config.provider == .openAIResponses {
            if !key.isEmpty && (switchingProvider || next.transcriptionBackend == .offlineStub) { next.transcriptionBackend = .gptLiveTranscribe }
        } else if switchingProvider || config.isLocalEndpoint || (openAIAPIKey ?? "").isEmpty {
            next.transcriptionBackend = .appleOnDevice
        }
        applyPreferences(next, credentialsChanged: true)

        if hasValidTarget {
            if autoRecover && usesInternet { startNetworkWatch() }
            let model = next.model
            Task { @MainActor [weak self] in
                guard let self, self.preferences.model == model else { return }
                if !self.isLiveCapture { await self.startLiveSession() }
                if self.preferences.model == model { self.warmUpModelConnection() }
            }
        } else if isPractice {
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
        closingEar = nil
        wordsComing = false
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
            if case GPTLiveTranscribeClient.StartError.authRejected = error {
                handleTranscriberAuthRejected()
                await source.stop()
                return
            }
            audioPipeline.stopMicrophone(playCue: false)
            withdrawSpeech()
            audioPipeline.meter.stopSpeaking()
            isUserSpeaking = false
            wordsComing = false
            liveTranscript = ""
            voiceLevel = 0
            voiceBands = Array(repeating: 0, count: 8)
            releaseSpeechHold()
            let why = switch error {
            case AppleOnDeviceTranscriber.StartError.permission:
                LiveIssue(kind: .speechUnavailable, title: "Speech Recognition is off", detail: "Allow speech recognition to dictate on this Mac.",
                          actions: [.openSpeechSettings], dismissible: true)
            case AppleOnDeviceTranscriber.StartError.language:
                LiveIssue(kind: .speechUnavailable, title: "Language unavailable on this Mac",
                          detail: "Choose another voice language or download it in Dictation settings.", dismissible: true)
            default: LiveIssue(.speechUnavailable)
            }
            voiceIsUnavailable(why)
            await source.stop()
        }
    }

    func wireCallbacks() {
        wireModelAdapterCallbacks()
        wireTranscriberCallbacks()

        capturePipeline.onLock(onMain { this, locked in
            // Locking halts everything; unlocking lets the next commands through again.
            this.coordinator.setScreenLockOrSecureInput(locked)
            if locked { this.overlayEngine.cancelActiveInProgress(immediateRemove: false) }
            this.refreshUIState()
        })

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
                this.voiceIsUnavailable(LiveIssue(kind: .speechUnavailable, title: "Microphone disconnected",
                                                  detail: "Connect one, then turn voice on again.", dismissible: true))
            }
        }
        fixtureDriver.onDocumentChanged = onMain { $0.practiceDocumentText = $1 }
    }

    private func voiceIsUnavailable(_ why: LiveIssue) {
        voiceState = .unavailable
        isCompactVoiceMode = false
        issue = why
        refreshUIState()
    }

    func handleTranscriberAuthRejected() {
        guard micIsOn else { return }
        stopListening(playCue: false)
        isCompactVoiceMode = false
        if preferences.model.provider == .openAIResponses {
            handleKeyRejected()
        } else {
            voiceIsUnavailable(LiveIssue(
                kind: .keyRejected,
                title: "OpenAI voice key was refused",
                detail: "Update your OpenAI key in Settings, or switch to on-device dictation.",
                actions: [.enterKey],
                dismissible: true
            ))
        }
    }

    /// A callback from another thread, handed to the main one.
    private func onMain<Value: Sendable>(_ body: @escaping @MainActor @Sendable (LiveCompanionController, Value) -> Void) -> @Sendable (Value) -> Void {
        { [weak self] value in Task { @MainActor [weak self] in if let self { body(self, value) } } }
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
        // FIFO main-queue delivery preserves tool-call sequence order and `onTextReply` before `onTaskFinished`,
        // while still ignoring callbacks from a superseded model adapter.
        let deliver: @Sendable (@escaping @MainActor @Sendable (LiveCompanionController) -> Void) -> Void = {
            [weak self, weak source = modelAdapter] body in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let source, self.modelAdapter === source else { return }
                    body(self)
                }
            }
        }
        modelAdapter.setUpdateHandler { update in deliver { $0.handleIncomingUpdate(update) } }
        guard let live = modelAdapter as? LiveModelLifecycle else { return }
        live.onConnectionReset = { _ in
            deliver { this in
                this.coordinator.beginNewConnectionNamespace()
                this.pendingReview = nil
                this.cancelConfirm()
                this.handleSocketDropped(immediate: true)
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
            deliver { this in
                if this.pendingStep?.sentNS == nil { this.pendingStep?.sentNS = now }
                this.awaitAnswer()
            }
        }
        live.onToolCallReady = { tool in
            let now = LiveClock.monotonicNanoseconds()
            deliver { $0.logStep(nextNS: now, next: tool) }
        }
        live.onToolCallStarted = {
            let now = LiveClock.monotonicNanoseconds()
            deliver { this in
                this.gotAnswer()
                if this.timeline.submitNS != nil, this.timeline.firstToolCallNS == nil { this.timeline.firstToolCallNS = now }
            }
        }
    }

    private func wireTranscriberCallbacks() {
        // In the order they were said, and only from the transcriber still in use.
        let deliver: @Sendable (@escaping @MainActor @Sendable (LiveCompanionController) -> Void) -> Void = { [weak self, weak source = transcriber] body in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let self, let source, self.transcriber === source { body(self) }
                }
            }
        }
        transcriber.setHandlers(
            onDelta: { partial in
                deliver { this in
                    guard this.acceptsSpeech(partial) else { return }
                    this.audioPipeline.meter.transcriptLooksUnfinished = SpeechEndpointer.looksUnfinished(partial.text)
                    this.showSpoken(partial.text)
                    this.noticeSpokenWords(partial.text)
                }
            },
            onFinal: { utterance in deliver { $0.handleFinalTranscript(utterance) } })
        if let gpt = transcriber as? GPTLiveTranscribeClient {
            gpt.onAuthRejected = { deliver { $0.handleTranscriberAuthRejected() } }
        }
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

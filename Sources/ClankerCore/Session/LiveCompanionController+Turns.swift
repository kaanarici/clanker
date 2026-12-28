import AppKit
import Foundation

/// Turns: submitting and steering prompts, incoming model updates, voice input, Stop and takeover.
extension LiveCompanionController {
    /// A task title fit for the status pill: plain words, no underscores, at most 40 characters.
    nonisolated static func pillTitle(_ raw: String) -> String {
        let words = raw.replacingOccurrences(of: "_", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > 40 ? String(words.prefix(39)) + "…" : words
    }

    /// The task is done: the pill and agent cursor settle once queued drawing and actions finish.
    func finishTask() {
        logStep(nextNS: LiveClock.monotonicNanoseconds(), next: "done")
        pillSummaryTask = nil
        gotAnswer()
        guard isSessionRunning else {
            flushHelperReportsIfIdle()
            return
        }
        if waitForDialogIfBlocked() { return }
        priorDialogContext = nil
        pageWatchers.removeAll()
        isSessionRunning = false
        frontAtRest = frontAppPID()
        taskLabel = "Done"
        // It gave up after a step that didn't work. Coming quietly to rest would look like success.
        if let lastProblem { showBriefly(LiveIssue(kind: .notFinished, title: "This may not be finished", detail: lastProblem, dismissible: true), seconds: 8) }
        if !isUserSpeaking {
            liveTranscript = ""
        }
        refreshUIState()
        flushHelperReportsIfIdle()
    }

    /// A new request is about the last one's window, unless the person has gone to another app since.
    func leaveWorkBehind() {
        guard let rest = frontAtRest, let front = frontAppPID(), front != rest, front != keyboardTarget?.pid ?? openedApp,
              front != Self.ownPID else { return }
        forgetWork()
    }

    /// Sets an immediate crisp 1–3 word pill label and refines it asynchronously via `gpt-6-luna` in live mode.
    private func summarizeTaskForPill(_ raw: String) {
        pillSummaryTask = nil
        let immediate = PillSummarizer.localTaskLabel(for: raw)
        taskLabel = immediate
        guard preferences.model.provider == .openAIResponses, preferences.model.allowNetworkTransmission,
              let key = effectiveOpenAIAPIKey, !key.isEmpty else { return }
        let revision = coordinator.steeringRevision, summarizer = pillSummarizer
        pillSummaryTask = Task { @MainActor [weak self] in
            guard let label = await summarizer.summarizeTask(raw, apiKey: key), let self, !Task.isCancelled, self.isSessionRunning,
                  !self.stoppedByUser, self.coordinator.steeringRevision == revision, self.taskLabel == immediate else { return }
            self.taskLabel = label
        }
    }

    /// If the user resumes speaking within 1.5 s of an early voice submission before any visible
    /// action has occurred, cancel the early turn and hold its words to merge into the continuation.
    func handleSpeechOnset(atMonotonicNS nowNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        continuationFlushTask = nil
        guard let recent = lastVoiceSubmit, !recent.hasVisibleAction, nowNS >= recent.submittedAtNS,
              nowNS - recent.submittedAtNS <= Self.voiceContinuationWindowNS else { return }
        lastVoiceSubmit = nil
        let merged = pendingVoiceContinuation.map { "\($0.text) \(recent.text)" } ?? recent.text
        pendingVoiceContinuation = (text: merged, crop: recent.crop ?? pendingVoiceContinuation?.crop)
        cancelAllInFlightTasks()
        modelAdapter.silenceImmediately()
        let adapter = modelAdapter, revision = coordinator.steeringRevision
        Task { @MainActor [weak self] in
            guard self == nil || self?.coordinator.steeringRevision == revision else { return }
            await adapter.cancelInFlight(steeringRevision: revision)
        }
        isSessionRunning = false
        liveTranscript = merged
        refreshUIState()
    }

    public func handleFinalTranscript(_ utterance: TranscriptUtterance) {
        let trimmed = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Counts only: the log never holds what was said.
        Self.log("voice: final \(trimmed.split(whereSeparator: \.isWhitespace).count) words")
        guard acceptsSpeech(utterance) else { return }
        gotAnswer()
        wordsComing = false
        continuationFlushTask = nil
        // A preview may be only the first half of "yes, but wait". It can stop work,
        // never authorize it, launch a new task, or release a held request.
        if utterance.recognitionIncomplete {
            if stopCurrentTaskIfRequested(trimmed) { return }
            return missedSpeech(utterance)
        }
        guard !trimmed.isEmpty else {
            // The sentence they went on with had no more words: what they said before stands.
            if pendingVoiceContinuation != nil { return submitHeldSpeech() }
            cancelPreload()
            // A word or more was said and none came back. Say so, rather than leave them waiting.
            let saidMS = Double(utterance.completedNS - min(utterance.completedNS, utterance.speechOnsetNS)) / 1e6 - Double(audioPipeline.meter.lastEndSilenceMS)
            if saidMS > 500, !isUserSpeaking {
                liveTranscript = ""
                showBriefly(LiveIssue(kind: .notHeard, title: "Didn’t catch that", dismissible: true), seconds: 2.5)
            }
            return
        }
        lastSpokenOnsetNS = utterance.speechOnsetNS
        if issue?.kind == .notHeard { clearBriefIssue() }
        if timeline.speechEndNS != nil, timeline.finalTranscriptNS == nil { timeline.finalTranscriptNS = LiveClock.monotonicNanoseconds() }
        // A spoken yes or no answers a waiting confirmation without steering the task.
        if pendingVoiceContinuation == nil, answerCard(with: utterance) { return }
        takeSpokenRequest(utterance)
    }

    func missedSpeech(_ preview: TranscriptUtterance? = nil) {
        wordsComing = false
        cancelPreload()
        forgetHeldSpeech()
        wordsForCard = nil
        cardReading = nil
        liveTranscript = ""
        if let preview, SpokenAnswer.read(preview.text, card: "") == .no, answerCard(with: preview) { return }
        if issue == nil {
            showBriefly(LiveIssue(kind: .notHeard, title: "Didn’t catch that", dismissible: true), seconds: 2.5)
        }
    }

    func takeSpokenRequest(_ utterance: TranscriptUtterance) {
        let trimmed = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if handleSpokenSteer(trimmed) { return }
        // Onset has already paused this turn. A complete stop still belongs locally.
        if pendingVoiceContinuation != nil, stopCurrentTaskIfRequested(trimmed) { return }
        let obs = anyObservation
        let crop = deicticResolver.resolve(utterance: utterance, cursorLog: cursorLog, observation: obs, frameImage: latestFrameCGImage)
        let held = pendingVoiceContinuation
        let whole = held.map { "\($0.text) \(trimmed)" } ?? trimmed
        liveTranscript = whole
        // Never start labeling or typing while the mic is still hearing speech: hold and merge instead.
        pendingVoiceContinuation = (text: whole, crop: crop ?? held?.crop)
        submitHeldSpeech()
    }

    /// Sends what was held for the rest of a sentence, once it is clear no more is coming.
    func submitHeldSpeech() {
        guard let (words, crop) = pendingVoiceContinuation, !isUserSpeaking, !audioPipeline.meter.isSpeaking else { return }
        pendingVoiceContinuation = nil
        // Only the start of a task can still be taken back and joined to what follows. A detail added to running work
        // stands: taking it back would take the work with it.
        lastVoiceSubmit = modelIsBusy ? nil : (text: words, submittedAtNS: LiveClock.monotonicNanoseconds(), crop: crop, hasVisibleAction: false)
        submitOrSteerPrompt(words, deicticCrop: crop, preserveVoiceContinuationState: true)
    }

    public func warmUpModelConnection() {
        let adapter = modelAdapter
        Task { await adapter.warmUp() }
    }

    /// Match only a complete command. Mixed requests still need the model to interpret the rest.
    private func stopCurrentTaskIfRequested(_ raw: String) -> Bool {
        guard pendingVoiceContinuation != nil || isSessionRunning || penIsBusy || !drawQueue.isEmpty,
              SpokenCue.isStop(raw)
                || pendingVoiceContinuation != nil && raw.trimmingCharacters(in: .punctuationCharacters).lowercased() == "cancel" else { return false }
        // Use the same local interruption barrier as Escape without stopping the mic.
        pauseForPhysicalTakeover(reason: .escapeKey)
        activeWidgets.removeAll { $0.phase == .building }
        pillSummaryTask = nil
        promptText = ""
        liveTranscript = ""
        taskLabel = voiceState == .listening ? "Listening" : "Ready"
        refreshUIState()
        return true
    }

    /// A new task or an additive steer, unless the user explicitly stops work.
    public func submitOrSteerPrompt(
        _ text: String? = nil,
        deicticCrop: DeicticCropAttachment? = nil,
        preserveVoiceContinuationState: Bool = false
    ) {
        let raw = (text ?? promptText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        stopReply()
        if stopCurrentTaskIfRequested(raw) { return }
        if !preserveVoiceContinuationState { forgetHeldSpeech() }
        // Over the spend limit nothing is sent; the text stays for when the limit is raised.
        if budget?.allowsMore == false {
            cancelPreload()
            unsentText = raw
            // Left where it was typed. Spoken words go there too, unless something else is.
            if text != nil, promptText.isEmpty { restoreDraft(raw) }
            issue = LiveIssue(.limitReached)
            taskLabel = "Spending limit reached"
            return refreshUIState()
        }
        restoreDraft("")
        // Clear committed speech right away so the pill never reverts to a previous turn's transcription.
        if !isUserSpeaking { liveTranscript = "" }
        if issue?.kind == .navigationUnconfirmed { clearBriefIssue() }
        startVoiceReviewCount(spoken: preserveVoiceContinuationState)
        let busy = modelIsBusy
        let canNavigate = isLive && !busy && !isSessionRunning && pendingReview == nil && deicticCrop == nil
            && nativeAdapter == nil && modelAdapter.configuration.provider != .offlineRehearsal
        let instant = canNavigate ? InstantCommand(raw) : nil
        let quit = canNavigate && activeConfirm == nil && !preferences.guideOnly && !preferences.useOfflinePractice
            ? NamedAppQuit.match(raw, running: quitTargets) : nil
        if !isSessionRunning { leaveWorkBehind() }
        isSessionRunning = true
        if busy, StatusTitle.isSet(taskLabel) {
            noteSteer(SpokenCue.read(raw) == .correct || speechHoldUntilNS == .max ? "Changing that" : "Adding that")
        } else if let quit { taskLabel = "Closing \(quit.name)" }
        else if instant == nil { summarizeTaskForPill(raw) }
        else { taskLabel = PillSummarizer.localTaskLabel(for: raw) }

        // A recovery on a fresh connection needs the goal as well as the latest correction.
        let steeringObservation = busy ? coordinator.latestObservation : nil
        if let goal = taskText, steeringObservation != nil, !waitingForDialog {
            taskText = "\(goal)\nUser follow-up: \(raw)"
        } else {
            // A new request supersedes a blocked one. A reconnect may still need its context.
            priorDialogContext = waitingForDialog ? taskText : nil
            taskText = raw
        }
        clearDialogWait()
        if let steeringObservation {
            let adapter = modelAdapter, context = coordinator.context(on: steeringObservation)
            // Register the correction before releasing the wait's output. Never wake a later delay.
            let delay = Self.replacesPendingAction(raw) || SpokenCue.read(raw) == .correct ? requestedDelay : nil
            let held = speechHoldUntilNS
            trackTask { this in
                await adapter.submit(raw, crop: deicticCrop, in: context)
                delay?.cancel()
                // Only now: the correction is on its way before any held action reports back.
                // A newer "wait" keeps its own hold.
                if this.speechHoldUntilNS == held { this.releaseSpeechHold() }
            }
            return refreshUIState()
        }

        cancelAllInFlightTasks()
        skippedCallIDs.removeAll()
        releaseSpeechHold()
        // A new request instead of the one waiting for a busy model.
        if outages > 0 || issue?.kind == .serviceUnavailable {
            reconnectTask = nil
            resumeTaskText = nil
            outages = 0
            issue = nil
        }
        startedOverFor = nil
        activeWidgets.removeAll { $0.phase == .building && $0.ownerID == nil }
        haltState = .active
        shownDisplayID = nil
        lastProblem = nil
        takeoverResumeTask = nil
        unsentText = nil
        if timeline.finalTranscriptNS == nil { timeline = TurnTimeline(); timeline.mode = "typed" }
        timeline.submitNS = LiveClock.monotonicNanoseconds()
        let revision = coordinator.steer()
        if !(modelAdapter is LiveModelLifecycle) {
            // The offline rehearsal replays a scripted answer, so a new prompt replaces the old drawing.
            overlayEngine.cancelActiveInProgress(immediateRemove: false)
            drawQueue.removeAll()
        } else {
            // Starting a fresh turn while idle fades out transient past-turn answer labels and frosts
            // (explicitly named `named-…` drawings/panels stay until cleared).
            _ = overlayEngine.fadeTransientPastTurnMarks()
        }
        refreshUIState()

        let live = isLive, epoch = coordinator.stateEpoch
        if let quit {
            // The process is already bound. A reconnect must never replay this as a model request.
            taskText = nil
            resumeTaskText = nil
            preload.cancel()
            preload = Preload()
            localQuitTask = Task { [weak self] in await self?.requestQuit(quit, epoch: epoch, revision: revision) }
            return
        }
        trackTask { this in
            guard let screen = await this.screenForTurn(live: live, preloaded: true), this.isCurrent(epoch),
                  this.coordinator.steeringRevision == revision else { return }
            this.refreshUIState()
            if let instant {
                let update = instant.update(for: screen.observation, revision: revision, namespace: this.coordinator.connectionNamespace,
                                            generation: this.coordinator.displayGeneration)
                this.timeline.firstToolCallNS = LiveClock.monotonicNanoseconds()
                this.instantCallID = update.commandID
                return this.handleIncomingUpdate(update, origin: .instant)
            }
            if live { this.awaitAnswer() }
            await this.modelAdapter.submit(raw, frame: screen.frame, crop: deicticCrop, in: this.coordinator.context(on: screen.observation))
        }
    }

    /// The screen a request goes with, or the fixture frame when offline. Nil once it is said that it can't be captured.
    func screenForTurn(live: Bool, preloaded: Bool = false) async -> (observation: Observation, frame: CapturedFrame?)? {
        if !live {
            // Production live network providers must never silently receive a synthetic fixture window while
            // the driver or capture pipeline is unavailable.
            if preferences.model.allowNetworkTransmission && autoRecover {
                if !stoppedByUser {
                    handleCaptureFailure()
                    refreshUIState()
                }
                return nil
            }
            return (publishFreshFixtureObservation(), capturePipeline.latestFrame)
        }
        if preloaded, let screen = await takePreloadedScreen() { return screen }
        if let screen = try? await observeScreen() { return screen }
        if !stoppedByUser {
            handleCaptureFailure()
            refreshUIState()
        }
        return nil
    }

    /// Stop button or shortcut: ends the task, stops listening, clears overlays and releases the driver.
    public func stopSession(reason: InterruptionReason = .stopButton) {
        driverRestartTask = nil
        activeWidgets.removeAll { $0.phase == .building }
        halt(.stopped, reason: reason)
        Task { await self.capturePipeline.stopWarmStream() }
        stopListening(playCue: false)
        voiceLevel = 0
        voiceBands = Array(repeating: 0, count: 8)
        isUserSpeaking = false
        liveTranscript = ""
        pillSummaryTask = nil
        pendingHelperReports.removeAll()
        isCompactVoiceMode = false
        promptText = ""
        taskLabel = "Ready"
        refreshUIState()
    }

    /// Physical takeover (pointer, click, key, Esc): pauses everything until the next prompt; the mic stays as it was.
    public func pauseForPhysicalTakeover(reason: InterruptionReason) {
        // While a confirmation waits, moving toward it, clicking it, or pressing Tab answers it instead.
        if let active = activeConfirm {
            switch reason {
            case .physicalPointerMoved:
                return
            case .physicalClick:
                // The global monitor observes a click that already reached another app. Never
                // authorize a second delivery from that event or from an old cursor sample.
                if let review = pendingReview, review.commandID == active.id {
                    denyPendingReview(expected: review)
                    return
                }
                if handleConfirmClick(atCGPoint: CoordinateTransform.currentMouseCG(fallbackPrimaryHeight: primaryDisplayHeight)) { return }
                if let recent = cursorLog.latestPointCG(), handleConfirmClick(atCGPoint: recent) { return }
            case .physicalKeystroke:
                if overlayEngine.confirmState(id: active.id)?.outcome == .approved { return }
            case .escapeKey, .stopButton, .stopShortcut:
                _ = overlayEngine.resolveConfirm(id: active.id, approved: false)
            default:
                break
            }
        }
        let wasRunning = isSessionRunning
        halt(.pausedByTakeover, reason: reason)
        overlayEngine.cancelActiveInProgress(immediateRemove: false)
        taskLabel = "Paused · You have control"
        if autoRecover, wasRunning, [.physicalPointerMoved, .physicalClick, .physicalKeystroke].contains(reason) {
            resumeAfterQuiet()
        }
        refreshUIState()
    }

    public func triggerPhysicalTakeover(reason: InterruptionReason = .stopButton) {
        // Escape on a presented policy card is its Cancel shortcut. Outside that card it still stops.
        if reason == .escapeKey, let review = pendingReview, activeConfirm?.id == review.commandID,
           overlayEngine.confirmState(id: review.commandID)?.outcome == .cancelled {
            denyPendingReview(expected: review)
            return
        }
        if reason == .stopButton || reason == .stopShortcut {
            stopSession(reason: reason)
        } else {
            pauseForPhysicalTakeover(reason: reason)
        }
    }

    func halt(_ state: ControllerHaltState, reason: InterruptionReason) {
        stopReply()
        takeoverResumeTask = nil
        if [.stopButton, .stopShortcut, .escapeKey].contains(reason) {
            forgetWork()
            resetRecovery()
            withdrawSpeech()
            if case .reconnecting? = issue?.kind { issue = nil }
        }
        haltState = state
        gotAnswer()
        wordsForCard = nil
        cardReading = nil
        releaseSpeechHold()
        // Disarm the overlay and its Tab listener synchronously, before removing the card.
        if let activeConfirm { overlayEngine.resolveConfirm(id: activeConfirm.id, approved: false) }
        activeConfirm = nil
        stopAllHelpers()
        pendingHelperReports.removeAll()
        coordinator.physicalTakeover(reason: reason)
        deferredReviewID = nil
        pendingReview = nil
        letGo(reason.rawValue, cancelling: coordinator.steeringRevision)
    }

    /// Ends what is running, queued or drawing, and releases held keys and buttons. With `revision` the model's reply ends too.
    func letGo(_ reason: String, cancelling revision: UInt64? = nil) {
        preload.cancel()
        preload = Preload()
        _ = cancelConfirm()
        cancelAllInFlightTasks()
        actionTail = nil
        deferredReviewID = nil
        drawQueue.removeAll()
        previewedCommandIDs.removeAll()
        skippedCallIDs.removeAll()
        modelAdapter.silenceImmediately()
        isSessionRunning = false
        let adapter = modelAdapter, driver = activeDriver
        let leaseIDs = !isLive && revision != nil ? [practiceLeaseID] : leases.values.map(\.leaseID)
        leases.removeAll()
        pageWatchers.removeAll()
        Task { @MainActor [weak self] in
            if let revision, self == nil || self?.coordinator.steeringRevision == revision {
                await adapter.cancelInFlight(steeringRevision: revision)
            }
            for id in leaseIDs { await driver.emergencyStop(leaseID: id, reason: reason) }
        }
    }

    /// Listening or muted: the mic session is open.
    var micIsOn: Bool { voiceState == .listening || voiceState == .muted }

    /// What is being said, or was said and is still on its way as words, no longer counts.
    func withdrawSpeech() {
        speechWithdrawnNS = LiveClock.monotonicNanoseconds()
        voiceGeneration &+= 1
        cancelPreload()
        wordsComing = false
        if closingEar != nil {
            closingEar?.cancel()
            closingEar = nil
            let ear = transcriber
            earStopped = Task { await ear.stop() }
        }
        forgetHeldSpeech()
    }

    private func forgetHeldSpeech() {
        lastVoiceSubmit = nil
        pendingVoiceContinuation = nil
        continuationFlushTask = nil
    }

    /// Closes the mic and the transcriber. `finishing` lets the last sentence come back as words first.
    func stopListening(playCue: Bool, finishing: Bool = false) {
        audioPipeline.stopMicrophone(playCue: playCue)
        let ear = transcriber
        if finishing, nativeAdapter == nil, isUserSpeaking || wordsComing {
            wordsComing = true
            let gen = voiceGeneration
            // Behind the last audio, which is on the main queue already.
            if isUserSpeaking {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.voiceGeneration == gen else { return }
                        self.handleSpeechEnd(LiveClock.monotonicNanoseconds())
                    }
                }
            }
            closingEar = Task { @MainActor [weak self] in
                for _ in 0..<60 where self?.wordsComing == true && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                guard !Task.isCancelled else { return }
                self?.closingEar = nil
                self?.earStopped = Task { await ear.stop() }
            }
        } else {
            voiceGeneration &+= 1
            closingEar?.cancel()
            closingEar = nil
            wordsComing = false
            earStopped = Task { await ear.stop() }
        }
        audioPipeline.meter.stopSpeaking()
        isUserSpeaking = false
        voiceState = .off
        // With the mic off nobody can say "go on".
        releaseSpeechHold()
    }

    public func toggleVoice() {
        stopReply()
        if micIsOn {
            stopListening(playCue: preferences.voiceCuesEnabled, finishing: true)
            isCompactVoiceMode = false
            return
        }
        refreshPermissions()
        guard permissions.microphoneGranted, (try? audioPipeline.startMicrophone(playCue: preferences.voiceCuesEnabled)) != nil,
              audioPipeline.voiceState == .listening else {
            voiceState = .unavailable
            issue = LiveIssue(permissions.microphoneGranted ? .speechUnavailable : .microphoneOff)
            return
        }
        if issue?.kind == .speechUnavailable || issue?.kind == .microphoneOff { issue = nil }
        voiceState = audioPipeline.voiceState
        isCompactVoiceMode = true
        if nativeAdapter == nil {
            openEar()
        } else {
            warmUpModelConnection()
        }
    }

    /// Opens the transcriber ahead of the audio already coming in: the first words wait for the connection.
    func openEar() {
        // Still open for the last sentence.
        if let closingEar {
            closingEar.cancel()
            self.closingEar = nil
            return
        }
        let ear = transcriber, stopped = earStopped
        audioLine.add { [weak self] in
            await stopped?.value
            await self?.startTranscriber(ear)
        }
    }

    public func handleIncomingUpdate(_ update: CommandUpdate, origin: LiveSessionCoordinator.Origin = .provider) {
        // After Stop or takeover nothing draws, moves, acts, or goes back to Terra.
        if stoppedByUser { return }
        // Only so that no card comes up for it. `fittedToField` looks again when the key is about to go: a line before
        // this one may be opening the panel, or closing it. With a card asked for anyway, it says what the key does.
        if !update.payload.requiresReview, let chord = update.payload.hotkeyChord, LiveSessionCoordinator.guardedHotkeySummary(for: chord) != nil {
            let dependsOnFilePanel = LiveSessionCoordinator.guardedHotkeySummary(for: chord, inFilePanel: true) == nil
            coordinator.inFilePanel = dependsOnFilePanel && (actionsAhead > 0 || (keyboardTarget?.pid ?? frontAppPID()).flatMap { inFilePanel?($0) } == true)
        }
        defer { coordinator.inFilePanel = false }
        let outcome = coordinator.ingest(update, liveObservation: coordinator.latestObservation, origin: origin)
        let callID = update.payload.toolCallID

        switch outcome {
        case .previewUpdated(let preview):
            previewedCommandIDs.insert(preview.commandID)
            renderPreviewOnOverlay(preview, isFinalized: false)

        case .annotationCommitted(let cmd):
            switch cmd.kind {
            case .wait:
                if coordinator.pendingReview != nil {
                    reply(callID, Self.json(ok: false, error: "\(SessionRejectionReason.pendingReviewBlocksExecution.rawValue): The screen changed or the user is busy; use the new screenshot."))
                } else {
                    inOrder(cmd.commandID) { await $0.waitThenReply(cmd) }
                }
            case .showWidget:
                reply(callID, Self.json(["ok": true, "id": commitWidget(from: cmd), "displayed": true]))
            case .spawnHelper:
                reply(callID, spawnHelperReply(cmd.payload))
            case .stopHelper:
                reply(callID, Self.json(["ok": true, "stopped": stopHelper(idOrName: cmd.payload.helperID ?? "")]))
            case .steerHelper:
                let steered = steerHelper(idOrName: cmd.payload.helperName ?? cmd.payload.helperID ?? "",
                                          instruction: cmd.payload.helperTask ?? cmd.payload.text ?? "")
                reply(callID, Self.json(["ok": steered, "steered": steered]))
            default:
                // Drawing is acknowledged as soon as its arguments are in, not when the pen finishes.
                draw(cmd)
                if cmd.kind == .label, let text = cmd.payload.labelText { speakReply(text) }
                reply(callID, Self.json(ok: true))
            }

        case .annotationsCleared(let payload):
            let removed = clearDrawings(payload)
            reply(callID, Self.json(ok: removed >= 0, error: removed < 0 ? "Name ids from the Drawings list, a display, or all=true." : nil))

        case .taskStatusUpdated(let title):
            pillSummaryTask = nil
            taskLabel = Self.pillTitle(title)
            reply(callID, Self.json(ok: true))

        case .actionReady(let proposal):
            switch proposal.kind {
            case .move:
                presentActionCue(for: proposal)
                reply(proposal.toolCallID, Self.json(ok: true))
            case .confirm:
                executeConfirmTool(proposal)
            case .look where !isLive: reply(proposal.toolCallID, Self.json(ok: false, error: "look needs the live driver"))
            case .openApp where !isLive: reply(proposal.toolCallID, Self.json(ok: false, error: "open needs the live driver"))
            case .look: inOrder(proposal.toolCallID) { $0.presentActionCue(for: proposal); await $0.executeLook(proposal) }
            case .openApp: inOrder(proposal.toolCallID) { $0.presentActionCue(for: proposal); await $0.executeOpenApp(proposal) }
            case .placeWindow where isLive: inOrder(proposal.toolCallID) { $0.presentActionCue(for: proposal); await $0.executePlaceWindow(proposal) }
            default: execute(proposal)
            }

        case .reviewRequired(let review):
            let epoch = coordinator.stateEpoch
            let previous = actionTail, denialsAtIssue = confirmDenials, correctionsAtIssue = speechCorrections
            let target = review.kind == .hotkey ? nil : coordinator.pendingReviewTargetPointCG
            let deferPresentation = previous != nil || isHeldForSpeech
            deferredReviewID = deferPresentation ? review.commandID : nil
            if !deferPresentation {
                pendingReview = review
                taskLabel = "Waiting for you"
            }
            trackTask { this in
                await previous?.value
                await this.waitWhileHeldForSpeech()
                guard this.isCurrent(epoch), this.coordinator.pendingReview == review else {
                    if this.deferredReviewID == review.commandID { this.deferredReviewID = nil }
                    return
                }
                let replyCallID = callID ?? this.coordinator.pendingReviewToolCallID
                let whyNot: String? = if this.speechCorrections != correctionsAtIssue {
                    "changed_by_user: not done. The user corrected the task first; follow their newest words"
                } else if this.confirmDenials != denialsAtIssue {
                    "not_confirmed: the confirm before this action was not approved"
                } else if let replyCallID, this.skippedCallIDs.remove(replyCallID) != nil {
                    "skipped: not done. An earlier action in this reply needs a look first"
                } else { nil }
                if this.deferredReviewID == review.commandID { this.deferredReviewID = nil }
                if let whyNot {
                    _ = this.coordinator.resolvePendingReview(decision: .denied)
                    if this.pendingReview == review { this.pendingReview = nil }
                    if let replyCallID { this.reply(replyCallID, Self.json(ok: false, error: whyNot)) }
                    return this.refreshUIState()
                }
                if deferPresentation {
                    this.pendingReview = review
                    this.taskLabel = "Waiting for you"
                    this.refreshUIState()
                }
                if let target { await this.noteReviewedControl(review, at: target, epoch: epoch) }
                if review.kind == .menuCommand { await this.noteReviewedMenu(review, epoch: epoch) }
                guard this.isCurrent(epoch), this.coordinator.pendingReview == review else { return }
                let outcome = await this.awaitOverlayConfirm(id: review.commandID, target: target, on: review.sourceObservation, label: review.summary,
                                                             startEpoch: epoch, usesComposerCard: true)
                // Skip if it was already resolved by hand.
                guard this.coordinator.pendingReview == review else { return }
                if outcome == .approved { this.executeApprovedReview(review) } else { this.denyPendingReview(outcome: outcome, expected: review) }
            }

        case .reviewCancelled:
            let didCancel = cancelConfirm()
            taskLabel = "Confirmation cancelled"
            reply(callID, Self.json(["cancelled": didCancel, "ok": true]))

        case .cancelled:
            if update.kind == .showWidget {
                activeWidgets.removeAll { $0.phase == .building && $0.buildingCallID == update.commandID }
            }
            overlayEngine.cancelActiveInProgress(immediateRemove: false)

        case .rejected(_, let reason):
            if origin == .instant {
                instantCallID = nil
                lastProblem = reason == .readOnlyModeActive ? "Guide only is on." : "The screen changed or input is paused."
                finishTask()
                break
            }
            // Calls from a superseded reply or connection get no answer; every other refusal goes back to Terra.
            guard update.op == .ready, let callID,
                  ![.staleSteeringRevision, .staleConnectionNamespace, .duplicateOrOutOfOrderSequence].contains(reason)
            else { break }
            let message = "The screen changed or the user is busy; use the new screenshot."
            if isLive {
                let receipt = ComputahActionReceipt(ok: false, commandID: update.commandID, toolCallID: callID, method: update.kind.rawValue,
                                                    elapsedMS: 0, refusalCode: reason.rawValue, message: message)
                let epoch = coordinator.stateEpoch
                trackTask { await $0.replyWithScreen(receipt, callID: callID, epoch: epoch) }
            } else {
                reply(callID, Self.json(ok: false, error: "\(reason.rawValue): \(message)"))
            }
        }
        refreshUIState()
    }

    private static func replacesPendingAction(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.prefix(3)
        guard let first = words.first else { return false }
        if ["correction", "cancel", "stop"].contains(first) { return true }
        // A negated "do not cancel" or an additive direction must leave the clock alone.
        let clauses = text.lowercased().split(whereSeparator: { ".!?".contains($0) })
        return clauses.dropFirst().contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("cancel ") }
    }

    /// Mutes or unmutes the mic without stopping voice or the task. While muted the model hears silence,
    /// so talking to someone else can't interrupt it.
    public func toggleMicMute() {
        guard micIsOn else { return }
        let mute = voiceState == .listening
        audioPipeline.setMuted(mute)
        voiceState = mute ? .muted : .listening
        if mute {
            // In the middle of a word it was not for us. After a pause they had finished, and only the end of the turn was due.
            if audioPipeline.meter.pauseMS < 300 { withdrawSpeech() }
            isUserSpeaking = false
            liveTranscript = ""
        }
    }
}

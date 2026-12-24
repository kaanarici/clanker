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
              front != UInt32(ProcessInfo.processInfo.processIdentifier) else { return }
        keyboardTarget = nil
        openedApp = nil
        offSpaceWorkWindow = nil
        keysFollowFocus = false
    }

    /// Sets an immediate crisp 1–3 word pill label and refines it asynchronously via `gpt-6-luna` in live mode.
    private func summarizeTaskForPill(_ raw: String, fallback: String? = nil) {
        pillSummaryTask = nil
        let immediate = fallback ?? PillSummarizer.localTaskLabel(for: raw)
        taskLabel = immediate
        guard preferences.model.provider == .openAIResponses, preferences.model.allowNetworkTransmission,
              let key = effectiveOpenAIAPIKey, !key.isEmpty else { return }
        let expectedRev = coordinator.steeringRevision
        let summarizer = pillSummarizer
        pillSummaryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let label = await summarizer.summarizeTask(raw, apiKey: key),
                  !Task.isCancelled,
                  self.isSessionRunning,
                  !self.stoppedByUser,
                  self.coordinator.steeringRevision == expectedRev,
                  self.taskLabel == immediate else { return }
            self.taskLabel = label
        }
    }

    /// If the user resumes speaking within 1.5 s of an early voice submission before any visible
    /// action has occurred, cancel the early turn and hold its words to merge into the continuation.
    internal func handleSpeechOnset(atMonotonicNS nowNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        continuationFlushTask = nil
        guard let recent = lastVoiceSubmit,
              !recent.hasVisibleAction,
              nowNS >= recent.submittedAtNS,
              nowNS - recent.submittedAtNS <= Self.voiceContinuationWindowNS else { return }
        lastVoiceSubmit = nil
        let merged = pendingVoiceContinuation.map { "\($0.text) \(recent.text)" } ?? recent.text
        pendingVoiceContinuation = (text: merged, crop: recent.crop ?? pendingVoiceContinuation?.crop)
        cancelAllInFlightTasks()
        let adapter = modelAdapter
        let rev = coordinator.steeringRevision
        Task { await adapter.cancelInFlight(steeringRevision: rev) }
        isSessionRunning = false
        liveTranscript = merged
        refreshUIState()
    }

    public func handleFinalTranscript(_ utterance: TranscriptUtterance) {
        let trimmed = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Counts only: the log never holds what was said.
        Self.log("voice: final \(trimmed.split(whereSeparator: \.isWhitespace).count) words")
        gotAnswer()
        wordsComing = false
        guard utterance.speechOnsetNS >= speechWithdrawnNS else {
            liveTranscript = ""
            return
        }
        guard !trimmed.isEmpty else {
            // The sentence they went on with had no more words: what they said before stands.
            if pendingVoiceContinuation != nil { return submitHeldSpeech() }
            // A word or more was said and none came back. Say so, rather than leave them waiting.
            let saidMS = Double(utterance.completedNS - min(utterance.completedNS, utterance.speechOnsetNS)) / 1e6 - Double(audioPipeline.meter.lastEndSilenceMS)
            if saidMS > 500, pendingVoiceContinuation == nil, !isUserSpeaking {
                liveTranscript = ""
                showBriefly(LiveIssue(kind: .notHeard, title: "Didn’t catch that", dismissible: true), seconds: 2.5)
            }
            return
        }
        if issue?.kind == .notHeard { clearBriefIssue() }
        continuationFlushTask = nil
        if timeline.speechEndNS != nil, timeline.finalTranscriptNS == nil { timeline.finalTranscriptNS = LiveClock.monotonicNanoseconds() }
        // A spoken yes or no answers a waiting confirmation without steering the task.
        if pendingVoiceContinuation == nil, answerCard(with: utterance) { return }
        takeSpokenRequest(utterance)
    }

    func takeSpokenRequest(_ utterance: TranscriptUtterance) {
        let trimmed = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if handleSpokenSteer(trimmed) { return }
        // Onset has already paused this turn. A complete stop still belongs locally.
        if pendingVoiceContinuation != nil, stopCurrentTaskIfRequested(trimmed) { return }
        let obs = coordinator.latestObservation ?? publishFreshFixtureObservation(signature: "voice-turn")
        let crop = deicticResolver.resolve(utterance: utterance, cursorLog: cursorLog, observation: obs, frameImage: latestFrameCGImage)
        let combined: String
        let effectiveCrop: DeicticCropAttachment?
        if let pending = pendingVoiceContinuation {
            combined = "\(pending.text) \(trimmed)"
            effectiveCrop = crop ?? pending.crop
        } else {
            combined = trimmed
            effectiveCrop = crop
        }
        liveTranscript = combined
        // Never start labeling or typing while the mic is still hearing speech: hold and merge instead.
        if audioPipeline.meter.isSpeaking || isUserSpeaking {
            pendingVoiceContinuation = (text: combined, crop: effectiveCrop)
            return
        }
        pendingVoiceContinuation = nil
        submitSpeech(combined, crop: effectiveCrop)
    }

    /// Sends what was held for the rest of a sentence, once it is clear no more is coming.
    func submitHeldSpeech() {
        guard let held = pendingVoiceContinuation, !isUserSpeaking, !audioPipeline.meter.isSpeaking else { return }
        pendingVoiceContinuation = nil
        submitSpeech(held.text, crop: held.crop)
    }

    private func submitSpeech(_ words: String, crop: DeicticCropAttachment?) {
        // Only the start of a task can still be taken back and joined to what follows. A detail added to running work
        // stands: taking it back would take the work with it.
        let adds = (modelAdapter as? LiveModelLifecycle)?.isBusy == true
        lastVoiceSubmit = adds ? nil : (text: words, submittedAtNS: LiveClock.monotonicNanoseconds(), crop: crop, hasVisibleAction: false)
        submitOrSteerPrompt(words, deicticCrop: crop, preserveVoiceContinuationState: true)
    }

    public func warmUpModelConnection() {
        let adapter = modelAdapter
        Task { await adapter.warmUp() }
    }

    /// Match only a complete command. Mixed requests still need the model to interpret the rest.
    private func stopCurrentTaskIfRequested(_ raw: String) -> Bool {
        guard pendingVoiceContinuation != nil || isSessionRunning || penIsBusy || !drawQueue.isEmpty else { return false }
        let words = raw.lowercased().split { !$0.isLetter }.joined(separator: " ")
        switch words {
        case "cancel" where pendingVoiceContinuation != nil && raw.trimmingCharacters(in: .punctuationCharacters).lowercased() == "cancel":
            break
        case "stop", "please stop", "stop please", "stop now", "stop drawing",
             "please stop drawing", "stop drawing please", "stop drawing now", "cancel drawing":
            break
        default:
            return false
        }
        // Use the same local interruption barrier as Escape without stopping the mic.
        pauseForPhysicalTakeover(reason: .escapeKey)
        activeWidgets.removeAll { $0.phase == .building }
        pillSummaryTask = nil
        lastVoiceSubmit = nil
        pendingVoiceContinuation = nil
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
        if !preserveVoiceContinuationState {
            lastVoiceSubmit = nil
            pendingVoiceContinuation = nil
            continuationFlushTask = nil
        }
        // Over the spend limit nothing is sent; the text stays for when the limit is raised.
        if budget?.allowsMore == false {
            unsentText = raw
            // Left where it was typed. Spoken words go there too, unless something else is.
            if text != nil, promptText.isEmpty { promptText = raw }
            issue = LiveIssue(.limitReached)
            taskLabel = "Spending limit reached"
            return refreshUIState()
        }
        promptText = ""
        // Clear committed speech right away so the pill never reverts to a previous turn's transcription.
        if !isUserSpeaking {
            liveTranscript = ""
        }
        if issue?.kind == .navigationUnconfirmed { clearBriefIssue() }
        startVoiceReviewCount(spoken: preserveVoiceContinuationState)
        let busy = (modelAdapter as? LiveModelLifecycle)?.isBusy == true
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
        if let obs = steeringObservation {
            let adapter = modelAdapter
            let rev = coordinator.steeringRevision, dispGen = coordinator.displayGeneration, ns = coordinator.connectionNamespace
            // Register the correction before releasing the wait's output. Never wake a later delay.
            let delay = Self.replacesPendingAction(raw) || SpokenCue.read(raw) == .correct ? requestedDelay : nil
            let held = speechHoldUntilNS
            Task {
                await adapter.submitInstruction(raw, observation: obs, frame: nil, deicticCrop: deicticCrop,
                                                steeringRevision: rev, displayGeneration: dispGen, connectionNamespace: ns)
                delay?.cancel()
                // Only now: the correction is on its way before any held action reports back.
                // A newer "wait" keeps its own hold.
                if self.speechHoldUntilNS == held { self.releaseSpeechHold() }
            }
            return refreshUIState()
        }

        cancelAllInFlightTasks()
        releaseSpeechHold()
        // A new request instead of the one waiting for a busy model.
        if outages > 0 || issue?.kind == .serviceUnavailable {
            reconnectTask?.cancel()
            reconnectTask = nil
            resumeTaskText = nil
            issue = nil
        }
        activeWidgets.removeAll { $0.phase == .building && $0.ownerID == nil }
        stoppedByUser = false
        haltState = .active
        shownDisplayID = nil
        lastProblem = nil
        takeoverResumeTask?.cancel()
        unsentText = nil
        if timeline.finalTranscriptNS == nil { timeline = TurnTimeline(); timeline.mode = "typed" }
        timeline.submitNS = LiveClock.monotonicNanoseconds()
        let steerRev = coordinator.steer(instruction: raw).steeringRevision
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

        let live = isLive
        let epoch = coordinator.stateEpoch
        if let quit {
            // The process is already bound. A reconnect must never replay this as a model request.
            taskText = nil
            resumeTaskText = nil
            preloadTask?.cancel()
            preloadRefreshTask?.cancel()
            preloadTask = nil
            preloadRefreshTask = nil
            preloadedScreen = nil
            preloadChecked = false
            localQuitTask = Task { [weak self] in await self?.requestQuit(quit, epoch: epoch, revision: steerRev) }
            return
        }
        trackTask { [weak self] in
            guard let self else { return }
            let obs: Observation
            let frame: CapturedFrame?
            if live {
                do {
                    if let pre = await self.takePreloadedScreen() {
                        (obs, frame) = pre
                    } else {
                        (obs, frame) = try await self.observeScreen()
                    }
                } catch {
                    guard !self.stoppedByUser else { return }
                    self.handleCaptureFailure()
                    return self.refreshUIState()
                }
            } else {
                obs = self.publishFreshFixtureObservation()
                frame = self.capturePipeline.mailbox.peekLatest()
            }
            guard self.isCurrent(epoch), self.coordinator.steeringRevision == steerRev else { return }
            self.refreshUIState()
            if let instant {
                let update = instant.update(for: obs, revision: steerRev, namespace: self.coordinator.connectionNamespace,
                                            generation: self.coordinator.displayGeneration)
                self.timeline.firstToolCallNS = LiveClock.monotonicNanoseconds()
                self.instantCallID = update.commandID
                self.handleIncomingUpdate(update, origin: .instant)
                return
            }
            if live { self.awaitAnswer() }
            await self.modelAdapter.submitInstruction(
                raw, observation: obs, frame: frame, deicticCrop: deicticCrop,
                steeringRevision: steerRev, displayGeneration: self.coordinator.displayGeneration,
                connectionNamespace: self.coordinator.connectionNamespace
            )
        }
    }

    /// Stop button or shortcut: ends the task, stops listening, clears overlays and releases the driver.
    public func stopSession(reason: InterruptionReason = .stopButton) {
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
        lastVoiceSubmit = nil
        pendingVoiceContinuation = nil
        continuationFlushTask = nil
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
                let loc = NSEvent.mouseLocation
                let primaryH = NSScreen.screens.first?.frame.height ?? primaryDisplayHeight
                if handleConfirmClick(atCGPoint: CGPoint(x: loc.x, y: primaryH - loc.y)) { return }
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
        takeoverResumeTask?.cancel()
        takeoverResumeTask = nil
        if [.stopButton, .stopShortcut, .escapeKey].contains(reason) {
            keyboardTarget = nil
            openedApp = nil
            keysFollowFocus = false
            focusBeforeChord = nil
            resetRecovery()
            withdrawSpeech()
            if case .reconnecting? = issue?.kind { issue = nil }
        }
        stoppedByUser = true
        haltState = state
        gotAnswer()
        wordsForCard = nil
        cardReading = nil
        releaseSpeechHold()
        // Disarm the overlay and its Tab listener synchronously, before removing the card.
        if let activeConfirm { overlayEngine.resolveConfirm(id: activeConfirm.id, approved: false) }
        activeConfirm = nil
        cancelAllInFlightTasks()
        stopAllHelpers()
        modelAdapter.silenceImmediately()
        _ = coordinator.physicalTakeover(reason: reason)
        isSessionRunning = false
        pendingReview = nil
        drawQueue.removeAll()
        actionTail = nil

        let adapter = modelAdapter
        let driver = activeDriver
        let rev = coordinator.steeringRevision
        let leaseIDs = isLive ? leases.values.map(\.leaseID) : [leaseID]
        leases.removeAll()
        Task {
            await adapter.cancelInFlight(steeringRevision: rev)
            for id in leaseIDs { await driver.emergencyStop(leaseID: id, reason: reason.rawValue) }
        }
    }

    /// Listening or muted: the mic session is open.
    var micIsOn: Bool { voiceState == .listening || voiceState == .muted }

    /// What is being said, or was said and is still on its way as words, no longer counts.
    func withdrawSpeech() {
        speechWithdrawnNS = LiveClock.monotonicNanoseconds()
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
            // Behind the last audio, which is on the main queue already.
            if isUserSpeaking { DispatchQueue.main.async { MainActor.assumeIsolated { self.handleSpeechEnd(LiveClock.monotonicNanoseconds()) } } }
            closingEar = Task { @MainActor [weak self] in
                for _ in 0..<60 where self?.wordsComing == true && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                guard !Task.isCancelled else { return }
                self?.closingEar = nil
                self?.earStopped = Task { await ear.stop() }
            }
        } else {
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

    public func handleIncomingUpdate(_ update: CommandUpdate) {
        handleIncomingUpdate(update, origin: .provider)
    }

    private func handleIncomingUpdate(_ update: CommandUpdate, origin: LiveSessionCoordinator.Origin) {
        // After Stop or takeover nothing draws, moves, acts, or goes back to Terra.
        if stoppedByUser { return }
        // Only so that no card comes up for it. `fittedToField` looks again when the key is about to go: a line before
        // this one may be opening the panel, or closing it. With a card asked for anyway, it says what the key does.
        if !update.payload.requiresReview, let chord = update.payload.hotkeyChord, LiveSessionCoordinator.guardedHotkeySummary(for: chord) != nil {
            coordinator.inFilePanel = actionsAhead > 0 || (keyboardTarget?.pid ?? frontAppPID()).flatMap { inFilePanel?($0) } == true
        }
        defer { coordinator.inFilePanel = false }
        let outcome = coordinator.ingest(update, liveObservation: coordinator.latestObservation, origin: origin)
        let reduceMotion = effectiveReduceMotion
        let callID = update.payload.toolCallID

        switch outcome {
        case .previewUpdated(let preview):
            previewedCommandIDs.insert(preview.commandID)
            renderPreviewOnOverlay(preview, isFinalized: false, reduceMotion: reduceMotion)

        case .annotationCommitted(let cmd):
            switch cmd.kind {
            case .wait:
                inOrder(cmd.commandID) { [weak self] in await self?.waitThenReply(cmd) }
            case .showWidget:
                let widgetID = commitWidget(from: cmd)
                let result = ["ok": true, "id": widgetID, "displayed": true] as [String: Any]
                let data = try? JSONSerialization.data(withJSONObject: result)
                reply(callID, data.map { String(decoding: $0, as: UTF8.self) } ?? Self.json(ok: true))
            case .spawnHelper:
                let resultJSON = handleSpawnHelperCommand(cmd)
                reply(callID, resultJSON)
            case .stopHelper:
                let targetID = cmd.payload.helperID ?? ""
                let stopped = stopHelper(idOrName: targetID)
                reply(callID, "{\"ok\":true,\"stopped\":\(stopped)}")
            case .steerHelper:
                let target = cmd.payload.helperName ?? cmd.payload.helperID ?? ""
                let direction = cmd.payload.helperTask ?? cmd.payload.text ?? ""
                let steered = steerHelper(idOrName: target, instruction: direction)
                reply(callID, "{\"ok\":\(steered),\"steered\":\(steered)}")
            default:
                // Drawing is acknowledged as soon as its arguments are in, not when the pen finishes.
                draw(cmd)
                if cmd.kind == .label, let text = cmd.labelText { speakReply(text) }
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
            if let stepLabel = PillSummarizer.localStepLabel(kind: proposal.kind, payload: proposal.payload) {
                pillSummaryTask = nil
                taskLabel = stepLabel
            }
            if let pt = proposal.targetPointCG {
                cursorActionRevision &+= 1
                _ = overlayEngine.cursorEngine.moveTo(pt, preset: preferences.cursorSpeed,
                                                      explicitSpeedPtsPerSec: proposal.payload.explicitSpeedPtsPerSec, reduceMotion: reduceMotion)
                if [.click, .doubleClick, .rightClick].contains(proposal.kind) {
                    overlayEngine.cursorEngine.emitClickRipple(at: pt, isRightClick: proposal.kind == .rightClick)
                }
            }
            showCursorGesture(for: proposal, reduceMotion: reduceMotion)
            switch proposal.kind {
            case .move: reply(proposal.toolCallID, Self.json(ok: true))
            case .confirm: executeConfirmTool(proposal)
            case .look where isLive: inOrder(proposal.toolCallID) { [weak self] in await self?.executeLook(proposal) }
            case .look: reply(proposal.toolCallID, Self.json(ok: false, error: "look needs the live driver"))
            case .openApp where isLive: inOrder(proposal.toolCallID) { [weak self] in await self?.executeOpenApp(proposal) }
            case .placeWindow where isLive: inOrder(proposal.toolCallID) { [weak self] in await self?.executePlaceWindow(proposal) }
            case .openApp: reply(proposal.toolCallID, Self.json(ok: false, error: "open needs the live driver"))
            default: execute(proposal)
            }

        case .reviewRequired(let review):
            pendingReview = review
            taskLabel = "Waiting for you"
            let epoch = coordinator.stateEpoch
            let bounds = review.sourceObservation.windowBoundsCG
            let target = review.kind == .hotkey ? nil : coordinator.pendingReviewTargetPointCG
            let anchorCG = target ?? CGPoint(x: bounds.midX, y: bounds.midY)
            trackTask { [weak self] in
                guard let self, self.isCurrent(epoch), self.coordinator.pendingReview == review else { return }
                if let target { await self.noteReviewedControl(review, at: target) }
                if review.kind == .menuCommand { await self.noteReviewedMenu(review) }
                guard self.isCurrent(epoch), self.coordinator.pendingReview == review else { return }
                let outcome = await self.awaitOverlayConfirm(id: review.commandID, anchorCG: anchorCG, label: review.summary,
                                                             durationMS: self.defaultConfirmDurationMS, startEpoch: epoch,
                                                             hasTarget: target != nil, usesComposerCard: true)
                // Skip if it was already resolved by hand.
                guard self.coordinator.pendingReview == review else { return }
                if outcome == .approved {
                    self.executeApprovedReview(review)
                } else {
                    self.denyPendingReview(outcome: outcome, expected: review)
                }
            }

        case .reviewCancelled:
            let didCancel = cancelConfirm()
            pendingReview = nil
            taskLabel = "Confirmation cancelled"
            reply(callID, "{\"cancelled\":\(didCancel),\"ok\":true}")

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
                trackTask { [weak self] in await self?.replyWithScreen(receipt, callID: callID, epoch: epoch) }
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

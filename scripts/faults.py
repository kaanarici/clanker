#!/usr/bin/env python3
"""Plants one fault at a time in the source and proves the named tests notice.

  scripts/faults.py            every fault (about 20 s each)
  scripts/faults.py update     only faults whose name contains "update"
  scripts/faults.py --changed v0.1.5 --shard 1/3    only faults in files changed since then, one third of them
  scripts/faults.py --stale                         only looks for faults whose code has moved on; plants nothing

A fault that survives means a test has gone soft. Each file is put back afterwards; it won't start on uncommitted source.
"""
import argparse, os, re, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORE, UI = "Sources/ClankerCore/", "Sources/ClankerUI/"
# name, file, the code, the fault, the tests that must fail
FAULTS = [
    ("tests reach the real settings", CORE + "Storage/UserFiles.swift", 'if NSClassFromString("XCTestCase") != nil { return scratch }', "", "ProductionTests/testTestsCannot"),
    ("update signature unchecked", CORE + "Storage/Updater.swift", 'do { try run("/usr/bin/codesign"', 'do { if false { try run("/usr/bin/codesign"', "UpdaterTests"),
    ("update checksum unchecked", CORE + "Storage/Updater.swift", "        try verify(zip, checksumFile:", "        if false { try verify(zip, checksumFile:", "UpdaterTests"),
    ("approval follows a refusal", CORE + "Session/LiveCompanionController+LiveAction.swift", "guard !receipt.ok, !action.reviewed, isCurrent(action.epoch) else", "guard !receipt.ok, isCurrent(action.epoch) else", "ReviewedDeliveryTests"),
    ("query token not scrubbed", CORE + "Storage/APIKeyStore.swift", "|key|token|access_token)=", "|keyy)=", "MultiProviderAndSafetyTests"),
    ("unknown auth scheme not scrubbed", CORE + "Storage/APIKeyStore.swift", "(authorization\\s*", "(authorizationn\\s*", "MultiProviderAndSafetyTests"),
    ("key in the log", CORE + "Session/LiveCompanionController+Wiring.swift", 'log("model: \\(config.provider.rawValue)/\\(config.modelID)")', 'log("model: \\(config.provider.rawValue)/\\(config.modelID) \\(key ?? "")")', "LiveHelperAndPrivacyTests/testTheLog,ProductionTests"),
    ("typed text in the log", CORE + "Session/LiveCompanionController+LiveAction.swift", 'receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))', 'receipt.refusalCode ?? (proposal.payload.text ?? ""), proposal.payload.text?.count ?? 0))', "LiveHelperAndPrivacyTests/testTheLog"),
    ("widget may reach the network", CORE + "Drawing/WidgetHTMLShell.swift", "default-src 'none';", "default-src 'none'; connect-src *;", "GlassToolsAndWidgetsTests"),
    ("widget keeps embeds", CORE + "Drawing/WidgetHTMLShell.swift", "<embed\\b", "<embedd\\b", "GlassToolsAndWidgetsTests"),
    ("server reply echoed with the key", UI + "Setup/APIKeyValidator.swift", "Try again shortly.\"", "Try again shortly. \\(String(decoding: data, as: UTF8.self))\"", "DesignTests"),
    ("refused key looks connected", UI + "Setup/KeySetup.swift", "replacing = keyRefused", "replacing = false", "ProviderSetupTests/testARefusedKey"),
    ("onboarding keeps an empty strip", UI + "Setup/Onboarding.swift", "        host.safeAreaRegions = []\n", "", "ProviderSetupTests/testTheOnboardingWindow"),
    ("key window keeps empty space", UI + "Setup/SetupControls.swift", "host.sizingOptions = .preferredContentSize", "host.sizingOptions = []", "ProviderSetupTests/testTheKeyWindow"),
    ("sideways window move unseen", CORE + "Driver/ComputahBridge.swift", "            mix(&h, Double(r.bounds.origin.x).bitPattern)\n", "", "CaptureAndWindowCacheTests"),
    ("torn window list cached", CORE + "Driver/ComputahBridge.swift", ", fpAfter == fpBefore {", " , fpAfter == fpAfter {", "CaptureAndWindowCacheTests"),
    ("windows stale after an action", CORE + "Driver/ComputahBridge.swift", "defer { invalidateWindowListCache() }\n        return try await call(prefix: \"act\")", "return try await call(prefix: \"act\")", "CaptureAndWindowCacheTests"),
    ("practice window restored unseen", CORE + "Screen/ScreenCapturePipeline.swift", "previousExcluded.symmetricDifference(newExcluded)", "newExcluded.subtracting(previousExcluded)", "CaptureAndWindowCacheTests"),
    ("a longer menu title is not found", CORE + "Actions/AppLaunch+Surfacing.swift", "if t == pref || pref.contains(t) || t.contains(pref) { return true }", "", "NavigationTests"),
    ("a conditional yes approves", CORE + "Voice/SpokenAnswer.swift", "reading == .yes && (said", "false && (said", "SpokenAnswerTests"),
    ("an old yes approves a new card", CORE + "Voice/SpokenAnswer.swift", "if let card, sawCard { settle(card.id, approved: true) }", "if let card { settle(card.id, approved: true) }", "SpokenAnswerTests"),
    ("an answer is acted on mid-sentence", CORE + "Voice/SpokenAnswer.swift", "{ said = earlier.said.joined(with: utterance) }", "{ _ = earlier }", "SpokenAnswerTests"),
    ("a look before the hover menu opens", CORE + "Session/LiveCompanionController+Outcome.swift", "hover ? Self.hoverMS : web", "web", "LiveOutcomeTests/testAHover"),
    ("a wait ignores a loading page", CORE + "Session/LiveCompanionController+Actions.swift", "{ read?()?.busy != true }", "{ true }", "LiveOutcomeTests/testAWaitEnds"),
    ("Tab approves mid-typing", UI + "Composer/PhysicalInputMonitor.swift", "setActive(cardWaits && left <= .zero)", "setActive(cardWaits)", "TabWhileTypingTests"),
    ("words taken back still act", CORE + "Session/LiveCompanionController+Turns.swift", "guard utterance.speechOnsetNS >= speechWithdrawnNS else {", "guard true else {", "EverySentenceCountsTests/testWords"),
    ("a detail can kill the task", CORE + "Session/LiveCompanionController+Turns.swift", "lastVoiceSubmit = modelIsBusy ? nil :", "lastVoiceSubmit = false ? nil :", "EverySentenceCountsTests/testSpeaking"),
    ("first words beat the connection", CORE + "Session/LiveCompanionController+Turns.swift", "audioLine.add { [weak self] in\n            await stopped?.value", "Task { [weak self] in\n            await stopped?.value", "EverySentenceCountsTests/testTheFirst"),
    ("a quiet room counts as a dead microphone", CORE + "Voice/AudioVoicePipeline.swift", "self?.lock.withLock { self?.lastDeliveryNS = LiveClock.monotonicNanoseconds() }", "", "EverySentenceCountsTests/testAMicrophoneThat"),
    ("a new headset is not heard", CORE + "Voice/AudioVoicePipeline.swift", "mic.onConfigurationChange = { [weak self, weak mic] in mic.map { self?.restart($0, attempt: 0) } }", "", "EverySentenceCountsTests/testAHeadset"),
    ("connected before all is said again", CORE + "Voice/GPTLiveTranscribeClient.swift", "while let next = lock.withLock({ nextUnsaidLocked(&turn, &piece) }) { try await send(next) }", "lock.withLock { isConnected = true }", "EverySentenceCountsTests/testTalking"),
    ("Send pressed on another desktop", CORE + "Session/LiveCompanionController+Actions.swift", "if let name = control.needsYes(picking: payload.option) { throw Self.needsReview(name) }", "_ = control", "LiveApprovalTests/testSendOnAnother"),
    ("a script line vanishes", CORE + "Models/ToolCallStream.swift", "                call.stopped = true\n", "                continue\n", "LiveScriptTests/testALineThatIsNoAction"),
    ("a line waits for the whole reply", CORE + "Models/ToolCallStream.swift", "if b.finished || !all && !later.isEmpty { return later }", "if b.finished { return later }", "LiveScriptTests/testTheSecondLine"),
    ("refused words are dropped", CORE + "Models/OpenAIResponsesWebSocketAdapter+ServerEvents.swift", "                sayAgain(words)\n", "", "LiveRecoveryTests/testWordsARunning"),
    ("a busy model ends the task", CORE + "Session/LiveCompanionController+Recovery.swift", "resumeTaskText != nil, outages < 2 {", "resumeTaskText != nil, outages < 0 {", "LiveRecoveryTests/testABusyModel"),
    ("a helper types where the person does", CORE + "Session/LiveCompanionController+Actions.swift", ": windows.first { $0.windowID == window?.windowID }", ": focusedWindow(in: windows)", "LiveHelperAndPrivacyTests/testAHelperSees"),
    ("silence is paid for", CORE + "Voice/GPTLiveTranscribeClient.swift", "            if quietMS >= quietAfterMS {\n", "            if quietMS < 0 {\n", "LiveHelperAndPrivacyTests/testEverythingThatCosts"),
    ("a follow-up has nowhere to go", UI + "Composer/ComposerDockView.swift", "guard hasKeyboard, isOpen, !editorMounted", "guard false, isOpen, !editorMounted", "ComposerKeyboardTests/testTypingGoesOn"),
    ("the keyboard comes back to no field", UI + "Composer/ComposerDockView.swift", "if note.object as? NSWindow === host.window { takeNextWords() }", "_ = note", "ComposerKeyboardTests/testTypingWorksAgain"),
    ("the field lets go with nothing running", UI + "Composer/ComposerDockView.swift", "if controller.isSessionRunning { fieldFocused = false } else { keepForNextWords() }", "fieldFocused = false", "ComposerKeyboardTests/testTypingGoesOnAfterAQuickTask,ComposerKeyboardTests/testTypingGoesOnAfterATask"),
    ("the driver's pipe closes under its reader", CORE + "Driver/ComputahBridge.swift", "        if let proc, proc.isRunning { proc.terminate() }", "        try? (proc?.standardOutput as? Pipe)?.fileHandleForReading.close()\n        if let proc, proc.isRunning { proc.terminate() }", "DriverConnectionTests"),
    ("scrolling a page folds the composer", UI + "Composer/ComposerPanel.swift", ".contains(location), flight.catches(at) else", ".contains(location) else", "ComposerKeyboardTests/testOnlyTheComposer"),
    ("Esc dead until relaunch", UI + "Composer/PhysicalInputMonitor.swift", "        permissionWatch = controller.$permissions.sink { [weak self] _ in MainActor.assumeIsolated { self?.watchOtherApps() } }\n", "", "ComposerKeyboardTests/testEscWorks"),
    ("Allow is clicked for the person", CORE + "Session/LiveCompanionController+LiveAction.swift", "if let prompt = refusalOverPrompt(at: action.points) {", "if false, let prompt = refusalOverPrompt(at: action.points) {", "LiveApprovalTests/testAPermissionPrompt"),
    ("copy and paste refused", CORE + "Driver/ComputahBridge.swift", " || code == \"blocked_key_chord\" && reason.contains(\"clipboard\")", "", "LiveKeyboardTests/testCopying"),
    ("a line break sends half a message", CORE + "Session/LiveCompanionController+LiveAction.swift", "payload.softLineBreaks = hasLineBreaks", "payload.softLineBreaks = false", "LiveKeyboardTests/testLineBreaks"),
    ("a nod becomes an instruction", CORE + "Session/LiveCompanionController+LiveSteering.swift", "case .none where speechHoldUntilNS == nil && SpokenCue.isNod(words):", "case .none where false:", "LiveSteeringTests"),
    ("a dead microphone goes unnoticed", CORE + "Voice/AudioVoicePipeline.swift", "        watch(mic, deaths: 0)\n        if playCue", "        if playCue", "EverySentenceCountsTests/testAMicrophone"),
    ("a row that took its place is clicked", CORE + "Session/LiveCompanionController+Actions.swift", "return !now.isSame(as: before.control)", "return false", "LiveScriptTests/testAHighlight"),
    ("a number box keeps its old digit", CORE + "Actions/ControlUnderPoint.swift", ", \"AXIncrementor\"]\n", "]\n", "LiveKeyboardTests/testFillingAField"),
    ("a menu closes or deletes unasked", CORE + "Actions/MenuCommand.swift", "if !reviewed, asksFirst(next.name, shortcut: shortcut(next.item)) { return .needsReview(next.name) }", "", "LiveMenuTests/testAMenuPath"),
    ("Quit in another language is pressed", CORE + "Actions/MenuCommand.swift", "        if let shortcut, LiveSessionCoordinator.guardedHotkeySummary(for: shortcut) != nil { return true }\n", "", "LiveMenuTests/testAMenuPath"),
    ("a menu command reaches another app", CORE + "Actions/MenuCommand.swift", "keyboardTarget?.pid ?? openedApp ?? frontAppPID()", "focusedWindow(in: windows)?.pid", "LiveMenuTests/testMenuCommands"),
    ("half a message is sent", CORE + "Driver/ComputahBridge.swift", "done.ok, !done.readBackDiffers {", "done.ok {", "LiveKeyboardTests/testReturnIsNotPressed"),
    ("a click lands in the app just opened", CORE + "Actions/Navigation.swift", "coveredFrameID = proposal.sourceObservation.frameID", "_ = proposal", "LivePointerTests/testAClickPlanned"),
    ("a helper sends without asking", CORE + "Session/LiveCompanionController+Actions.swift", "try await fittedToField(proposal.payload.mapped(to: action.points), of: proposal, in: target, at: action.anchor)", "proposal.payload.mapped(to: action.points)", "LiveHelperAndPrivacyTests/testAHelperSees"),
    ("the microphone stays on after it was turned off", CORE + "Voice/AudioVoicePipeline.swift", "        if lock.withLock({ source !== mic }) { mic.stop() }\n", "", "EverySentenceCountsTests/testAMicrophoneTurned"),
    ("typed keys in the log", CORE + "Session/LiveCompanionController+LiveAction.swift", "guard run.count == 1, let", "guard let", "LiveHelperAndPrivacyTests/testTheLog"),
    ("menus open password managers", CORE + "Actions/MenuCommand.swift", "        guard let apps = try? await client.listApps(), apps.contains(where: { $0.pid == app }) else { return nil }\n", "", "LiveMenuTests/testMenuCommands"),
    ("a menu command runs after Stop", CORE + "Actions/MenuCommand.swift", "{ self?.isCurrent(epoch) == true }", "{ self != nil }", "LiveMenuTests/testAMenuCommandEnds"),
    ("Tab and Return press Send", CORE + "Session/LiveCompanionController+LiveAction.swift", "throw Self.keyNeedsReview(\"press “\\(name.prefix(40))”\", typed: isText) }", "_ = name }", "LiveApprovalTests/testAKeyThat"),
    ("words go to the person's window", CORE + "Actions/Navigation.swift", "            openedApp = pid\n            keysFollowFocus = false\n", "            openedApp = pid\n            keysFollowFocus = true\n", "LiveKeyboardTests/testNothingIsTyped"),
    ("Option quits without asking", CORE + "Session/SessionCoordinator.swift", 'case "q" where !mods.contains("ctrl"):', 'case "q" where mods == ["cmd"]:', "MultiProviderAndSafetyTests"),
    ("the first half of a run goes unchecked", CORE + "Session/LiveCompanionController+LiveAction.swift", "let part = try await fitted(action, to: target, points: points, steps: steps, at: n)", "var part = action.proposal.payload; part.hotkeyChord = steps[n]", "LiveApprovalTests/testAKeyThat"),
    ("Delete clears a list unasked", CORE + "Session/LiveCompanionController+LiveAction.swift", "if deletes, now.hasSelectedRows {", "if false, now.hasSelectedRows {", "LiveApprovalTests/testAKeyThat"),
    ("a new task acts in the last one's app", CORE + "Session/LiveCompanionController+Turns.swift", "        if !isSessionRunning { leaveWorkBehind() }\n", "", "LivePointerTests/testANewTask"),
    ("a yes closes another app's window", CORE + "Actions/MenuCommand.swift", "await !isStillWhatWasApproved(target, proposal) {", "false, await !isStillWhatWasApproved(target, proposal) {", "LiveMenuTests/testAYesToAMenu"),
    ("a video keeps a yes from counting", CORE + "Session/LiveCompanionController+Observation.swift", "return last.map { before.moved(to: $0, onlyIn: moving, inside: window, on: display) } == true", "return false", "LiveMenuTests/testAYesToAMenu"),
    ("a changed document still counts as approved", CORE + "Session/LiveCompanionController+Observation.swift", "return last.map { before.moved(to: $0, onlyIn: moving, inside: window, on: display) } == true", "return true", "LiveMenuTests/testAYesToAMenu"),
    ("an open menu's Delete is pressed unasked", CORE + "Actions/OpenMenuItem.swift", "} else if MenuCommand.asksFirst(item.name, shortcut: item.shortcut) {", "} else if false, MenuCommand.asksFirst(item.name, shortcut: item.shortcut) {", "LiveMenuTests/testAnItemOfAnOpenMenu"),
    ("the key that says yes stands in the way", CORE + "Driver/ComputahBridge.swift", "== \"user_active\" && ContinuousClock.now < giveUp {", "== \"nobody\" && ContinuousClock.now < giveUp {", "LiveApprovalTests/testTheKeyThatSaysYes"),
    ("a yes presses another item", CORE + "Actions/OpenMenuItem.swift", ", asked.name == item.name else {", " else {", "LiveMenuTests/testAnItemOfAnOpenMenu"),
    ("another app's menu is used", CORE + "Actions/OpenMenuItem.swift", "guard let target, item.pid == target.pid, !item.isInAppleMenu else {", "guard let target, !item.isInAppleMenu else {", "LiveMenuTests/testAnItemOfAnOpenMenu"),
    ("a file is overwritten unasked", CORE + "Actions/ControlUnderPoint.swift", "        if overwrites { return name }\n", "", "LiveApprovalTests/testReplacingAFile"),
    ("Send goes to the mail behind a closed panel", CORE + "Session/LiveCompanionController+LiveAction.swift", "if !isText, !reviewed, LiveSessionCoordinator.guardedHotkeySummary(", "if false, !isText, !reviewed, LiveSessionCoordinator.guardedHotkeySummary(", "LiveApprovalTests/testTheDesktopShortcutIsJudged"),
    ("Restart is picked from the Apple menu", CORE + "Actions/OpenMenuItem.swift", ", !item.isInAppleMenu else {", " else {", "LiveMenuTests/testAnItemOfAnOpenMenu"),
    ("Replace on another desktop goes unasked", CORE + "Session/LiveCompanionController+Actions.swift", 'control.role == "AXButton" && ControlUnderPoint.saysReplace(el.label)', "false", "LiveApprovalTests/testSendOnAnother"),
    ("a run closes the panel and then sends", CORE + "Session/LiveCompanionController+LiveAction.swift", "                || LiveSessionCoordinator.guardedHotkeySummary(for: chord) != nil\n", "", "LiveApprovalTests/testTheDesktopShortcutIsJudged"),
    ("a card doesn't say that it sends", CORE + "Session/LiveCompanionController+Turns.swift", "if !update.payload.requiresReview, let chord", "if let chord", "LiveApprovalTests/testACardForTheSend"),
    ("Send by shortcut goes unasked", CORE + "Session/SessionCoordinator.swift", 'mods == ["cmd", "shift"] && !inFilePanel:', 'mods == ["cmd", "shift"] && false:', "LiveApprovalTests/testTheDesktopShortcutOfASavePanel"),
    ("an app without a process number can't be opened", CORE + "Actions/RunningApp.swift", "number > 0 ? UInt32(number) : find()", "number > 0 ? UInt32(number) : nil", "RunningAppTests"),
    ("a path is typed before its box is there", CORE + "Session/LiveCompanionController+LiveAction.swift", "            await waitForPanel(after: before, pid: pid, epoch: action.epoch)\n", "            _ = (before, pid)\n", "LiveKeyboardTests/testWhatIsTypedAfter"),
    ("Return sends unasked", CORE + "Session/LiveCompanionController+LiveAction.swift", "if returnKey != nil, !reviewed, isText", "if false, returnKey != nil, !reviewed, isText", "LiveApprovalTests/testReturnThatWouldSend"),
    ("a failed ending looks like success", CORE + "Session/LiveCompanionController+Turns.swift", "        if let lastProblem { showBriefly(", "        if false, let lastProblem { showBriefly(", "LiveOutcomeTests/testATaskThatEnds"),
    ("dead spot under a see-through window", CORE + "Session/LiveCompanionController+Observation.swift", "[document.pid, Self.ownPID].contains(systemFocusedPID?())", "document.pid == systemFocusedPID?()", "FloatingInputTests"),
    ("approval card leaves early", CORE + "Session/LiveCompanionController.swift", "defaultConfirmDurationMS: Int = 30_000", "defaultConfirmDurationMS: Int = 5_000", "ReviewReadingTimeTests/testACard"),
    ("quit ignores an open review", CORE + "Actions/NamedAppQuit.swift", "              coordinator.allowsNamedAppQuit,\n", "", "NamedAppQuitTests"),
    ("takeover keeps the lease", CORE + "Session/LiveCompanionController+Turns.swift", "for id in leaseIDs {", "for id in leaseIDs where reason == InterruptionReason.stopButton.rawValue {", "LiveRecoveryTests/testStopAndTakeover"),
    ("stop wipes finished drawings", CORE + "Session/LiveCompanionController+Turns.swift", "        halt(.stopped, reason: reason)\n", "        halt(.stopped, reason: reason)\n        overlayEngine.clearAllAnnotations()\n", "ComputahDriverTests/testStopButton"),
    ("never reconnects", CORE + "Session/LiveCompanionController+Recovery.swift", "await self?.attemptReconnect()", "_ = self", "LiveRecoveryTests/testADroppedSocket"),
    ("keeps looking at a lost display", CORE + "Session/LiveCompanionController+Wiring.swift", "this.shownDisplayID = nil", "_ = this", "LiveRecoveryTests/testLosingTheShownDisplay"),
    ("audio sent out of order", CORE + "Session/LiveCompanionController+Wiring.swift", "this.audioLine.add { await ear.appendAudioChunk(chunk, speechOnset: speechOnset) }", "Task { await ear.appendAudioChunk(chunk, speechOnset: speechOnset) }", "HeardInOrderTests/testBursts"),
    ("turn ends before its last words", CORE + "Session/LiveCompanionController+Preload.swift", "audioLine.add { await active.commitTurn(endedAtMonotonicNS: endNS) }", "Task { await active.commitTurn(endedAtMonotonicNS: endNS) }", "HeardInOrderTests/testBursts"),
    ("dropped voice connection stays dropped", CORE + "Voice/GPTLiveTranscribeClient.swift", "guard await self.reopen(url, headers) else { return }", "return", "HeardInOrderTests/testASentence"),
    ("rewritten words sent as the task", CORE + "Session/LiveCompanionController+Turns.swift", "        submitOrSteerPrompt(words, deicticCrop", "        submitOrSteerPrompt(spokenText, deicticCrop", "HeardInOrderTests,VoiceLatencyTests"),
    ("slow connection not mentioned", CORE + "Session/LiveCompanionController+Recovery.swift", "this.issue == nil { this.issue = LiveIssue(.slowConnection) }", "this.issue == nil { _ = this }", "LiveRecoveryTests/testASlowReply"),
    ("speech before onset lost", CORE + "Voice/GPTLiveTranscribeClient.swift", "                let batch = preroll + [chunk]\n                preroll.removeAll()\n                appendPrerollLocked", "                let batch = [chunk]\n                preroll.removeAll()\n                appendPrerollLocked", "VoiceEndpointAndMigrationTests/testGPTLive"),
    ("correction doesn't hold work", CORE + "Session/LiveCompanionController+LiveSteering.swift", "        guard speechHoldUntilNS != nil else { return }\n", "        return\n", "LiveSteeringTests"),
    ("hidden cursor flies home early", UI + "Orb/CursorHome.swift", "stopped ? timing.stopGrace : timing.grace", "timing.stopGrace", "CursorRetirementTimelineTests"),
    ("orb lands on the padded tile", UI + "Orb/DockGeometry.swift", "min(tile.width, tile.height) - 4)", "min(tile.width, tile.height))", "DockFlightTests"),
    ("glyph shows through the landing orb", UI + "Orb/DockIcon.swift", "var alpha = min(1, max(0, radius - d + 0.5))", "var alpha = 0.0", "DockLandingTests"),
    ("the orb jumps to the bar", UI + "Orb/OrbFlight.swift", "ramp(p, 0.34, 0.96)", "(p < 0.6 ? 0 : 1)", "VoiceOnlyOrbTests"),
    ("orb goes still", UI + "Orb/OrbMetal.swift", "float t = phase * 2.0;", "float t = phase * 0.1;", "VoiceOnlyOrbTests/testTheOrbsColour"),
    ("the whole window catches clicks", UI + "Composer/ComposerPanel.swift", "flight.progress > 0.9 && flight.catches(at))", "flight.progress > 0.9)", "PillWindowTests/testOnlyWhatIsDrawn"),
    ("the bar loses its ends", UI + "Composer/ComposerPanel.swift", "$0.insetBy(dx: -3, dy: -3).contains(point)", "$0.insetBy(dx: $0.width * 0.3, dy: 0).contains(point)", "PillWindowTests/testOnlyWhatIsDrawn"),
    ("the Dock hears before the orb is drawn", UI + "Composer/ComposerPanel.swift", "        leavingTicks = 0\n        flying = true\n", "        leavingTicks = 0\n        flying = true\n        DockIcon.set(emptyState)\n", "PillWindowTests/testTheDock"),
    ("cover lifts from a starved Dock", UI + "Orb/OrbFlight.swift", " && answers - answered >= Self.answersNeeded", "", "PillWindowTests/testTheCover"),
    ("close button rides to the Dock", UI + "Composer/ComposerPanel.swift", "self.isOpen && self.flight.progress > 0.9 && ", "", "PillWindowTests/testTheCloseButton"),
    ("no orb when drawing fails", UI + "Orb/Orb.swift", "if !drawn { core(phase: phase)", "if !drawn { core(phase: phase).hidden()", "PillWindowTests/testThereIsAlwaysAnOrb"),
    ("silence redraws the pill", CORE + "Session/LiveCompanionController+Wiring.swift", "|| !quiet && now", "|| now", "PillWindowTests/testSilence"),
    ("a script waits for the whole reply", CORE + "Models/OpenAIResponsesWebSocketAdapter+ServerEvents.swift", "stream.newLines(itemID: itemID, delta: delta).flatMap(runLineLocked) + ", "", "LiveScriptTests/testAScriptRuns"),
    ("pixels taken for fractions", CORE + "Models/OpenAIResponsesWebSocketAdapter.swift", "stream.pixels = self.scripted", "stream.pixels = false", "LiveScriptTests/testAScriptRuns"),
    ("a script clicks where a button was", CORE + "Session/LiveCompanionController+Actions.swift", "guard !seen.matches(grid, around: spot) else { return false }", "return false", "LiveScriptTests/testALaterClick"),
    ("Return on text that never landed", CORE + "Session/LiveCompanionController+LiveAction.swift", "let lookFirst = missed || action.opensMenu", "let lookFirst = action.opensMenu", "LiveKeyboardTests/testNothingFollows"),
    ("near misses hit nothing", CORE + "Actions/ControlUnderPoint.swift", "guard near.count == 1,", "guard near.count == 9,", "LivePointerTests/testAClickJust"),
    ("Send pressed without asking", CORE + "Session/LiveCompanionController+LiveAction.swift", "if !action.reviewed, let name = pressed?.needsYes(", "if false, let name = pressed?.needsYes(", "LiveApprovalTests/testAButtonThatSends"),
    ("a helper window takes the typing", CORE + "Session/LiveCompanionController+Observation.swift", "passedOver.windows.contains(id)", "false", "LiveKeyboardTests/testAHelperWindow"),
    ("typing adds to the old name", CORE + "Actions/ControlUnderPoint.swift", "Self.oneLine.contains(role) && !value.isEmpty", "false", "LiveKeyboardTests/testFillingAField"),
    ("approval outlives a changed form", CORE + "Session/LiveCompanionController+Observation.swift", "let sameForm = Self.form(snapshot) == seen.form", "let sameForm = true", "LiveApprovalTests/testAnApprovedClickSurvives"),
    ("an advert cancels an approval", CORE + "Session/LiveCompanionController+Observation.swift", "changed < 0.35", "changed < 0", "LiveApprovalTests/testAnApprovedClickSurvives"),
    ("a dropdown is opened, not chosen from", CORE + "Driver/ComputahNDJSONWire.swift", '["action": "choose_option"', '["action": "click"', "LivePointerTests/testADropdown"),
    ("answering a question loses the document", CORE + "Session/LiveCompanionController+Observation.swift", "{ kt = windowBefore }", "{}", "LiveKeyboardTests/testAfterAnswering"),
    ("the browser's first guess is believed", CORE + "Actions/ControlUnderPoint.swift", "guard seen?.answersLate == true", "guard false", "LiveApprovalTests/testASendButton"),
    ("a stuck capture holds the task", CORE + "Screen/ScreenCapturePipeline.swift", "            answer.give(.failure(NSError(", "            _ = answer; _ = (Result<T, Error>.failure(NSError(", "CaptureAndWindowCacheTests/testAStuckCapture"),
    ("a lost request waits forever", CORE + "Session/LiveCompanionController+Recovery.swift", "after(lostReplyMS) { $0.handleLostReply() }", "after(lostReplyMS) { _ = $0 }", "LiveRecoveryTests/testARequestNobody"),
    ("a blinking cursor costs a second yes", CORE + "Session/LiveCompanionController+Observation.swift", "before.matches(again, inside: window, on: display) { return true }", "before.matches(again, inside: window, on: display) { return false }", "ReviewedTargetTests"),
    ("a changed letter is waved through", CORE + "Session/LiveCompanionController+Observation.swift", "if let again = LumaGrid(jpeg: shot.jpegData), before.matches(again, inside: window, on: display) { return true }", "_ = shot; return true", "ReviewedTargetTests"),
    ("low voices unheard", CORE + "Voice/VoiceActivityMeter.swift", "minOnsetMS) * 0.4)", "minOnsetMS) * 4)", "VoiceEndpointAndMigrationTests"),
    ("voice gives up when the network is away", CORE + "Voice/GPTLiveTranscribeClient.swift", "while lock.withLock({ wanted }), !Task.isCancelled, transport", "while attempt < 8, lock.withLock({ wanted }), !Task.isCancelled, transport", "HeardInOrderTests/testVoiceComesBack"),
    ("old words act when the network returns", CORE + "Voice/GPTLiveTranscribeClient.swift", "if attempt >= 8 { lock", "if attempt >= 8_000 { lock", "HeardInOrderTests/testVoiceComesBack"),
    ("voice turned off leaves a connection open", CORE + "Voice/GPTLiveTranscribeClient.swift", "        if !connected { transport.close() }\n", "", "HeardInOrderTests/testTurningVoiceOff"),
    ("the wake word gives up on a busy microphone", CORE + "Voice/WakeWordEngine.swift", "guard attempt < Self.retryDelays.count else", "guard false else", "WakeWordEngineTests/testAMicrophone"),
    ("a reply cut short looks finished", CORE + "Models/HTTPStreamingModelAdapter+StreamParsers.swift", '== "max_tokens" { truncated = true }', '== "max_tokens" { truncated = false }', "MultiProviderAndSafetyTests/testAReplyCutShort"),
    ("a stopped reply is free", CORE + "Models/HTTPStreamingModelAdapter+StreamParsers.swift", "defer { if !reachedEnd { unfinished() } }", "defer { _ = reachedEnd }", "MultiProviderAndSafetyTests/testAStoppedReply"),
    ("one unreadable setting resets the rest", CORE + "Storage/PreferencesStore.swift", "decode(merged) ?? decode(readable())", "decode(merged)", "ProductionTests/testPreferences"),
    ("Stop leaves a drag running", CORE + "Drawing/CursorMotionEngine.swift", "        legs.removeAll()\n        state.holding = false\n        targetPointCG = state.positionCG", "        targetPointCG = state.positionCG", "CursorJumpTests/testStopEnds"),
    ("a finished drawing is redrawn forever", CORE + "Drawing/CursorMotionEngine.swift", "if drewSinceTick { drewSinceTick = false } else { state.velocityCG = .zero }", "", "CursorJumpTests/testThePointerRests"),
    ("a drawing made again fades away", CORE + "Drawing/OverlayStageEngine.swift", "        strokes.removeAll { $0.id == id && $0.isCancelled }", "", "CursorJumpTests/testADrawingMadeAgain"),
    ("a driver that died ends the app", CORE + "Driver/ComputahBridge.swift", "        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)\n", "", "HostileInputTests/testWriting"),
    ("infinity gets into a call", CORE + "SafeJSON.swift", "magnitude <= limit ? self : nil", "self", "HostileInputTests/testNoToolCall"),
    ("infinity is written as JSON", CORE + "SafeJSON.swift", "JSONSerialization.isValidJSONObject(value) ? try?", "true ? try?", "HostileInputTests/testNoDriverReply"),
]


def sh(*cmd):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def build():
    r = sh("swift", "build", "--build-tests")
    return r.returncode == 0, "\n".join(l for l in (r.stdout + r.stderr).splitlines() if "error:" in l)[:600]


def failing(filters):
    wanted = [f"--filter={f.replace('/', '/.*')}" for f in filters.split(",")]
    out = sh("swift", "test", "--skip-build", *wanted)
    text = out.stdout + out.stderr
    # A test that started and never passed failed, or took the whole process down with it.
    ran, passed = (re.findall(rf"Test Case '-\[\S+ (\w+)\]' {how}", text) for how in ("started", "passed"))
    return ran, [t for t in ran if t not in passed]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*")
    parser.add_argument("--changed", metavar="REF")
    parser.add_argument("--shard", default="1/1")
    parser.add_argument("--stale", action="store_true")
    args = parser.parse_args()
    if args.stale:
        gone = [f"{name}: {file}" for name, file, code, *_ in FAULTS if not (ROOT / file).exists() or (ROOT / file).read_text().count(code) != 1]
        sys.exit("error: these planted faults no longer match the code:\n" + "\n".join(gone) if gone else 0)
    chosen = [f for f in FAULTS if not args.names or any(a.lower() in f[0].lower() for a in args.names)]
    if args.changed:
        files = sh("git", "diff", "--name-only", args.changed, "HEAD").stdout.split()
        chosen = [f for f in chosen if f[1] in files]
    part, of = map(int, args.shard.split("/"))
    chosen = chosen[part - 1::of]
    if sh("git", "diff", "--quiet", "HEAD", "--", "Sources").returncode:
        sys.exit("Commit or stash the changes in Sources first.")
    survived = 0
    for name, file, code, fault, tests in chosen:
        path = ROOT / file
        original = path.read_text()
        if original.count(code) != 1:
            print(f"STALE     {name}: the code is there {original.count(code)} times in {file}")
            survived += 1
            continue
        changed = original.replace(code, fault)
        if "if false {" in fault:  # close the brace opened above, at the end of that statement's line
            at = changed.index(fault)
            end = changed.index("\n", at)
            line = changed[at:end]
            line = line.replace(" } catch", " } } catch") if " } catch" in line else line + " }"
            changed = changed[:at] + line + changed[end:]
        try:
            path.write_text(changed)
            ok, why = build()
            ran, caught = failing(tests) if ok else ([], [])
        finally:
            path.write_text(original)
        good = bool(ran and caught)
        survived += not good
        print(f"{'caught' if good else 'SURVIVED':9} {name}" + (f": {', '.join(sorted(set(caught))[:3])}" if good else f" ({len(ran)} tests ran) {why}"), flush=True)
    if not os.environ.get("CI"):  # Leaves a developer's build as their source says; GitHub's machine is thrown away.
        build()
    print(f"{len(chosen) - survived} of {len(chosen)} faults caught")
    sys.exit(bool(survived))


if __name__ == "__main__":
    main()

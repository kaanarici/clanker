#!/usr/bin/env python3
"""Plants one fault at a time in the source and proves the named tests notice.

  scripts/faults.py            every fault (about 20 s each)
  scripts/faults.py update     only faults whose name contains "update"
  scripts/faults.py --changed v0.1.5 --shard 1/3    only faults in files changed since then, one third of them
  scripts/faults.py --stale                         verifies every fault still matches uniquely (add --check-tests to verify test filters too)

A fault that survives means a test has gone soft. Each file is put back afterwards; it won't start on uncommitted source.
"""
import argparse, os, re, signal, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# name, unique source snippet, planted fault, catching test filters ("/methodPrefix" or "ClassName")
FAULTS = [
    ('tests reach the real settings', 'if NSClassFromString("XCTestCase") != nil { return scratch }', '', '/testTestsCannot'),
    ('update signature unchecked', 'do { try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) } catch { throw Failure.invalidSignature }', '_ = app', 'UpdaterTests'),
    ('update checksum unchecked', '        try verify(zip, checksumFile: String(decoding: sumData, as: UTF8.self))', '        _ = (zip, sumData)', 'UpdaterTests'),
    ('approval follows a refusal', 'guard !receipt.ok, !receipt.partialDelivery, !action.reviewed, isCurrent(action.epoch) else', 'guard !receipt.ok, !receipt.partialDelivery, isCurrent(action.epoch) else', '/testApprovalCannotFollowARefusal'),
    ('partial delivery replayed', 'guard !receipt.ok, !receipt.partialDelivery, !action.reviewed, isCurrent(action.epoch) else', 'guard !receipt.ok, !action.reviewed, isCurrent(action.epoch) else', '/testPartialDeliveryNeverReplaysAlreadyTypedTextOrPressedKeys'),
    ('query token not scrubbed', '|key|token|access_token)=', '|keyy)=', 'MultiProviderAndSafetyTests'),
    ('unknown auth scheme not scrubbed', '(authorization\\s*', '(authorizationn\\s*', 'MultiProviderAndSafetyTests'),
    ('key in the log', 'log("model: \\(config.provider.rawValue)/\\(config.modelID)")', 'log("model: \\(config.provider.rawValue)/\\(config.modelID) \\(key ?? "")")', '/testTheLog,ProductionTests'),
    ('typed text in the log', 'receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))', 'receipt.refusalCode ?? (proposal.payload.text ?? ""), proposal.payload.text?.count ?? 0))', '/testTheLog'),
    ('widget may reach the network', "default-src 'none';", "default-src 'none'; connect-src *;", 'GlassToolsAndWidgetsTests'),
    ('widget keeps embeds', '<embed\\b', '<embedd\\b', 'GlassToolsAndWidgetsTests'),
    ('server reply echoed with the key', 'Try again shortly."', 'Try again shortly. \\(String(decoding: data, as: UTF8.self))"', 'DesignTests'),
    ('refused key looks connected', 'replacing = keyRefused', 'replacing = false', '/testARefusedKey'),
    ('onboarding keeps an empty strip', '        host.safeAreaRegions = []\n        win.contentView = host', '        win.contentView = host', '/testTheOnboardingWindow'),
    ('key window keeps empty space', 'host.sizingOptions = .preferredContentSize', 'host.sizingOptions = []', '/testTheKeyWindow'),
    ('sideways window move unseen', '            mix(&h, Double(r.bounds.origin.x).bitPattern)\n', '', 'CaptureAndWindowCacheTests'),
    ('torn window list cached', ', fpAfter == fpBefore {', ' , fpAfter == fpAfter {', 'CaptureAndWindowCacheTests'),
    ('windows stale after an action', 'defer { invalidateWindowListCache() }\n        return try await call(prefix: "act")', 'return try await call(prefix: "act")', 'CaptureAndWindowCacheTests'),
    ('practice window restored unseen', 'previousExcluded.symmetricDifference(newExcluded)', 'newExcluded.subtracting(previousExcluded)', 'CaptureAndWindowCacheTests'),
    ('a longer menu title is not found', 'if t == pref || pref.contains(t) || t.contains(pref) { return true }', '', 'NavigationTests'),
    ('a conditional yes approves', 'reading == .yes && (said', 'false && (said', '/testOtherWordsAreReadByTheSmallModel'),
    ('an old yes approves a new card', 'if let card, sawCard { settle(card.id, approved: true) }', 'if let card { settle(card.id, approved: true) }', '/testAYesBegunBeforeTheCardWasUp'),
    ('an answer is acted on mid-sentence', '{ said = earlier.said.joined(with: utterance) }', '{ _ = earlier }', '/testMoreWordsBeforeTheReadingIsBack'),
    ('a look before the hover menu opens', 'hover ? Self.hoverMS : web', 'web', '/testAHover'),
    ('a wait ignores a loading page', '{ read?()?.busy != true }', '{ true }', '/testAWaitEnds'),
    ('Tab approves mid-typing', 'setActive(cardWaits && left <= .zero)', 'setActive(cardWaits)', '/testTabApprovesOnlyOnceTheTypingHasStopped'),
    ('words taken back still act', 'max(speechWithdrawnNS, lastSpokenOnsetNS)', 'lastSpokenOnsetNS', '/testWords'),
    ('older speech overtakes a new command', 'max(speechWithdrawnNS, lastSpokenOnsetNS)', 'speechWithdrawnNS', '/testLateTranscriptionCannotOverride'),
    ('a preview counts as a final answer', 'recognitionIncomplete: failed || recovered', 'recognitionIncomplete: false', '/testFailedOrEmptyRecognition'),
    ('a detail can kill the task', 'lastVoiceSubmit = modelIsBusy ? nil :', 'lastVoiceSubmit = false ? nil :', '/testSpeaking'),
    ('first words beat the connection', 'audioLine.add { [weak self] in\n            await stopped?.value', 'Task { [weak self] in\n            await stopped?.value', '/testTheFirst'),
    ('a quiet room counts as a dead microphone', 'self?.lock.withLock { self?.lastDeliveryNS = LiveClock.monotonicNanoseconds() }', '', '/testAMicrophoneThat'),
    ('a new headset is not heard', 'mic.onConfigurationChange = { [weak self, weak mic] in mic.map { self?.restart($0, attempt: 0) } }', '', '/testAHeadset'),
    ('connected before all is said again', 'while let next = lock.withLock({ nextUnsaidLocked(&turn, &piece, version: &version, startedUncommittedAt: &startedUncommittedAt, generation: generation) }) { try await send(next) }', 'lock.withLock { isConnected = true }', '/testTalking'),
    ('Send pressed on another desktop', 'if let name = control.needsYes(picking: payload.option) { throw Self.needsReview(name) }', '_ = control', '/testSendOnAnother'),
    ('a script line vanishes', '                call.stopped = true\n', '                continue\n', '/testALineThatIsNoAction'),
    ('a line waits for the whole reply', 'if b.finished || !all && !later.isEmpty { return later }', 'if b.finished { return later }', '/testTheSecondLine'),
    ('refused words are dropped', '                sayAgain(words)\n', '', '/testWordsARunning'),
    ('a busy model ends the task', 'resumeTaskText != nil, outages < 2 {', 'resumeTaskText != nil, outages < 0 {', '/testABusyModel'),
    ('a helper types where the person does', ': windows.first { $0.windowID == window?.windowID }', ': focusedWindow(in: windows)', '/testAHelperSees'),
    ('silence is paid for', '            if quietMS >= quietAfterMS {\n', '            if quietMS < 0 {\n', '/testEverythingThatCosts'),
    ('a follow-up has nowhere to go', 'guard hasKeyboard, isOpen, !editorMounted', 'guard false, isOpen, !editorMounted', '/testTypingGoesOn'),
    ('the keyboard comes back to no field', 'if note.object as? NSWindow === host.window { takeNextWords() }', '_ = note', '/testTypingWorksAgain'),
    ('the field lets go with nothing running', 'if controller.isSessionRunning { fieldFocused = false } else { keepForNextWords() }', 'fieldFocused = false', '/testTypingGoesOnAfterAQuickTask,/testTypingGoesOnAfterATask'),
    ("the driver's pipe closes under its reader", '        if let proc, proc.isRunning { proc.terminate() }', '        try? (proc?.standardOutput as? Pipe)?.fileHandleForReading.close()\n        if let proc, proc.isRunning { proc.terminate() }', 'DriverConnectionTests'),
    ('scrolling a page folds the composer', '.contains(location), flight.catches(at) else', '.contains(location) else', '/testOnlyTheComposer'),
    ('Esc dead until relaunch', '        permissionWatch = controller.$permissions.sink { [weak self] _ in MainActor.assumeIsolated { self?.watchOtherApps() } }\n', '', '/testEscWorks'),
    ('Allow is clicked for the person', 'if let prompt = refusalOverPrompt(at: action.points) {', 'if false, let prompt = refusalOverPrompt(at: action.points) {', '/testAPermissionPrompt'),
    ('copy and paste refused', ' || code == "blocked_key_chord" && reason.contains("clipboard")', '', '/testCopying'),
    ('a line break sends half a message', 'payload.softLineBreaks = hasLineBreaks', 'payload.softLineBreaks = false', '/testLineBreaks'),
    ('a nod becomes an instruction', 'case .none where speechHoldUntilNS == nil && SpokenCue.isNod(words):', 'case .none where false:', 'LiveSteeringTests'),
    ('a dead microphone goes unnoticed', '        watch(mic, deaths: 0)\n        if playCue', '        if playCue', '/testAMicrophone'),
    ('a row that took its place is clicked', 'return !now.isSame(as: before.control)', 'return false', '/testAHighlight'),
    ('a number box keeps its old digit', ', "AXIncrementor"]\n', ']\n', '/testFillingAField'),
    ('a menu closes or deletes unasked', 'if !reviewed, asksFirst(next.name, shortcut: shortcut(next.item)) { return .needsReview(next.name) }', '', '/testAMenuPath'),
    ('Quit in another language is pressed', '        if let shortcut, LiveSessionCoordinator.guardedHotkeySummary(for: shortcut) != nil { return true }\n', '', '/testAMenuPath'),
    ('a menu command reaches another app', 'keyboardTarget?.pid ?? openedApp ?? frontAppPID()', 'focusedWindow(in: windows)?.pid', '/testMenuCommands'),
    ('half a message is sent', 'done.ok, !done.readBackDiffers {', 'done.ok {', '/testReturnIsNotPressed'),
    ('a click lands in the app just opened', 'coveredFrameID = proposal.sourceObservation.frameID', '_ = proposal', '/testAClickPlanned'),
    ('a helper sends without asking', 'try await fittedToField(proposal.payload.mapped(to: action.points), of: proposal, in: target, at: action.anchor)', 'proposal.payload.mapped(to: action.points)', '/testAHelperSees'),
    ('the microphone stays on after it was turned off', '        if lock.withLock({ !isCurrentMicLocked(mic) }) { mic.stop() }\n', '', '/testAMicrophoneTurned'),
    ('typed keys in the log', 'guard run.count == 1, let', 'guard let', '/testTheLog'),
    ('menus open password managers', '        guard let apps = try? await client.listApps(), apps.contains(where: { $0.pid == app }) else { return nil }\n', '', '/testMenuCommands'),
    ('a menu command runs after Stop', '{ self?.isCurrent(epoch) == true }', '{ self != nil }', '/testAMenuCommandEnds'),
    ('Tab and Return press Send', 'throw Self.keyNeedsReview("press “\\(name.prefix(40))”", typed: isText) }', '_ = name }', '/testAKeyThat'),
    ("words go to the person's window", '            openedApp = pid\n            keysFollowFocus = false\n', '            openedApp = pid\n            keysFollowFocus = true\n', '/testNothingIsTyped'),
    ('Option quits without asking', 'case "q" where !mods.contains("ctrl"):', 'case "q" where mods == ["cmd"]:', 'MultiProviderAndSafetyTests'),
    ('the first half of a run goes unchecked', 'let part = try await fitted(action, to: target, points: points, steps: steps, at: n)', 'var part = action.proposal.payload; part.hotkeyChord = steps[n]', '/testAKeyThat'),
    ('Delete clears a list unasked', 'if deletes, now.hasSelectedRows {', 'if false, now.hasSelectedRows {', '/testAKeyThat'),
    ("a new task acts in the last one's app", '        if !isSessionRunning { leaveWorkBehind() }\n        isSessionRunning = true', '        isSessionRunning = true', '/testANewTask'),
    ("a yes closes another app's window", 'await !isStillWhatWasApproved(target, proposal) {', 'false, await !isStillWhatWasApproved(target, proposal) {', '/testAYesToAMenu'),
    ('a video keeps a yes from counting', 'return last.map { before.moved(to: $0, onlyIn: moving, inside: window, on: display) } == true', 'return false', '/testAYesToAMenu'),
    ('a changed document still counts as approved', 'return last.map { before.moved(to: $0, onlyIn: moving, inside: window, on: display) } == true', 'return true', '/testAYesToAMenu'),
    ("an open menu's Delete is pressed unasked", '} else if MenuCommand.asksFirst(item.name, shortcut: item.shortcut) {', '} else if false, MenuCommand.asksFirst(item.name, shortcut: item.shortcut) {', '/testAnItemOfAnOpenMenu'),
    ('the key that says yes stands in the way', '== "user_active" && ContinuousClock.now < giveUp {', '== "nobody" && ContinuousClock.now < giveUp {', '/testTheKeyThatSaysYes'),
    ('a yes presses another item', ', asked.name == item.name else {', ' else {', '/testAnItemOfAnOpenMenu'),
    ("another app's menu is used", 'guard let target, item.pid == target.pid, !item.isInAppleMenu else {', 'guard let target, !item.isInAppleMenu else {', '/testAnItemOfAnOpenMenu'),
    ('a file is overwritten unasked', '        if overwrites { return name }\n', '', '/testReplacingAFile'),
    ('Send goes to the mail behind a closed panel', 'if !isText, !reviewed, LiveSessionCoordinator.guardedHotkeySummary(', 'if false, !isText, !reviewed, LiveSessionCoordinator.guardedHotkeySummary(', '/testTheDesktopShortcutIsJudged'),
    ('Restart is picked from the Apple menu', ', !item.isInAppleMenu else {', ' else {', '/testAnItemOfAnOpenMenu'),
    ('Replace on another desktop goes unasked', 'control.role == "AXButton" && ControlUnderPoint.saysReplace(el.label)', 'false', '/testSendOnAnother'),
    ('a run closes the panel and then sends', '                || LiveSessionCoordinator.guardedHotkeySummary(for: chord) != nil\n', '', '/testTheDesktopShortcutIsJudged'),
    ("a card doesn't say that it sends", 'if !update.payload.requiresReview, let chord', 'if let chord', '/testACardForTheSend'),
    ('Send by shortcut goes unasked', 'mods == ["cmd", "shift"] && !inFilePanel:', 'mods == ["cmd", "shift"] && false:', '/testTheDesktopShortcutOfASavePanel'),
    ("an app without a process number can't be opened", 'number > 0 ? UInt32(number) : find()', 'number > 0 ? UInt32(number) : nil', '/testAnAppWithoutAProcessNumberIsFoundByItsFile'),
    ('a path is typed before its box is there', '            await waitForPanel(after: before, pid: pid, epoch: action.epoch)\n', '            _ = (before, pid)\n', '/testWhatIsTypedAfter'),
    ('Return sends unasked', 'if returnKey != nil, !reviewed, isText', 'if false, returnKey != nil, !reviewed, isText', '/testReturnThatWouldSend'),
    ('a failed ending looks like success', '        if let lastProblem { showBriefly(', '        if false, let lastProblem { showBriefly(', '/testATaskThatEnds'),
    ('dead spot under a see-through window', '[document.pid, Self.ownPID].contains(systemFocusedPID?())', 'document.pid == systemFocusedPID?()', '/testFloatingWindowNeedsUnambiguousUnderlyingRecipient'),
    ('approval card leaves early', 'defaultConfirmDurationMS: Int = 30_000', 'defaultConfirmDurationMS: Int = 5_000', '/testACard'),
    ('quit ignores an open review', '              coordinator.allowsNamedAppQuit,\n', '', 'NamedAppQuitTests'),
    ('takeover keeps the lease', 'for id in leaseIDs {', 'for id in leaseIDs where reason == InterruptionReason.stopButton.rawValue {', '/testStopAndTakeover'),
    ('stop wipes finished drawings', '        halt(.stopped, reason: reason)\n', '        halt(.stopped, reason: reason)\n        overlayEngine.clearAllAnnotations()\n', 'LiveDrawingTests/testDrawingSurvivesSteeringAndClearRemovesOnlyWhatIsNamed'),
    ('never reconnects', 'await self?.attemptReconnect()', '_ = self', '/testADroppedSocket'),
    ('keeps looking at a lost display', 'this.shownDisplayID = nil', '_ = this', '/testLosingTheShownDisplay'),
    ('audio sent out of order', 'this.audioLine.add { await ear.appendAudioChunk(chunk, speechOnset: speechOnset) }', 'Task { await ear.appendAudioChunk(chunk, speechOnset: speechOnset) }', '/testBursts'),
    ('turn ends before its last words', 'audioLine.add { await active.commitTurn(endedAtMonotonicNS: endNS) }', 'Task { await active.commitTurn(endedAtMonotonicNS: endNS) }', '/testBursts'),
    ('dropped voice connection stays dropped', 'guard !Task.isCancelled, await self.reopen(url, headers, generation: myGeneration) else { return }', 'return', '/testASentence'),
    ('rewritten words sent as the task', '        submitOrSteerPrompt(words, deicticCrop', '        submitOrSteerPrompt(spokenText, deicticCrop', 'HeardInOrderTests,VoiceLatencyTests'),
    ('slow connection not mentioned', 'this.issue == nil { this.issue = LiveIssue(.slowConnection) }', 'this.issue == nil { _ = this }', '/testASlowReply'),
    ('speech before onset lost', '                let batch = preroll + [chunk]\n                preroll.removeAll()\n                appendPrerollLocked', '                let batch = [chunk]\n                preroll.removeAll()\n                appendPrerollLocked', '/testGPTLive'),
    ("correction doesn't hold work", '        guard speechHoldUntilNS != nil else { return }\n', '        return\n', 'LiveSteeringTests'),
    ('hidden cursor flies home early', 'stopped ? timing.stopGrace : timing.grace', 'timing.stopGrace', '/testAfterWorkItHoldsFadesInPlace'),
    ('orb lands on the padded tile', 'min(tile.width, tile.height) - 4)', 'min(tile.width, tile.height))', 'DockFlightTests'),
    ('glyph shows through the landing orb', 'let innerR2 = innerR * innerR, outerR2 = outerR * outerR', 'let innerR2 = -1.0, outerR2 = -1.0', 'DockLandingTests'),
    ('the orb jumps to the bar', 'ramp(p, 0.34, 0.96)', '(p < 0.6 ? 0 : 1)', 'VoiceOnlyOrbTests'),
    ('orb goes still', 'float t = phase * 2.0;', 'float t = phase * 0.1;', '/testTheOrbsColour'),
    ('the whole window catches clicks', 'flight.progress > 0.9 && flight.catches(at))', 'flight.progress > 0.9)', '/testOnlyWhatIsDrawn'),
    ('the bar loses its ends', '$0.insetBy(dx: -3, dy: -3).contains(point)', '$0.insetBy(dx: $0.width * 0.3, dy: 0).contains(point)', '/testOnlyWhatIsDrawn'),
    ('the Dock hears before the orb is drawn', '        leavingTicks = 0\n        flying = true\n', '        leavingTicks = 0\n        flying = true\n        DockIcon.set(emptyState)\n', '/testTheDock'),
    ('cover lifts from a starved Dock', ' && answers - answered >= Self.answersNeeded', '', '/testTheCover'),
    ('close button rides to the Dock', 'self.isOpen && self.flight.progress > 0.9 && ', '', '/testTheCloseButton'),
    ('no orb when drawing fails', 'if !drawn { core(phase: phase)', 'if !drawn { core(phase: phase).hidden()', '/testThereIsAlwaysAnOrb'),
    ('silence redraws the pill', '|| !quiet && now', '|| now', '/testSilence'),
    ('a script waits for the whole reply', 'let lineUpdates = stream.newLines(itemID: itemID, delta: delta).flatMap { runLineLocked($0, readyTools: &readyTools) }', 'let lineUpdates: [CommandUpdate] = []', '/testAScriptRuns'),
    ('pixels taken for fractions', 'stream.pixels = self.scripted', 'stream.pixels = false', '/testAScriptRuns'),
    ('a script clicks where a button was', 'guard !seen.matches(grid, around: spot) else { return false }', 'return false', '/testALaterClick'),
    ('Return on text that never landed', 'let lookFirst = missed || action.opensMenu', 'let lookFirst = action.opensMenu', '/testNothingFollows'),
    ('near misses hit nothing', 'guard near.count == 1,', 'guard near.count == 9,', '/testAClickJust'),
    ('Send pressed without asking', 'if !action.reviewed, let name = pressed?.needsYes(', 'if false, let name = pressed?.needsYes(', '/testAButtonThatSends'),
    ('a helper window takes the typing', 'passedOver.windows.contains(id)', 'false', '/testAHelperWindow'),
    ('typing adds to the old name', 'Self.oneLine.contains(role) && !value.isEmpty', 'false', '/testFillingAField'),
    ('approval outlives a changed form', 'let sameForm = Self.form(snapshot) == seen.form', 'let sameForm = true', '/testAnApprovedClickSurvives'),
    ('an advert cancels an approval', 'changed < 0.35', 'changed < 0', '/testAnApprovedClickSurvives'),
    ('a dropdown is opened, not chosen from', '["action": "choose_option"', '["action": "click"', '/testADropdown'),
    ('answering a question loses the document', '{ kt = windowBefore }', '{}', '/testAfterAnswering'),
    ("the browser's first guess is believed", 'guard seen?.answersLate == true', 'guard false', '/testASendButton'),
    ('a stuck capture holds the task', '            answer.give(.failure(NSError(', '            _ = answer; _ = (Result<T, Error>.failure(NSError(', '/testAStuckCapture'),
    ('a lost request waits forever', 'after(lostReplyMS) { $0.handleLostReply() }', 'after(lostReplyMS) { _ = $0 }', '/testARequestNobody'),
    ('a blinking cursor costs a second yes', 'before.matches(again, inside: window, on: display) { return true }', 'before.matches(again, inside: window, on: display) { return false }', 'ReviewedTargetTests'),
    ('a changed letter is waved through', 'if let again = LumaGrid(jpeg: shot.jpegData), before.matches(again, inside: window, on: display) { return true }', '_ = shot; return true', 'ReviewedTargetTests'),
    ('low voices unheard', 'minOnsetMS) * 0.4)', 'minOnsetMS) * 4)', 'VoiceEndpointAndMigrationTests'),
    ('voice gives up when the network is away', 'while lock.withLock({ wanted && sessionGeneration == generation }), !Task.isCancelled, transport', 'while attempt < 8, lock.withLock({ wanted && sessionGeneration == generation }), !Task.isCancelled, transport', '/testVoiceComesBack'),
    ('old words act when the network returns', 'if attempt >= 8 { lock', 'if attempt >= 8_000 { lock', '/testVoiceComesBack'),
    ('voice turned off leaves a connection open', '        if shouldClose { transport.close() }\n', '', '/testTurningVoiceOff'),
    ('the wake word gives up on a busy microphone', 'guard attempt < retryDelays.count else', 'guard false else', '/testAMicrophone'),
    ('a reply cut short looks finished', '== "max_tokens" { truncated = true }', '== "max_tokens" { truncated = false }', '/testAReplyCutShort'),
    ('a stopped reply is free', 'defer { if !reachedEnd { unfinished() } }', 'defer { _ = reachedEnd }', '/testAStoppedReply'),
    ('one unreadable setting resets the rest', 'decode(merged) ?? decode(readable())', 'decode(merged)', '/testPreferences'),
    ('Stop leaves a drag running', '        legs.removeAll()\n        _state.holding = false\n        targetPointCG = _state.positionCG', '        targetPointCG = _state.positionCG', '/testStopEnds'),
    ('a finished drawing is redrawn forever', 'if drewSinceTick { drewSinceTick = false } else { _state.velocityCG = .zero }', '', '/testThePointerRests'),
    ('a drawing made again fades away', '        strokes.removeAll { $0.id == id && $0.isCancelled }', '', '/testADrawingMadeAgain'),
    ('a driver that died ends the app', '        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)\n', '', '/testWriting'),
    ('infinity gets into a call', 'magnitude <= limit ? self : nil', 'self', '/testNoToolCall'),
    ('infinity is written as JSON', 'JSONSerialization.isValidJSONObject(value) ? try?', 'true ? try?', '/testNoDriverReply'),
]


def sh(*cmd):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


def source_index():
    return {p.relative_to(ROOT).as_posix(): p.read_text() for p in sorted((ROOT / "Sources").rglob("*.swift"))}


def locate(code, index):
    hits = [(rel, text.count(code)) for rel, text in index.items() if code in text]
    total = sum(c for _, c in hits)
    return hits[0][0] if total == 1 else None, total


def discover_tests(from_binary):
    if from_binary:
        r = sh("swift", "test", "--skip-build", "list")
        if r.returncode != 0:
            return None, f"swift test --skip-build list exited {r.returncode}"
        found = [l.strip() for l in r.stdout.splitlines() if re.match(r"^\w+\.\w+/\w+$", l.strip())]
        return (found, None) if found else (None, "swift test list returned no tests")
    # Static fallback when running --stale before a build.
    found = []
    for p in sorted((ROOT / "Tests").rglob("*.swift")):
        cname = p.stem
        for line in p.read_text().splitlines():
            if m := re.search(r"\bclass\s+(\w+)\s*:", line):
                cname = m.group(1)
            elif m := re.search(r"\bfunc\s+(test\w+)\s*\(", line):
                found.append(f"Tests.{cname}/{m.group(1)}")
    return found, None


def match_filters(filters, all_tests):
    matched = []
    for raw in filters.split(","):
        if raw.startswith("/"):
            pref = raw[1:]
            hits = [t for t in all_tests if t.split("/", 1)[1].startswith(pref)]
        elif "/" in raw:
            cls, pref = raw.split("/", 1)
            hits = [t for t in all_tests if cls in t.split("/", 1)[0] and t.split("/", 1)[1].startswith(pref)]
        else:
            hits = [t for t in all_tests if raw in t.split("/", 1)[0]]
        if not hits:
            return None, raw
        matched.extend(hits)
    return list(dict.fromkeys(matched)), None


def build():
    r = sh("swift", "build", "--build-tests")
    return r.returncode == 0, "\n".join(l for l in (r.stdout + r.stderr).splitlines() if "error:" in l)[:600]


def failing(filters):
    wanted = []
    for f in filters.split(","):
        if f.startswith("/"):
            wanted.append(f"--filter=/{f[1:]}.*")
        elif "/" in f:
            wanted.append(f"--filter={f}.*")
        else:
            wanted.append(f"--filter={f}")
    out = sh("swift", "test", "--skip-build", *wanted)
    text = out.stdout + out.stderr
    # A test that started and neither passed nor was skipped failed, or took the whole process down with it.
    started, passed, skipped = (
        re.findall(rf"Test Case '-\[(\S+) (\w+)\]' {how}", text)
        for how in ("started", "passed", "skipped")
    )
    passed_set, skipped_set = set(passed), set(skipped)
    ran = [t for t in started if t not in skipped_set]
    return [f"{c}.{m}" for c, m in ran], [f"{c}.{m}" for c, m in ran if (c, m) not in passed_set]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*")
    parser.add_argument("--changed", metavar="REF")
    parser.add_argument("--shard", default="1/1")
    parser.add_argument("--stale", action="store_true")
    parser.add_argument("--check-tests", action="store_true", help="Verify fault filters against `swift test --skip-build list`")
    args = parser.parse_args()
    index = source_index()
    if args.stale:
        problems = []
        for name, code, _, _ in FAULTS:
            rel, count = locate(code, index)
            if rel is None:
                problems.append(f"code ({count} matches): {name}")
        all_tests, err = discover_tests(from_binary=args.check_tests)
        if err:
            problems.append(f"test discovery failed: {err}")
        elif all_tests is not None:
            for name, _, _, tests in FAULTS:
                _, bad = match_filters(tests, all_tests)
                if bad:
                    problems.append(f"test filter {bad!r} matches 0 tests: {name}")
        sys.exit("error: stale planted faults:\n" + "\n".join(problems) if problems else 0)

    resolved = []
    for entry in FAULTS:
        name, code, fault, tests = entry
        if args.names and not any(a.lower() in name.lower() for a in args.names):
            continue
        rel, count = locate(code, index)
        resolved.append((name, rel, count, code, fault, tests))
    if args.changed:
        diff = sh("git", "diff", "--name-only", args.changed, "HEAD")
        if diff.returncode != 0:
            sys.exit(f"error: git diff {args.changed}..HEAD failed: {diff.stderr.strip()}")
        files = set(diff.stdout.split())
        resolved = [r for r in resolved if r[1] in files]
    try:
        part_s, of_s = args.shard.split("/")
        part, of = int(part_s), int(of_s)
    except ValueError:
        parser.error("--shard must be PART/TOTAL (e.g. 1/3)")
    if of < 1 or part < 1 or part > of:
        parser.error(f"--shard {args.shard!r} out of range (need 1 <= PART <= TOTAL)")
    chosen = resolved[part - 1::of]
    if sh("git", "diff", "--quiet", "HEAD", "--", "Sources").returncode:
        sys.exit("Commit or stash the changes in Sources first.")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    survived = 0
    for name, rel, count, code, fault, tests in chosen:
        if rel is None:
            print(f"STALE     {name}: matched {count} times across Sources/")
            survived += 1
            continue
        path = ROOT / rel
        original = path.read_text()
        if original.count(code) != 1:
            print(f"STALE     {name}: the code is there {original.count(code)} times in {rel}")
            survived += 1
            continue
        changed = original.replace(code, fault, 1)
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

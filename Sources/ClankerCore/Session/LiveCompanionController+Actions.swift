import AppKit
import ApplicationServices
import Foundation

/// Running actions: picking the target window, executing through the driver, and replying with a fresh screen.
extension LiveCompanionController {
    /// A chord lowercased without spaces, with "cmd" and "ctrl" spelled short.
    nonisolated static func normalizedChord(_ chord: String?) -> String? {
        chord?.lowercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "command", with: "cmd").replacingOccurrences(of: "control", with: "ctrl")
    }

    nonisolated private static let spacesChords: Set<String> = ["ctrl+left", "ctrl+right", "ctrl+up", "ctrl+down"]

    nonisolated static func isSpacesChord(_ chord: String?) -> Bool {
        normalizedChord(chord).map(spacesChords.contains) ?? false
    }

    /// The kinds of physical input the takeover monitor sees.
    public enum PhysicalInput: Sendable { case pointerMove, click, keystroke }

    /// Whether the user's own input collides with the agent and should pause it. The agent works in
    /// the background, so the user can keep using other apps; input only collides while the agent holds
    /// real control for an action, or when it lands in the app the agent is working in.
    public nonisolated static func inputCollides(_ input: PhysicalInput, agentHoldsControl: Bool,
                                                 workPID: UInt32?, inputPID: UInt32?) -> Bool {
        if agentHoldsControl { return true }
        switch input {
        case .pointerMove: return false
        case .click, .keystroke: return workPID != nil && inputPID == workPID
        }
    }

    public var agentHoldsControl: Bool { computahClient?.holdingForeground ?? false }
    public var agentWorkPID: UInt32? { dialogBlock?.window.pid ?? keyboardTarget?.pid }

    /// Shortcuts that act on the system rather than an app: open search, switch apps or Spaces.
    nonisolated static func isSystemChord(_ chord: String?) -> Bool {
        guard let c = normalizedChord(chord) else { return false }
        return c == "cmd+space" || spacesChords.contains(c)
    }

    static let reobserveRefusals: Set<String> = ["stale_snapshot", "window_moved", "stale_element", "lease_revoked", "unknown_lease", "user_active"]

    /// Quiet-window backoff after a driver `user_active` refusal: exceeds the driver's 0.5 s
    /// keyboard quiet window while capping total wait so continuous human activity backs off cleanly.
    static let userActiveQuietSeconds: Double = 0.6

    /// Waits until the user leaves mouse and keyboard alone for a moment. False if they stay active too long, or the task
    /// is over.
    func waitForUserQuiet(epoch: UInt64) async -> Bool {
        let budgetNS = UInt64(max(0, userActiveMaxWaitSeconds) * 1_000_000_000)
        let deadlineNS = LiveClock.monotonicNanoseconds() + budgetNS
        var waitedNS: UInt64 = 0
        while isCurrent(epoch) {
            if userIdleSeconds() >= Self.userActiveQuietSeconds { return true }
            if LiveClock.monotonicNanoseconds() >= deadlineNS || waitedNS >= budgetNS { return false }
            await pollPause(.milliseconds(50))
            waitedNS += 50_000_000
        }
        return false
    }

    /// Plain words for a refusal code, for the person rather than the model.
    nonisolated static func plainProblem(_ code: String?) -> String {
        switch code ?? "" {
        case "foreground_disabled": return "Turn on Take focus for actions to use this shortcut."
        case "covered_target": return "That window is covered by another window."
        case "no_such_menu", "menu_disabled": return "That menu command isn't available right now."
        case "dropdown": return "It picks from that list by name instead."
        case "system_prompt": return "macOS is asking you something. That answer is yours."
        case "no_window_at_point": return "There's no app window at that spot."
        case "no_focused_window": return "There's no window to type into yet."
        case "focus_unchanged": return "The shortcut didn't move the focus."
        case "stale_input_context", "stale_snapshot", "stale_element", "window_moved", "target_moved_or_content_changed", "screen_moved_on":
            return "The screen changed before that step could run."
        case "user_active": return "You were using that app, so the step waited."
        case "blocked_app": return "That app is off limits."
        case "secure_input", "password_field", "sensitive_field", "secure_input_or_locked", "screen_locked":
            return "A password field or the lock screen blocked that step."
        case "blocked_key_chord": return "That key combination is blocked."
        case "off_space": return "That window is on another desktop, where that step can't reach it."
        case "permission_denied": return "macOS permissions blocked that step."
        case "app_not_found": return "That app isn't installed."
        case "read_only_mode": return "Read-only mode is on, so nothing was clicked or typed."
        case "needs_review": return "That step needs your OK first."
        case "repeat_loop": return "That step kept doing nothing, so it stopped repeating it."
        default: return "That step didn't work."
        }
    }

    /// The control under `point` in an off-Space window's snapshot, as the element its action targets.
    /// Prefers real controls (buttons, links, fields, checkboxes) over the groups and text around them,
    /// then the smallest. Scrolling takes the smallest scrollable container instead.
    nonisolated static func offSpaceElement(at point: CGPoint, kind: CommandKind, in elements: [ComputahElementSummary]) -> ComputahElementSummary? {
        guard kind == .scroll || kind.isClick else { return nil }
        let role = { (e: ComputahElementSummary) in e.role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored) }
        let controls: Set<String> = ["button", "link", "checkbox", "radiobutton", "textfield", "textarea", "searchfield", "combobox",
                                     "popupbutton", "menubutton", "menuitem", "tab", "disclosuretriangle", "slider", "cell", "row", "switch"]
        let rank = { (e: ComputahElementSummary) in (controls.contains(role(e)) ? 0 : 1, e.bounds?.area ?? .infinity) }
        return elements.filter { e in
            guard e.bounds?.contains(x: Double(point.x), y: Double(point.y)) == true else { return false }
            return kind != .scroll ? e.verbs.contains("click")
                : e.flags.contains("scrollable") || ["table", "outline", "list", "scrollarea", "webarea"].contains(role(e))
        }.min { rank($0) < rank($1) }
    }

    /// The window's snapshot from `epoch`, or a fresh lease-and-observe of it; either way cached for the next action.
    func windowObservation(_ w: ComputahWindowInfo, epoch: UInt64, client: ComputahProcessClient) async throws -> (Observation, cached: Bool) {
        if let cached = windowSnapshots[w.windowID], cached.epoch == epoch,
           let activeLease = leases[w.windowID], cached.leaseID == activeLease.leaseID, cached.leaseGeneration == activeLease.generation {
            return (cached, true)
        }
        let fresh = try await observeWindow(w, client: client)
        windowSnapshots[w.windowID] = fresh
        return (fresh, false)
    }

    nonisolated static func refusal(_ code: String, _ message: String) -> ComputahClientError {
        .driverError(ComputahProtocolError(code: code, message: message))
    }

    /// `payload` as an element action when the window is off-Space; throws why it can't reach it. The app can't be asked
    /// what is under a point over there: the window's own snapshot `obs` names it.
    func offSpacePayload(_ payload: CommandPayload, offSpace: Bool, proposal: ValidatedActionProposal, obs: Observation) throws -> CommandPayload {
        guard offSpace else { return payload }
        func outOfReach(_ why: String) -> ComputahClientError { Self.refusal("off_space", "\(why) The window is on another desktop.") }
        let kind = proposal.kind, mayAsk = proposal.approvedByReview == nil
        var out = payload
        out.activateTarget = false
        switch kind {
        case .hotkey: break
        case .text:
            guard let point = proposal.targetPointCG else { break }
            guard let field = obs.editableElement(atCGPoint: point) else { throw outOfReach("No text field is at that point.") }
            if mayAsk, payload.submitAfterTyping, LiveSessionCoordinator.returnSends(from: field.label) { throw Self.returnNeedsReview(field.label, typed: true) }
            out.elementToken = field.elementToken
        case .click, .doubleClick, .rightClick, .scroll:
            guard let point = proposal.targetPointCG, let el = Self.offSpaceElement(at: point, kind: kind, in: obs.computahElements) else {
                throw outOfReach(kind == .scroll ? "Nothing scrollable is at that point." : "No control is at that point.")
            }
            if mayAsk, kind.isClick {
                var control = ControlUnderPoint(role: el.role.hasPrefix("AX") ? el.role : "AX\(el.role)", name: el.label, frame: .zero, isControl: true)
                // What is beside it isn't known here, so any Replace may be the one that wipes out a file.
                control.overwrites = control.role == "AXButton" && ControlUnderPoint.saysReplace(el.label)
                if let name = control.needsYes(picking: payload.option) { throw Self.needsReview(name) }
            }
            out.elementToken = el.elementToken
        default: throw outOfReach("Dragging and hovering can't reach it.")
        }
        return out
    }

    static func needsReview(_ name: String) -> ComputahClientError {
        refusal("needs_review", "This is “\(name)”, so nothing was clicked. "
            + "If the user asked for it, call the click tool here again with review naming the effect and destination.")
    }

    static func returnNeedsReview(_ name: String, typed: Bool) -> ComputahClientError {
        refusal("needs_review", "Return in “\(name.prefix(40))” may send it, so \(typed ? "nothing was typed" : "it was not pressed"). "
            + "If the user asked to send, call the key tool with return and review naming the message and who gets it.")
    }

    static func keyNeedsReview(_ effect: String, typed: Bool) -> ComputahClientError {
        refusal("needs_review", "\(typed ? "Return" : "That key") would \(effect), "
            + (typed ? "so nothing was typed. Type it without return or a new line. If the user asked for the rest, then call the key tool with return and review naming the effect."
                : "so it was not pressed. If the user asked for it, call the key tool with that key and review naming the effect."))
    }

    /// Returns `focusedPID` when keyboard input targets a focused system overlay (such as Spotlight
    /// or Siri search at layer > 0) that has no actionable `layer == 0` window in `windows`.
    /// Routing directly to the overlay avoids leaking keystrokes into the underlying app window.
    func systemOverlayKeyboardPID(windows: [ComputahWindowInfo], hasWorkWindow: Bool) -> UInt32? {
        guard let pid = systemFocusedPID?(), pid != Self.ownPID, keysFollowFocus || (!hasWorkWindow && pid != frontAppPID()) else { return nil }
        guard !windows.contains(where: { $0.pid == pid && $0.layer == 0 && actionable($0) }) else { return nil }
        return (deliverOverlayKey != nil || hasOverlayWindowForPID(pid)) ? pid : nil
    }

    nonisolated static let ownPID = UInt32(ProcessInfo.processInfo.processIdentifier)

    /// Several actions can be aimed from one screenshot. Once the first has run, the next goes ahead only if its
    /// target still looks the way it did: a menu that opened or a list that moved would take the click instead.
    /// A highlight or a focus ring beside it changes the picture and moves nothing, so the app has the last word: the
    /// same control in the same place is still the target.
    func movedAway(from spot: CGPoint, in source: Observation, aim: Task<(control: ControlUnderPoint, readNS: UInt64)?, Never>?, at point: CGPoint?) async -> Bool {
        guard let last = lastInput, last.frameID == source.frameID,
              let seen = reviewScenes.last(where: { $0.frameID == source.frameID })?.grid else { return false }
        let ready = last.doneNS + settleBeforeAimNS, now = LiveClock.monotonicNanoseconds()
        if ready > now { try? await Task.sleep(nanoseconds: ready - now) }
        guard let shot = try? await captureScreen(source.transform.displayID, minFrameNS: last.doneNS), let grid = LumaGrid(jpeg: shot.jpegData) else { return true }
        guard !seen.matches(grid, around: spot) else { return false }
        guard let before = await aim?.value, let first = firstInput, first.frameID == source.frameID, before.readNS < first.startNS,
              let point, let pid = systemWindowAt?(point)?.pid, let controlAt,
              let now = await Task.detached(operation: { ControlUnderPoint.settled(point) { controlAt(pid, $0) } }).value else { return true }
        return !now.isSame(as: before.control)
    }

    /// From here on the screen may differ from the picture that was planned on.
    func noteFirstInput(from source: Observation) {
        if firstInput?.frameID != source.frameID { firstInput = (source.frameID, LiveClock.monotonicNanoseconds()) }
    }

    /// Reads what a line of a script aims at while the screen still is as the model saw it.
    private func noteAim(_ proposal: ValidatedActionProposal) {
        guard isLive, proposal.usesPointer, firstInput?.frameID != proposal.sourceObservation.frameID, let controlAt,
              let point = proposal.anchorPointCG, let pid = systemWindowAt?(point)?.pid else { return }
        if aims.count > 60 {
            aims.values.forEach { $0.cancel() }
            aims.removeAll()
        }
        aims[proposal.toolCallID] = Task.detached {
            guard let control = controlAt(pid, point), control.isControl else { return nil }
            return (control, LiveClock.monotonicNanoseconds())
        }
    }

    /// What an action does, coarse enough that the same click a few points off counts as the same step.
    nonisolated static func stepSignature(_ proposal: ValidatedActionProposal, pointsCG: [CGPoint]) -> String {
        let p = proposal.payload
        let points = pointsCG.map { "\(Int(($0.x / 12).rounded())),\(Int(($0.y / 12).rounded()))" }.joined(separator: ";")
        return [proposal.kind.rawValue, points, p.text ?? "", normalizedChord(p.hotkeyChord) ?? "", p.scrollDirection ?? "",
                p.scrollAmount.map { "\($0)" } ?? "", p.heldKey ?? "", p.option ?? ""].joined(separator: "|")
    }

    /// The tool output for a step: whether it worked, whether the screen changed, and whether it is looping.
    nonisolated static func stepJSON(_ receipt: ComputahActionReceipt, changed: Bool?, repeats: Int, kind: String? = nil, landedOn: String? = nil) -> String {
        var obj: [String: Any] = ["ok": receipt.ok]
        if let problem = receipt.problem { obj["error"] = problem }
        var notes: [String] = []
        if receipt.ok, kind == CommandKind.text.rawValue, receipt.readBackDiffers {
            notes.append("The field may not hold what was typed (\(receipt.message ?? "it reads differently")). Check it before going on; don't type it again unless it is missing.")
        }
        if let changed, receipt.ok {
            obj["screen_changed"] = changed
            if !changed {
                // ok describes dispatch. A visually quiet click can still have side effects.
                obj["outcome"] = "unconfirmed"
                if kind == CommandKind.scroll.rawValue {
                    obj["scroll_boundary_possible"] = true
                    notes.append("No visible scrolling. The list may be at its limit or the pointer may be outside the scroll area. Check the viewport before changing direction or target.")
                } else if let landedOn {
                    notes.append("The click landed on \(landedOn). Nothing on screen changed. If that was the last step, stop now: it is done. Otherwise look before any retry.")
                } else {
                    notes.append("Nothing on screen changed after this step. Input was sent but the result is unconfirmed. Check the current state before any retry.")
                }
            }
        }
        if repeats >= 2 {
            obj["repeat"] = repeats
            notes.append(repeats >= ActionLoopGuard.limit
                ? "This exact step has left the screen the same \(repeats) times. Stop repeating it: try a different control, key or approach, or tell the user what is blocking."
                : "This exact step already led to this same screen before.")
        }
        if !notes.isEmpty { obj["note"] = notes.joined(separator: " ") }
        return json(obj)
    }

    /// `look(display)`: switch which display Terra sees; later actions map through that display.
    func executeLook(_ proposal: ValidatedActionProposal) async {
        let epoch = coordinator.stateEpoch
        await refreshDisplays()
        guard isCurrent(epoch) else { return }
        let ids = cachedDisplays.map(\.displayID)
        guard let wanted = proposal.payload.targetDisplayID, ids.contains(wanted) else {
            let asked = proposal.payload.targetDisplayID.map(String.init) ?? "?"
            return reply(proposal.toolCallID, Self.json(ok: false, error: "No display \(asked). Displays: \(ids.map(String.init).joined(separator: ", "))"))
        }
        shownDisplayID = wanted
        followWorkWindow = false
        let receipt = ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "look", elapsedMS: 0)
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch)
    }

    /// Replies to a tool call with a fresh screenshot of the shown display (live) or the practice frame.
    func replyWithScreen(_ receipt: ComputahActionReceipt, callID: String, epoch: UInt64, followFocus: Bool = false,
                                 doneNS: UInt64 = LiveClock.monotonicNanoseconds(), minFrameNS: UInt64 = 0,
                                 before: LumaGrid? = nil, step stepKey: String? = nil, kind: String? = nil,
                                 observedChange: Bool = false, landedOn: String? = nil, endsReply: Bool = false) async {
        guard isCurrent(epoch) else { return }
        onActionReceipt?(receipt)
        let json = Self.json(receipt)
        if !receipt.ok {
            lastProblem = Self.plainProblem(receipt.refusalCode)
            if receipt.refusalCode == "permission_denied" { return pauseForPermission(.accessibilityOff) }
        } else if !["look", "wait"].contains(receipt.method) {
            lastProblem = nil
        }
        if callID == instantCallID {
            instantCallID = nil
            // Local navigation has no model looking at a follow-up screenshot. Preserve the
            // delivery receipt and report an uncertain effect without repeating the input.
            if receipt.ok, !observedChange, receipt.effectKind == "suspected_noop" || receipt.effectKind == "unverifiable" || receipt.refusalCode == "delivery_uncertain" {
                let note = kind == CommandKind.scroll.rawValue ? "Couldn’t confirm scrolling" : "Couldn’t confirm a tab change"
                lastProblem = note
                showBriefly(LiveIssue(kind: .navigationUnconfirmed, title: note, dismissible: true), seconds: 2)
                Self.log("navigation result=unconfirmed")
            }
            markFirstActionDone()
            finishTask()
            return
        }
        var step = StepTiming(kind: kind ?? receipt.method, actionMS: receipt.elapsedMS, doneNS: doneNS)
        step.actions = (pendingStep?.sentNS == nil ? pendingStep?.actions ?? 0 : 0) + 1
        // More actions follow in this reply: the screenshot waits for the last of them. A failure skips them.
        let later = (screenshotLastActionOnly || receipt.refusalCode == "interrupted") ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: callID, all: !receipt.ok || endsReply, timeoutMS: laterActionsTimeoutMS) ?? [] : []
        guard isCurrent(epoch) else { return }
        if !later.isEmpty {
            if receipt.ok, !endsReply {
                if let stepKey { loopGuard.add(stepKey) }
                pendingStep = step
                reply(callID, json)
                return refreshUIState()
            }
            skippedCallIDs.formUnion(later)
        }
        if isLive {
            // Eyes follow focus when an action moved it; otherwise stay on the display Terra was working on.
            let screen = try? await observeScreen(displayID: followFocus ? displayHoldingFocus() : nil, minFrameNS: minFrameNS)
            guard isCurrent(epoch) else { return }
            step.capturedNS = LiveClock.monotonicNanoseconds()
            step.jpegBytes = screen?.frame.jpegData?.count
            pendingStep = step
            // Whether the screenshot differs from the one the action was issued on, and how often this step looped.
            let changed = stepKey == nil || !receipt.ok || screen == nil ? nil : before.flatMap { previous in lastScreenGrid.map { $0.differs(from: previous) } }
            let repeats = stepKey.map { loopGuard.record($0, screen: changed == nil ? nil : lastScreenGrid, revision: coordinator.steeringRevision) } ?? 0
            if dialogBlock?.call == callID {
                let blocked = ["covered_target", "background_unavailable"].contains(receipt.refusalCode ?? "")
                if blocked || (kind == "click" && changed == false && repeats >= 2) {
                    dialogBlock?.blocked = true
                } else { dialogBlock = nil }
            }
            let out = stepKey == nil ? json : Self.stepJSON(receipt, changed: changed, repeats: repeats, kind: kind, landedOn: landedOn)
            reply(callID, out, obs: screen?.observation, frame: screen?.frame)
        } else {
            reply(callID, json, frame: capturePipeline.latestFrame)
        }
        refreshUIState()
    }

    nonisolated static func json(_ fields: [String: Any]) -> String {
        SafeJSON.data(fields, options: .sortedKeys).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    nonisolated static func json(ok: Bool, error: String? = nil) -> String {
        json(error.map { ["ok": ok, "error": $0] } ?? ["ok": ok])
    }

    nonisolated static func json(_ receipt: ComputahActionReceipt) -> String { json(ok: receipt.ok, error: receipt.problem) }

    /// Sends a tool result to Terra unless Stop or a takeover happened since.
    func reply(_ callID: String?, _ json: String, obs: Observation? = nil, frame: CapturedFrame? = nil) {
        guard !stoppedByUser, let callID, let obs = obs ?? coordinator.latestObservation else { return }
        markFirstActionDone()
        let adapter = modelAdapter, context = coordinator.context(on: obs), epoch = coordinator.stateEpoch
        trackTask { if $0.isCurrent(epoch) { await adapter.answer(callID, json, frame: frame, in: context) } }
    }

    func waitThenReply(_ cmd: ActivePreviewCommand) async {
        let epoch = coordinator.stateEpoch
        let callID = cmd.payload.toolCallID ?? cmd.commandID
        let start = LiveClock.monotonicNanoseconds()
        let seconds = Double(max(0, cmd.payload.durationMS ?? 1_000)) / 1_000
        // In the middle of a script it counts from the step before it: "click, wait 1, click" is one second between clicks.
        let already = lastInput.flatMap { $0.frameID == coordinator.latestObservation?.frameID ? LiveClock.elapsedMilliseconds(since: $0.doneNS) / 1_000 : nil } ?? 0
        let delay = Task { @MainActor [weak self] () -> Void in await self?.waitForScreen(upTo: max(0, seconds - already)) }
        requestedDelay = delay
        await withTaskCancellationHandler { await delay.value } onCancel: { delay.cancel() }
        if requestedDelay == delay { requestedDelay = nil }
        guard isCurrent(epoch) else { return }
        let elapsed = LiveClock.elapsedMilliseconds(since: start), interrupted = delay.isCancelled
        Self.log(String(format: "wait asked=%.0fms took=%.0fms", seconds * 1_000, elapsed))
        let receipt = ComputahActionReceipt(ok: !interrupted, commandID: cmd.commandID, toolCallID: callID, method: "wait", elapsedMS: elapsed,
                                            refusalCode: interrupted ? "interrupted" : nil,
                                            message: interrupted ? "User changed the instruction. Re-evaluate before acting." : nil)
        await replyWithScreen(receipt, callID: callID, epoch: epoch)
    }

    /// A short wait is for something to load, so it is over once that has shown: the window changed, its page is no
    /// longer busy, and it has held still for a moment. If nothing moves it lasts as long as asked. So does a long one,
    /// and any in a task that speaks of waiting or seconds: there the time itself was asked for.
    private func waitForScreen(upTo seconds: Double) async {
        let start = LiveClock.monotonicNanoseconds()
        let waited = { LiveClock.elapsedMilliseconds(since: start) / 1_000 }
        let timed = ["wait", "second", "timer"].contains { taskText?.localizedCaseInsensitiveContains($0) == true }
        let screen = seconds <= Self.longestLoadingWaitSec && !timed ? await waitBaseline() : nil
        var last = screen?.grid, changedAt: Double?
        while !Task.isCancelled, waited() < seconds {
            guard let screen else {
                try? await Task.sleep(for: .seconds(seconds - waited()))
                return
            }
            await pollPause(.milliseconds(min(50, max(1, Int((seconds - waited()) * 1_000)))))
            let now = await regionGrid(screen.displayID, screen.region)
            if Self.differs(now, last) { last = now; changedAt = waited() }
            guard let since = changedAt, waited() - since >= self.loadedStillSec else { continue }
            let read = screen.readPage
            if await Task.detached(operation: { read?()?.busy != true }).value { return }
        }
    }

    static let longestLoadingWaitSec = 5.0
    static let loadedStillSec = 0.4

    /// Runs `body` after every earlier action, confirm, look and wait. If a confirm queued ahead of it
    /// is not approved, `body` is refused instead: Terra issued it before it could see the outcome.
    func inOrder(_ callID: String, _ body: @escaping @MainActor (LiveCompanionController) async -> Void) {
        let previous = actionTail, denialsAtIssue = confirmDenials, correctionsAtIssue = speechCorrections
        actionsAhead += 1
        actionTail = trackTask { this in
            defer { this.actionsAhead -= 1 }
            await previous?.value
            await this.waitWhileHeldForSpeech()
            guard !this.stoppedByUser, !Task.isCancelled else { return }
            let whyNot: String? = if this.speechCorrections != correctionsAtIssue {
                "changed_by_user: not done. The user corrected the task first; follow their newest words"
            } else if this.confirmDenials != denialsAtIssue {
                "not_confirmed: the confirm before this action was not approved"
            } else if this.skippedCallIDs.remove(callID) != nil {
                "skipped: not done. An earlier action in this reply needs a look first"
            } else { nil }
            if let whyNot { return this.reply(callID, Self.json(ok: false, error: whyNot)) }
            this.actionsRunning += 1
            this.updatePhase()
            await body(this)
            this.actionsRunning -= 1
            this.updatePhase()
        }
    }

    func presentActionCue(for proposal: ValidatedActionProposal) {
        if let stepLabel = PillSummarizer.localStepLabel(kind: proposal.kind, payload: proposal.payload) {
            pillSummaryTask = nil
            taskLabel = stepLabel
        }
        if let point = proposal.anchorPointCG {
            moveCursor(to: point, for: proposal.payload)
            if proposal.kind.isClick { overlayEngine.cursorEngine.emitClickRipple(at: point, isRightClick: proposal.kind == .rightClick) }
        }
        showCursorGesture(for: proposal)
    }

    func execute(_ proposal: ValidatedActionProposal) {
        guard !stoppedByUser else { return }
        noteAim(proposal)
        lastVoiceSubmit?.hasVisibleAction = true
        inOrder(proposal.toolCallID) { this in
            this.presentActionCue(for: proposal)
            if !this.isLive { await this.executePracticeAction(proposal) }
            else if proposal.kind == .menuCommand { await this.executeMenuCommand(proposal) }
            else { await this.executeLiveAction(proposal) }
        }
    }

    /// Executes one helper action: in the window under its point, or for keys in `workWindow`, the one it last clicked, and
    /// nowhere else. What has the focus is usually what the person is typing in.
    func executeHelperAction(_ proposal: ValidatedActionProposal,
                             workWindow: ComputahWindowInfo? = nil) async -> (receipt: ComputahActionReceipt, window: ComputahWindowInfo?) {
        var window = workWindow
        let startNS = LiveClock.monotonicNanoseconds()
        let receipt: ComputahActionReceipt
        do {
            receipt = try await helperReceipt(proposal, window: &window)
        } catch let ComputahClientError.driverError(why) {
            let asks = why.code == "needs_review"
            receipt = .refused(proposal, since: startNS, code: asks ? "review_required" : why.refusal ?? why.code,
                               message: asks ? "Ask the main assistant to request approval for this action." : why.message)
        } catch {
            receipt = .refused(proposal, since: startNS, code: "helper_action_failed", message: error.localizedDescription)
        }
        Self.log(String(format: "helper %@ ok=%@ refusal=%@ total=%.0fms", proposal.kind.rawValue, receipt.ok ? "true" : "false",
                        receipt.refusalCode ?? "none", receipt.elapsedMS))
        return (receipt, window)
    }

    private func helperReceipt(_ proposal: ValidatedActionProposal, window: inout ComputahWindowInfo?) async throws -> ComputahActionReceipt {
        let epoch = coordinator.stateEpoch, option = proposal.payload.option
        if preferences.guideOnly && proposal.kind.actsInApps { throw Self.refusal("guide_only", "Guide only is on. Explain or point instead.") }
        await waitWhileHeldForSpeech()
        guard isCurrent(epoch) else { throw Self.refusal("interrupted", "The user stopped the task.") }
        if coordinator.shouldRequireActionReview(kind: proposal.kind, payload: proposal.payload) { throw Self.needsReview("") }
        guard isLive, let client = computahClient else {
            return await activeDriver.execute(proposal: proposal, liveObservation: coordinator.latestObservation ?? proposal.sourceObservation, coordinator: coordinator)
        }
        let action = LiveAction(proposal, client: client, epoch: epoch)
        if action.usesPointer, let prompt = refusalOverPrompt(at: action.points) { throw prompt }
        let windows = try await client.listWindows()
        let found = action.usesPointer ? action.anchor.flatMap { topmostWindow(at: $0, in: windows) }
            : windows.first { $0.windowID == window?.windowID }
        guard let target = found else {
            throw action.usesPointer ? Self.refusal("no_target_window", "No actionable window found at that location.")
                : Self.refusal("no_focused_window", "Click the field or window you want to type into first.")
        }
        let (observation, _) = try await windowObservation(target, epoch: epoch, client: client)
        if action.isClick, let anchor = action.anchor, let name = await control(of: target, at: anchor)?.needsYes(picking: option) { throw Self.needsReview(name) }
        // It can't look in between the way the main task does.
        guard Self.stepsToPress(proposal.payload.hotkeyChord).count < 2 else {
            throw Self.refusal("one_at_a_time", "Send the keys before return, space or delete first, on their own.")
        }
        let payload = try await fittedToField(proposal.payload.mapped(to: action.points), of: proposal, in: target, at: action.anchor)
        guard isCurrent(epoch) else { throw Self.refusal("stale_epoch", "Session state changed.") }
        var delivery = Delivery(target: target, observation: observation, payload: payload, offSpace: reachableOffSpace(target),
                                point: action.usesPointer ? action.anchor : nil, inBackground: true)
        let receipt = try await afterAnotherLook(action, &delivery, sendInPlace(action, delivery))
        if receipt.ok {
            window = target
        } else {
            leases[target.windowID] = nil
            windowSnapshots[target.windowID] = nil
        }
        // Coming to the front would take the keyboard from the person.
        if ["background_unavailable", "blocked_key_chord"].contains(receipt.refusalCode) {
            throw Self.refusal("needs_front", "This step only works in front, and helpers stay in the background. Skip it and tell the main assistant with a label.")
        }
        return receipt
    }

    /// Practice mode: the in-process fixture driver acts on the practice window.
    private func executePracticeAction(_ proposal: ValidatedActionProposal) async {
        let epoch = coordinator.stateEpoch
        let liveObs = coordinator.latestObservation ?? proposal.sourceObservation
        let receipt = await activeDriver.execute(proposal: proposal, liveObservation: liveObs, coordinator: coordinator)
        guard isCurrent(epoch) else { return }
        let jpeg = latestFrameCGImage.flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0, maxSide: preferences.model.imageMaxSide, quality: 0.78) }
        publishFreshFixtureObservation(signature: "post-action-\(proposal.commandID)-\(receipt.ok)", jpegData: jpeg)
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch)
    }
}

extension ComputahActionReceipt {
    /// Why it was refused, for the model.
    var problem: String? {
        let why = [refusalCode, message].compactMap { $0 }.joined(separator: ": ")
        return ok || why.isEmpty ? nil : why
    }
}

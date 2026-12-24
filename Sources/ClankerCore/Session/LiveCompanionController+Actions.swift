import AppKit
import ApplicationServices
import Foundation

/// Running actions: picking the target window, executing through the driver, and replying with a fresh screen.
extension LiveCompanionController {
    /// A chord lowercased without spaces, with "cmd" and "ctrl" spelled short.
    nonisolated private static func normalizedChord(_ chord: String?) -> String? {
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

    /// The window id the driver reports as actually on top in a covered_target refusal.
    nonisolated static func coveringWindowID(_ message: String?) -> UInt64? {
        guard let message else { return nil }
        for pattern in [#"same-app window (\d+)"#, #"AXFocusedUIElement belongs to window (\d+)"#, #"covered by window Some\(\(\d+, (\d+)\)\)"#] {
            if let r = message.range(of: pattern, options: .regularExpression) {
                let digits = message[r].split(whereSeparator: { !$0.isNumber }).last
                if let digits, let id = UInt64(digits) { return id }
            }
        }
        return nil
    }

    private static let reobserveRefusals: Set<String> = ["stale_snapshot", "window_moved", "stale_element", "lease_revoked", "unknown_lease", "user_active"]

    /// Quiet-window backoff after a driver `user_active` refusal: exceeds the driver's 0.5 s
    /// keyboard quiet window while capping total wait so continuous human activity backs off cleanly.
    static var userActiveQuietSeconds: Double = 0.6
    static var userActiveMaxWaitSeconds: Double = 3.0
    static var userActivePollNS: UInt64 = 50_000_000

    /// Waits until the user leaves mouse/keyboard idle for `quietSeconds`, or returns `false`
    /// if the user stays active past `maxWaitSeconds` (or the session epoch changes).
    func waitForUserQuiet(
        epoch: UInt64,
        quietSeconds: Double? = nil,
        maxWaitSeconds: Double? = nil,
        pollNS: UInt64? = nil
    ) async -> Bool {
        let quiet = quietSeconds ?? Self.userActiveQuietSeconds
        let maxWait = maxWaitSeconds ?? Self.userActiveMaxWaitSeconds
        let poll = pollNS ?? Self.userActivePollNS
        let deadlineNS = LiveClock.monotonicNanoseconds() + UInt64(max(0, maxWait) * 1_000_000_000)
        while !Task.isCancelled && isCurrent(epoch) {
            if userIdleSeconds() >= quiet {
                return true
            }
            if LiveClock.monotonicNanoseconds() >= deadlineNS {
                return false
            }
            try? await Task.sleep(nanoseconds: poll)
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
        case "stale_input_context", "stale_snapshot", "stale_element", "window_moved", "target_moved_or_content_changed":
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
        case "screen_moved_on": return "The screen changed before that step could run."
        case "repeat_loop": return "That step kept doing nothing, so it stopped repeating it."
        default: return "That step didn't work."
        }
    }

    /// The control under `point` in an off-Space window's snapshot, as the element its action targets.
    /// Prefers real controls (buttons, links, fields, checkboxes) over the groups and text around them,
    /// then the smallest. Scrolling takes the smallest scrollable container instead.
    nonisolated static func offSpaceElement(at point: CGPoint, kind: CommandKind, in elements: [ComputahElementSummary]) -> ComputahElementSummary? {
        let under = elements.filter { $0.bounds?.contains(x: Double(point.x), y: Double(point.y)) ?? false }
        let role = { (e: ComputahElementSummary) in e.role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored) }
        let candidates: [ComputahElementSummary]
        switch kind {
        case .scroll:
            candidates = under.filter { $0.flags.contains("scrollable") || ["table", "outline", "list", "scrollarea", "webarea"].contains(role($0)) }
        case .click, .doubleClick, .rightClick:
            candidates = under.filter { $0.verbs.contains("click") }
        default:
            return nil
        }
        let controls: Set<String> = ["button", "link", "checkbox", "radiobutton", "textfield", "textarea", "searchfield", "combobox",
                                     "popupbutton", "menubutton", "menuitem", "tab", "disclosuretriangle", "slider", "cell", "row", "switch"]
        return candidates.min { a, b in
            let ca = controls.contains(role(a)) ? 0 : 1, cb = controls.contains(role(b)) ? 0 : 1
            return ca != cb ? ca < cb : (a.bounds?.area ?? .infinity) < (b.bounds?.area ?? .infinity)
        }
    }

    /// The window's snapshot from `epoch`, or a fresh lease-and-observe of it; either way cached for the next action.
    private func windowObservation(_ w: ComputahWindowInfo, epoch: UInt64,
                                   client: ComputahProcessClient) async throws -> (Observation, cached: Bool) {
        let cached = windowSnapshots[w.windowID].flatMap { $0.epoch == epoch ? $0 : nil }
        let obs: Observation
        if let cached { obs = cached } else { obs = try await observeWindow(w, client: client) }
        windowSnapshots[w.windowID] = obs
        return (obs, cached != nil)
    }

    /// `payload` as an element action when the window is off-Space; throws the driver error that says why it can't reach it.
    private func offSpacePayload(_ payload: CommandPayload, offSpace: Bool, proposal: ValidatedActionProposal,
                                 obs: Observation) throws -> CommandPayload {
        guard offSpace else { return payload }
        switch offSpacePayload(payload, kind: proposal.kind, point: proposal.targetPointCG, obs: obs) {
        case .success(let p):
            // The app can't be asked what is under a point over there; the window's own snapshot names it.
            if proposal.approvedByReview == nil, let el = obs.computahElements.first(where: { $0.elementToken == p.elementToken && p.elementToken != nil }),
               [.click, .doubleClick, .rightClick].contains(proposal.kind),
               ControlUnderPoint(role: el.role.hasPrefix("AX") ? el.role : "AX\(el.role)", name: el.label, frame: .zero, isControl: true).isConsequential {
                throw Self.needsReview(el.label)
            }
            return p
        case .failure(let err): throw ComputahClientError.driverError(err)
        }
    }

    private static func needsReview(_ name: String) -> ComputahClientError {
        .driverError(ComputahProtocolError(code: "needs_review", message: "This is “\(name)”, so nothing was clicked. "
            + "If the user asked for it, call the click tool here again with review naming the effect and destination."))
    }

    /// Turns a point action grounded on the off-Space window's screenshot into an element action on its
    /// snapshot `obs`, or names why it can't reach that window.
    private func offSpacePayload(_ payload: CommandPayload, kind: CommandKind, point: CGPoint?, obs: Observation) -> Result<CommandPayload, ComputahProtocolError> {
        func refuse(_ why: String) -> Result<CommandPayload, ComputahProtocolError> {
            .failure(ComputahProtocolError(code: "off_space", message: "\(why) The window is on another desktop.", refusal: "off_space"))
        }
        var out = payload
        out.activateTarget = false
        switch kind {
        case .text, .hotkey:
            guard kind == .text, let point else { return .success(out) }
            guard let field = obs.editableElement(atCGPoint: point) else { return refuse("No text field is at that point.") }
            out.elementToken = field.elementToken; out.elementID = field.elementID
            return .success(out)
        case .click, .doubleClick, .rightClick, .scroll:
            guard let point, let el = Self.offSpaceElement(at: point, kind: kind, in: obs.computahElements) else {
                return refuse(kind == .scroll ? "Nothing scrollable is at that point." : "No control is at that point.")
            }
            out.elementToken = el.elementToken; out.elementID = el.elementID
            return .success(out)
        default:
            return refuse("Dragging and hovering can't reach it.")
        }
    }

    /// Returns `focusedPID` when keyboard input targets a focused system overlay (such as Spotlight
    /// or Siri search at layer > 0) that has no actionable `layer == 0` window in `windows`.
    /// Routing directly to the overlay avoids leaking keystrokes into the underlying app window.
    nonisolated static func systemOverlayKeyboardPID(
        focusedPID: UInt32?,
        frontAppPID: UInt32?,
        ownPID: UInt32,
        windows: [ComputahWindowInfo],
        actionable: (ComputahWindowInfo) -> Bool,
        keysFollowFocus: Bool,
        hasWorkWindow: Bool
    ) -> UInt32? {
        guard let pid = focusedPID, pid != ownPID else { return nil }
        guard keysFollowFocus || (!hasWorkWindow && pid != frontAppPID) else { return nil }
        let hasLayer0Window = windows.contains { $0.pid == pid && $0.layer == 0 && actionable($0) }
        return hasLayer0Window ? nil : pid
    }

    /// Runs one pointer or keyboard action: map the point through the screenshot it was grounded on,
    /// pick the window on top there (or the focused window for keys), lease and observe it, act with the
    /// foreground lock held for this action only, then reply with a fresh screenshot.
    private func executeLiveAction(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            .refused(proposal, since: startNS, code: code, message: message)
        }
        let priorBlock = dialogBlock
        clearDialogWait()
        let source = proposal.sourceObservation
        let pointsCG = proposal.payload.points.map { source.transform.normalizedToCGDesktop($0) }
        let usesPointer = proposal.usesPointer
        let step = Self.stepSignature(proposal, pointsCG: pointsCG)
        let before = lastScreenGrid
        if loopGuard.isLoop(step, on: before, revision: coordinator.steeringRevision) {
            if priorBlock?.blocked == true { dialogBlock = priorBlock }
            let receipt = refused("repeat_loop", "This exact step already left the screen unchanged \(ActionLoopGuard.limit) times, so it was not sent again. "
                + "Use a different control, key or approach, or tell the user what is blocking.")
            return await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, before: before, step: step)
        }
        var receipt: ComputahActionReceipt
        var baseline: ActionBaseline?
        var opensMenu = false
        var actedOnSystemOverlay = false
        var landedOn: String?
        do {
            // An earlier action may have changed the screen since this one was issued.
            guard let latest = coordinator.latestObservation, source.matchesLiveTarget(latest) else {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "stale_input_context", message: "The screen changed after this action was issued; use the new screenshot."))
            }
            let aim = aims.removeValue(forKey: proposal.toolCallID)
            if usesPointer, let spot = proposal.payload.points.first, await movedAway(from: spot, in: source, aim: aim, at: pointsCG.first) {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "screen_moved_on", message: "An earlier action in this reply changed what is at this point, so nothing was sent. Aim again from the new screenshot."))
            }
            if usesPointer, let refusal = refusalOverPrompt(at: pointsCG) { throw ComputahClientError.driverError(refusal) }
            let windows = try await client.listWindows()
            let tList = LiveClock.elapsedMilliseconds(since: startNS)
            let anchor = proposal.kind == .drag ? pointsCG.first : proposal.targetPointCG
            let systemChord = proposal.kind == .hotkey && Self.isSystemChord(proposal.payload.hotkeyChord)
            if systemChord && !preferences.preferForegroundControl {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "foreground_disabled", message: "System shortcuts require Take focus for actions."))
            }
            // Spaces switch on the display under the pointer: put it on the display Terra is looking at.
            if systemChord, Self.isSpacesChord(proposal.payload.hotkeyChord), let shown = shownDisplayID,
               let bounds = cachedDisplays.first(where: { $0.displayID == shown })?.bounds.cgRect,
               !bounds.contains(currentPointer?() ?? .zero) {
                movePointer?(CGPoint(x: bounds.midX, y: bounds.midY))
            }
            // Typing and app shortcuts go to the window the agent last worked in (delivered in the
            // background, whatever has the user's focus); system shortcuts go to the real focus.
            // A dialog the work app opened (Save, Open, an alert) sits in front of its window: keys go there.
            let workWindow = workWindow(in: windows)
            // Grounded on the off-Space window's own screenshot: act on that window, never on whatever
            // window sits at the same coordinates on the user's current desktop.
            let groundedOffSpace = source.snapshotID.hasPrefix(Self.offSpacePrefix)
            let offSpaceTarget = groundedOffSpace ? windows.first { $0.windowID == source.windowID && reachableOffSpace($0) } : nil
            if groundedOffSpace, offSpaceTarget == nil {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "stale_input_context", message: "That window is back on screen or gone; use the new screenshot."))
            }
            // Never type into whatever the user happens to have focused: keys go to the agent's work
            // window, or follow focus only right after the agent itself moved it with a system shortcut.
            if !usesPointer, !systemChord, proposal.toolCallID != instantCallID, keysFollowFocus, let before = focusBeforeChord, systemFocusedPID?() == before {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "focus_unchanged", message: "Focus didn't move after the shortcut; check the screenshot before typing."))
            }
            if systemChord { focusBeforeChord = systemFocusedPID?() }
            let overlayPID: UInt32? = (!usesPointer && !systemChord && proposal.toolCallID != instantCallID && offSpaceTarget == nil)
                ? Self.systemOverlayKeyboardPID(
                    focusedPID: systemFocusedPID?(),
                    frontAppPID: frontAppPID(),
                    ownPID: UInt32(ProcessInfo.processInfo.processIdentifier),
                    windows: windows,
                    actionable: actionable,
                    keysFollowFocus: keysFollowFocus,
                    hasWorkWindow: workWindow != nil
                )
                : nil
            let changedTarget = ComputahClientError.driverError(ComputahProtocolError(
                code: "target_moved_or_content_changed", message: "The window changed while the user was deciding, so nothing was pressed or sent yet. If the new screenshot still shows what they approved, do it again now with the same review."))
            if let overlayPID {
                guard proposal.approvedByReview == nil else { throw changedTarget }
                actedOnSystemOverlay = true
                guard preferences.preferForegroundControl else {
                    throw ComputahClientError.driverError(ComputahProtocolError(
                        code: "foreground_disabled", message: "System search requires Take focus for actions."))
                }
                let focusedPIDProvider: @MainActor () -> UInt32? = { [weak self] in self?.systemFocusedPID?() }
                receipt = await SystemOverlayKeyboard.deliver(
                    proposal: proposal,
                    expectedPID: overlayPID,
                    startNS: startNS,
                    focusedPIDProvider: focusedPIDProvider
                )
                if receipt.ok {
                    keyboardTarget = nil
                    keysFollowFocus = true
                    focusBeforeChord = nil
                } else {
                    Self.log("refused \(receipt.refusalCode ?? "unknown")")
                }
                let charCount = proposal.payload.text?.count ?? 0
                Self.log(String(format: "%@%@ overlay pid=%u list=%.0fms total=%.0fms ok=%@ %@ chars=%d",
                                proposal.kind.rawValue, proposal.payload.hotkeyChord.map { " " + $0 } ?? "",
                                overlayPID, tList, LiveClock.elapsedMilliseconds(since: startNS),
                                receipt.ok ? "true" : "false", receipt.refusalCode ?? "", charCount))
            } else {
            let target: ComputahWindowInfo?
            if proposal.toolCallID == instantCallID, proposal.kind == .hotkey {
                let visible = windows.filter { $0.bounds.cgRect.intersects(source.windowBoundsCG) }
                target = offSpaceTarget ?? focusedWindow(in: visible)
            } else {
                target = (systemChord ? nil : offSpaceTarget) ?? (usesPointer
                    ? anchor.flatMap { topmostWindow(at: $0, in: windows) }
                    : (systemChord || keysFollowFocus ? focusedWindow(in: windows) : workWindow))
            }
            if let target {
                let reviewed = proposal.approvedByReview != nil
                let isClick = [.click, .doubleClick, .rightClick].contains(proposal.kind)
                let offSpace = reachableOffSpace(target)
                let checksWebPage = [.click, .doubleClick, .hotkey].contains(proposal.kind)
                    || (proposal.kind == .text && proposal.payload.submitAfterTyping)
                var windowObs: Observation
                let cached: Bool
                if reviewed {
                    baseline = offSpace ? nil : await actionBaseline(for: target, checkWebPage: checksWebPage)
                    guard isCurrent(epoch) else { return }
                    guard let checked = try await reviewedObservation(source, to: target, at: usesPointer ? anchor : nil, client: client)
                    else { throw changedTarget }
                    windowObs = checked
                    windowSnapshots[target.windowID] = checked
                    cached = false
                } else {
                    (windowObs, cached) = try await windowObservation(target, epoch: epoch, client: client)
                }
                let tObserve = LiveClock.elapsedMilliseconds(since: startNS)
                guard isCurrent(epoch) else { return }
                var nudged: CGPoint?, pressed: ControlUnderPoint?
                if isClick, !offSpace, let anchor, let controlAt {
                    let pid = target.pid
                    (nudged, pressed) = await Task.detached {
                        ControlUnderPoint.aim(anchor) { controlAt(pid, $0) }
                    }.value
                    guard isCurrent(epoch) else { return }
                    opensMenu = proposal.payload.option == nil && ["AXPopUpButton", "AXMenuButton"].contains(pressed?.role)
                    landedOn = pressed?.inWords
                    // A web page's list opens as a menu that can't be read or clicked from here. The words are enough.
                    let hint = "\(coordinator.steeringRevision) \(step)"
                    if opensMenu, let pressed, pressed.answersLate, !pressed.value.isEmpty, dropdownHint != hint {
                        dropdownHint = hint
                        throw ComputahClientError.driverError(ComputahProtocolError(code: "dropdown", message: "\(pressed.inWords ?? "That") is a dropdown, so it was not opened. "
                            + "Pick with choose X Y and the option's first words. Only if you can't tell what the options are, click it again to see them."))
                    }
                }
                if nudged != nil { Self.log("click nudged onto the control beside it") }
                var payload = proposal.payload.mapped(to: nudged.map { [$0] } ?? pointsCG)
                if proposal.kind == .text, let anchor {
                    payload.replacesField = await control(of: target, at: anchor)?.isFilledOneLineField == true
                    guard isCurrent(epoch) else { return }
                }
                payload.onFullScreenBar = isClick && pageWindow(under: target, in: windows) != nil
                let point = usesPointer ? nudged ?? proposal.targetPointCG : nil
                let background = offSpace || !preferences.preferForegroundControl
                if !reviewed, let pressed, pressed.isConsequential {
                    throw Self.needsReview(pressed.name)
                }
                let hasLineBreaks = proposal.kind == .text && payload.text?.contains(where: \.isNewline) == true
                let pressesReturn = proposal.kind == .hotkey ? LiveSessionCoordinator.pressesReturn(payload.hotkeyChord)
                    : proposal.kind == .text && payload.submitAfterTyping
                if pressesReturn && !reviewed || hasLineBreaks, let focusedField {
                    let pid = target.pid
                    let field = proposal.kind == .text && anchor != nil ? await control(of: target, at: anchor!)
                        : await Task.detached { focusedField(pid) }.value
                    guard isCurrent(epoch) else { return }
                    let sends = field.map { LiveSessionCoordinator.returnSends(from: $0.name) } ?? false
                    payload.softLineBreaks = sends && hasLineBreaks
                    // An empty box has nothing to send.
                    if let field, sends, pressesReturn, !reviewed, proposal.kind == .text || !field.value.isEmpty {
                        throw ComputahClientError.driverError(ComputahProtocolError(code: "needs_review", message: "Return in “\(field.name.prefix(40))” may send it, "
                            + "so \(proposal.kind == .text ? "nothing was typed" : "it was not pressed"). If the user asked to send, call the key tool with return and review naming the message and who gets it."))
                    }
                }
                if firstInput?.frameID != source.frameID { firstInput = (source.frameID, LiveClock.monotonicNanoseconds()) }
                func run(on obs: Observation, _ payload: CommandPayload, background: Bool) async -> ComputahActionReceipt {
                    await client.execute(proposal: proposal.regrounded(on: obs, payload: payload, targetPointCG: point, stayInBackground: background),
                                         liveObservation: obs, coordinator: coordinator)
                }
                if !reviewed && !offSpace { baseline = await actionBaseline(for: target, checkWebPage: checksWebPage) }
                guard isCurrent(epoch) else { return }
                receipt = await run(on: windowObs, try offSpacePayload(payload, offSpace: offSpace, proposal: proposal, obs: windowObs), background: background)
                // Helpers such as Siri's writing panel or an address bar's suggestions sit in front of the window without
                // being what is under the point or has the keyboard. The app says which window is. Nothing was sent, so
                // do it again without that one, until the next screenshot.
                let isHelper = receipt.refusalCode == "window_moved" ? !usesPointer
                    : receipt.refusalCode == "covered_target" && Self.coveringWindowID(receipt.message) != nil
                if !receipt.ok, !reviewed, isHelper, target.title.isEmpty, isCurrent(epoch),
                   !isPassedOver(target.windowID) {
                    passedOver = (source.frameID, (passedOver.frameID == source.frameID ? passedOver.windows : []).union([target.windowID]))
                    return await executeLiveAction(proposal)
                }
                var acted = target
                // A review covers one attempt. A refusal cannot transfer that decision to
                // a different window, a new snapshot or a foreground retry.
                let mayRetarget = !reviewed
                if mayRetarget, !receipt.ok, Self.reobserveRefusals.contains(receipt.refusalCode ?? ""), isCurrent(epoch) {
                    let shouldRetry = receipt.refusalCode == "user_active"
                        ? await waitForUserQuiet(epoch: epoch)
                        : true
                    if shouldRetry, isCurrent(epoch) {
                        windowObs = try await observeWindow(target, client: client)
                        windowSnapshots[target.windowID] = windowObs
                        receipt = await run(on: windowObs, try offSpacePayload(payload, offSpace: offSpace, proposal: proposal, obs: windowObs), background: background)
                    }
                }
                if mayRetarget, !receipt.ok, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch),
                   let topID = Self.coveringWindowID(receipt.message), topID != target.windowID,
                   proposal.kind != .text, proposal.kind != .hotkey, let anchor,
                   let top = coveringPointerWindow(topID, at: anchor, in: windows) {
                    // Only an unreviewed pointer action can follow the covering window.
                    let topObs = try await observeWindow(top, client: client)
                    windowSnapshots[top.windowID] = topObs
                    receipt = await run(on: topObs, payload, background: !preferences.preferForegroundControl)
                    acted = top
                }
                if mayRetarget, !receipt.ok, preferences.preferForegroundControl, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch), usesPointer {
                    // Another app's window overlaps the target: bring the target's app forward for this one click.
                    var raised = payload
                    raised.activateTarget = true
                    receipt = await run(on: windowObs, raised, background: false)
                    acted = target
                }
                guard isCurrent(epoch) else { return }
                if receipt.refusalCode == "window_moved", isClick, target.title.isEmpty {
                    receipt = refused("menu_open", "An open menu can't be clicked. Press escape, then use choose on its control, or the arrow keys and return.")
                }
                if !receipt.ok {
                    Self.log("refused \(receipt.refusalCode ?? "unknown")")
                    leases[target.windowID] = nil
                    windowSnapshots[target.windowID] = nil
                }
                if receipt.ok {
                    // A system shortcut moves focus somewhere new (search, another app); keys follow focus
                    // until the agent clicks somewhere, which makes that window the work window.
                    if systemChord { keyboardTarget = nil; keysFollowFocus = true }
                    else if usesPointer { keyboardTarget = pageWindow(under: acted, in: windows) ?? acted; keysFollowFocus = false; followWorkWindow = true }
                }
                if autoRecover, !offSpace, !systemChord, isCurrent(epoch),
                   proposal.kind == .click || proposal.kind == .hotkey {
                    dialogBlock = dialogCandidate(for: acted, in: windows, prior: priorBlock,
                                                  epoch: epoch, call: proposal.toolCallID)
                }
                Self.log(String(format: "%@%@ pid=%u wid=%llu list=%.0fms observe=%.0fms%@ total=%.0fms ok=%@ %@ chars=%d",
                                proposal.kind.rawValue, proposal.payload.hotkeyChord.map { " " + $0 } ?? "",
                                acted.pid, acted.windowID, tList, tObserve - tList, cached ? "(cached)" : "",
                                LiveClock.elapsedMilliseconds(since: startNS), receipt.ok ? "true" : "false",
                                receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))
            } else if usesPointer {
                receipt = refused("no_window_at_point", "No app window owns this point. Use open for a Dock app, the menu line of act for a menu command, or open Finder for desktop files. Moving the overlay cannot reveal the Dock.")
            } else {
                receipt = refused("no_focused_window", "Click the field or window you want to type into first.")
            }
            }
        } catch let ComputahClientError.driverError(err) {
            receipt = refused(err.refusal ?? err.code, err.message)
        } catch {
            receipt = refused("driver_error", error.localizedDescription)
        }
        guard isCurrent(epoch) else { return }
        let doneNS = LiveClock.monotonicNanoseconds()
        if receipt.ok { lastInput = (source.frameID, doneNS) }
        // Wait for what the action set off to show before its screenshot. An action with more following in the
        // same reply gets no screenshot, and an off-Space window has no live baseline: those keep a short pause.
        var settleNS: UInt64 = 0
        let later = screenshotLastActionOnly && receipt.ok ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: proposal.toolCallID, all: false) ?? [] : []
        // What comes next was planned on this having worked: Return after text that isn't in the field, or typing
        // into an app that search has only started to open, or into a menu that isn't up yet. Look again first.
        let missed = proposal.kind == .text && receipt.readBackDiffers
        let opening = opensMenu || actedOnSystemOverlay && (proposal.payload.submitAfterTyping
            || ["return", "enter"].contains { Self.normalizedChord(proposal.payload.hotkeyChord)?.hasSuffix($0) == true })
        let screenshotFollows = later.isEmpty || missed || opening
        var observedChange = false
        if let baseline, receipt.ok, screenshotFollows, isCurrent(epoch) {
            observedChange = await awaitActionOutcome(baseline, doneNS: doneNS, epoch: epoch, click: usesPointer && proposal.kind != .scroll)
            guard isCurrent(epoch) else { return }
        } else {
            settleNS = [.click, .doubleClick, .rightClick, .drag].contains(proposal.kind) ? 30_000_000 : 18_000_000
            try? await Task.sleep(nanoseconds: settleNS)
        }
        // Background input leaves focus where it was; only a system shortcut, overlay submit/hotkey, or focus click moves it.
        let movesFocus = (proposal.kind == .hotkey && Self.isSystemChord(proposal.payload.hotkeyChord))
            || proposal.payload.activateTarget
            || (actedOnSystemOverlay && (proposal.kind == .hotkey || proposal.payload.submitAfterTyping))
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok && movesFocus, doneNS: doneNS,
                              minFrameNS: settleNS == 0 ? 0 : doneNS + settleNS, before: before, step: step, kind: proposal.kind.rawValue,
                              observedChange: observedChange, landedOn: landedOn, endsReply: missed || opening)
    }

    /// How long an action gets to show its effect before the next one in the same reply aims.
    static var settleBeforeAimNS: UInt64 = 100_000_000

    /// Several actions can be aimed from one screenshot. Once the first has run, the next goes ahead only if its
    /// target still looks the way it did: a menu that opened or a list that moved would take the click instead.
    /// A highlight or a focus ring beside it changes the picture and moves nothing, so the app has the last word: the
    /// same control in the same place is still the target.
    private func movedAway(from spot: CGPoint, in source: Observation, aim: Task<(control: ControlUnderPoint, readNS: UInt64)?, Never>?, at point: CGPoint?) async -> Bool {
        guard let last = lastInput, last.frameID == source.frameID,
              let seen = reviewScenes.last(where: { $0.frameID == source.frameID })?.grid else { return false }
        let ready = last.doneNS + Self.settleBeforeAimNS, now = LiveClock.monotonicNanoseconds()
        if ready > now { try? await Task.sleep(nanoseconds: ready - now) }
        guard let shot = try? await captureScreen(source.transform.displayID, minFrameNS: last.doneNS), let grid = LumaGrid(jpeg: shot.jpegData) else { return true }
        guard !seen.matches(grid, around: spot) else { return false }
        guard let before = await aim?.value, let first = firstInput, first.frameID == source.frameID, before.readNS < first.startNS,
              let point, let pid = systemWindowAt?(point)?.pid, let controlAt,
              let now = await Task.detached(operation: { ControlUnderPoint.settled(point) { controlAt(pid, $0) } }).value else { return true }
        return !now.isSame(as: before.control)
    }

    /// Reads what a line of a script aims at while the screen still is as the model saw it.
    private func noteAim(_ proposal: ValidatedActionProposal) {
        guard isLive, proposal.usesPointer, firstInput?.frameID != proposal.sourceObservation.frameID, let controlAt,
              let point = proposal.targetPointCG, let pid = systemWindowAt?(point)?.pid else { return }
        if aims.count > 60 { aims.removeAll() }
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
                p.scrollAmount.map { "\($0)" } ?? "", p.heldKey ?? ""].joined(separator: "|")
    }

    /// The tool output for a step: whether it worked, whether the screen changed, and whether it is looping.
    nonisolated static func stepJSON(_ receipt: ComputahActionReceipt, changed: Bool?, repeats: Int, kind: String? = nil, landedOn: String? = nil) -> String {
        var obj: [String: Any] = ["ok": receipt.ok]
        let error = receipt.ok ? nil : [receipt.refusalCode, receipt.message].compactMap { $0 }.joined(separator: ": ")
        if let error, !error.isEmpty { obj["error"] = error }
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
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":\(receipt.ok)}"
    }

    /// `look(display)`: switch which display Terra sees; later actions map through that display.
    func executeLook(_ proposal: ValidatedActionProposal) async {
        let epoch = coordinator.stateEpoch
        await refreshDisplays()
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
        lastReceipt = receipt
        onActionReceipt?(receipt)
        let json = Self.json(ok: receipt.ok, error: receipt.ok ? nil : [receipt.refusalCode, receipt.message].compactMap { $0 }.joined(separator: ": "))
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
        let later = (screenshotLastActionOnly || receipt.refusalCode == "interrupted") ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: callID, all: !receipt.ok || endsReply) ?? [] : []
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
            reply(callID, json, frame: capturePipeline.mailbox.peekLatest())
        }
        refreshUIState()
    }

    nonisolated static func json(ok: Bool, error: String? = nil) -> String {
        var obj: [String: Any] = ["ok": ok]
        if let error, !error.isEmpty { obj["error"] = error }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":\(ok)}"
    }

    /// Sends a tool result to Terra unless Stop or a takeover happened since.
    func reply(_ callID: String?, _ json: String, obs: Observation? = nil, frame: CapturedFrame? = nil) {
        guard !stoppedByUser, let callID, let obs = obs ?? coordinator.latestObservation else { return }
        markFirstActionDone()
        let adapter = modelAdapter
        let rev = coordinator.steeringRevision, dispGen = coordinator.displayGeneration, ns = coordinator.connectionNamespace
        let epoch = coordinator.stateEpoch
        trackTask { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            await adapter.submitToolOutput(callID: callID, outputJSON: json, postActionFrame: frame, observation: obs,
                                           steeringRevision: rev, displayGeneration: dispGen, connectionNamespace: ns)
        }
    }

    func waitThenReply(_ cmd: ActivePreviewCommand) async {
        let epoch = coordinator.stateEpoch
        let callID = cmd.payload.toolCallID ?? cmd.commandID
        let start = LiveClock.monotonicNanoseconds()
        let seconds = Double(max(0, cmd.payload.durationMS ?? 1_000)) / 1_000
        let delay = Task { @MainActor [weak self] () -> Void in await self?.waitForScreen(upTo: seconds) }
        requestedDelay = delay
        await withTaskCancellationHandler { await delay.value } onCancel: { delay.cancel() }
        if requestedDelay == delay { requestedDelay = nil }
        guard isCurrent(epoch) else { return }
        if delay.isCancelled {
            let receipt = ComputahActionReceipt(ok: false, commandID: cmd.commandID, toolCallID: callID,
                method: "wait", elapsedMS: LiveClock.elapsedMilliseconds(since: start),
                refusalCode: "interrupted", message: "User changed the instruction. Re-evaluate before acting.")
            return await replyWithScreen(receipt, callID: callID, epoch: epoch)
        }
        guard isCurrent(epoch) else { return }
        let elapsed = LiveClock.elapsedMilliseconds(since: start)
        Self.log(String(format: "wait asked=%.0fms took=%.0fms", seconds * 1_000, elapsed))
        let receipt = ComputahActionReceipt(ok: true, commandID: cmd.commandID, toolCallID: callID, method: "wait", elapsedMS: elapsed)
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
            guard let since = changedAt, waited() - since >= Self.loadedStillSec else { continue }
            let read = screen.readPage
            if await Task.detached(operation: { read?()?.busy != true }).value { return }
        }
    }

    static let longestLoadingWaitSec = 5.0
    static let loadedStillSec = 0.4

    /// Runs `body` after every earlier action, confirm, look and wait. If a confirm queued ahead of it
    /// is not approved, `body` is refused instead: Terra issued it before it could see the outcome.
    func inOrder(_ callID: String, _ body: @escaping @MainActor () async -> Void) {
        let previous = actionTail
        let denialsAtIssue = confirmDenials
        let correctionsAtIssue = speechCorrections
        actionTail = trackTask { [weak self] in
            await previous?.value
            await self?.waitWhileHeldForSpeech()
            guard let self, !self.stoppedByUser, !Task.isCancelled else { return }
            if self.speechCorrections != correctionsAtIssue {
                return self.reply(callID, Self.json(ok: false, error: "changed_by_user: not done. The user corrected the task first; follow their newest words"))
            }
            if self.confirmDenials != denialsAtIssue {
                return self.reply(callID, Self.json(ok: false, error: "not_confirmed: the confirm before this action was not approved"))
            }
            if self.skippedCallIDs.remove(callID) != nil {
                return self.reply(callID, Self.json(ok: false, error: "skipped: not done. An earlier action in this reply needs a look first"))
            }
            self.actionsRunning += 1
            self.updatePhase()
            await body()
            self.actionsRunning -= 1
            self.updatePhase()
        }
    }

    func execute(_ proposal: ValidatedActionProposal) {
        guard !stoppedByUser else { return }
        noteAim(proposal)
        lastVoiceSubmit?.hasVisibleAction = true
        inOrder(proposal.toolCallID) { [weak self] in
            guard let self else { return }
            await (self.isLive ? self.executeLiveAction(proposal) : self.executePracticeAction(proposal))
        }
    }

    /// Executes one helper action with proper window-lease acquisition in live mode (avoiding
    /// `missingLease` on display-only observations), or directly through the fixture driver in practice mode.
    internal func executeHelperAction(
        proposal: ValidatedActionProposal,
        pointsCG: [CGPoint],
        workWindow: ComputahWindowInfo? = nil
    ) async -> (receipt: ComputahActionReceipt, window: ComputahWindowInfo?) {
        var window = workWindow
        let receipt = await helperReceipt(proposal, pointsCG: pointsCG, window: &window)
        return (receipt, window)
    }

    /// `window` is the one the helper last clicked. Its keys go there and nowhere else: what has the focus is usually
    /// what the person is typing in.
    private func helperReceipt(_ proposal: ValidatedActionProposal, pointsCG: [CGPoint], window: inout ComputahWindowInfo?) async -> ComputahActionReceipt {
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            .refused(proposal, since: startNS, code: code, message: message)
        }
        if preferences.guideOnly && (proposal.kind.injectsOSInput || proposal.kind == .openApp) {
            return refused("guide_only", "Guide only is on. Explain or point instead.")
        }
        await waitWhileHeldForSpeech()
        guard isCurrent(epoch) else { return refused("interrupted", "The user stopped the task.") }
        if coordinator.shouldRequireActionReview(kind: proposal.kind, payload: proposal.payload) {
            return refused("review_required", "Ask the main assistant to request approval for this action.")
        }
        guard isLive, let client = computahClient else {
            let liveObs = coordinator.latestObservation ?? proposal.sourceObservation
            return await activeDriver.execute(proposal: proposal, liveObservation: liveObs, coordinator: coordinator)
        }
        do {
            if proposal.usesPointer, let refusal = refusalOverPrompt(at: pointsCG) { return refused(refusal.code, refusal.message) }
            let windows = try await client.listWindows()
            let usesPointer = proposal.usesPointer
            let anchor = proposal.kind == .drag ? pointsCG.first : proposal.targetPointCG
            let target = usesPointer
                ? anchor.flatMap { topmostWindow(at: $0, in: windows) }
                : windows.first { $0.windowID == window?.windowID }
            guard let target else {
                return usesPointer ? refused("no_target_window", "No actionable window found at that location.")
                    : refused("no_focused_window", "Click the field or window you want to type into first.")
            }
            var (windowObs, _) = try await windowObservation(target, epoch: epoch, client: client)
            guard isCurrent(epoch) else { return refused("stale_epoch", "Session state changed.") }
            if [.click, .doubleClick, .rightClick].contains(proposal.kind), let anchor,
               await control(of: target, at: anchor)?.isConsequential == true {
                return refused("review_required", "Ask the main assistant to request approval for this action.")
            }
            let offSpace = reachableOffSpace(target)
            let finalPayload: CommandPayload
            do {
                finalPayload = try offSpacePayload(proposal.payload.mapped(to: pointsCG), offSpace: offSpace, proposal: proposal, obs: windowObs)
            } catch let ComputahClientError.driverError(err) {
                return refused(err.code, err.message)
            }
            let point = usesPointer ? proposal.targetPointCG : nil
            var receipt = await client.execute(
                proposal: proposal.regrounded(on: windowObs, payload: finalPayload, targetPointCG: point, stayInBackground: offSpace),
                liveObservation: windowObs, coordinator: coordinator)
            if !receipt.ok, Self.reobserveRefusals.contains(receipt.refusalCode ?? ""), isCurrent(epoch) {
                let shouldRetry = receipt.refusalCode == "user_active"
                    ? await waitForUserQuiet(epoch: epoch)
                    : true
                if shouldRetry, isCurrent(epoch) {
                    windowObs = try await observeWindow(target, client: client)
                    windowSnapshots[target.windowID] = windowObs
                    let retry = proposal.regrounded(on: windowObs, payload: finalPayload, targetPointCG: point,
                                                    stayInBackground: offSpace, validatedAtMonotonicNS: LiveClock.monotonicNanoseconds())
                    receipt = await client.execute(proposal: retry, liveObservation: windowObs, coordinator: coordinator)
                }
            }
            if receipt.ok { window = target }
            return receipt
        } catch {
            return refused("helper_action_failed", error.localizedDescription)
        }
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

private extension CommandPayload {
    /// This payload with its points already mapped to global desktop coordinates.
    func mapped(to pointsCG: [CGPoint]) -> CommandPayload {
        var p = self
        p.points = pointsCG
        p.normalizedCoordinates = false
        return p
    }
}

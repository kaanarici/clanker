import AppKit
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
    public var agentWorkPID: UInt32? { keyboardTarget?.pid }

    /// Shortcuts that act on the system rather than an app: open search, switch apps or Spaces.
    nonisolated static func isSystemChord(_ chord: String?) -> Bool {
        guard let c = normalizedChord(chord) else { return false }
        return c == "cmd+space" || spacesChords.contains(c)
    }

    /// The window id the driver reports as actually on top in a covered_target refusal.
    nonisolated static func coveringWindowID(_ message: String?) -> UInt64? {
        guard let message else { return nil }
        for pattern in [#"same-app window (\d+)"#, #"covered by window Some\(\(\d+, (\d+)\)\)"#] {
            if let r = message.range(of: pattern, options: .regularExpression) {
                let digits = message[r].split(whereSeparator: { !$0.isNumber }).last
                if let digits, let id = UInt64(digits) { return id }
            }
        }
        return nil
    }

    private static let reobserveRefusals: Set<String> = ["stale_snapshot", "window_moved", "stale_element", "lease_revoked", "unknown_lease", "user_active"]

    /// Plain words for a refusal code, for the person rather than the model.
    nonisolated static func plainProblem(_ code: String?) -> String {
        switch code ?? "" {
        case "foreground_disabled": return "Turn on Take focus for actions to use this shortcut."
        case "covered_target": return "That window is covered by another window."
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
        case .success(let p): return p
        case .failure(let err): throw ComputahClientError.driverError(err)
        }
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
        let source = proposal.sourceObservation
        let pointsCG = proposal.payload.points.map { source.transform.normalizedToCGDesktop($0) }
        let usesPointer = proposal.usesPointer
        var receipt: ComputahActionReceipt
        do {
            // An earlier action may have changed the screen since this one was issued.
            guard let latest = coordinator.latestObservation, source.matchesLiveTarget(latest) else {
                throw ComputahClientError.driverError(ComputahProtocolError(
                    code: "stale_input_context", message: "The screen changed after this action was issued; use the new screenshot."))
            }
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
            let workWindow = keyboardTarget.flatMap { kt -> ComputahWindowInfo? in
                guard let i = windows.firstIndex(where: { $0.windowID == kt.windowID && (actionable($0) || reachableOffSpace($0)) }) else { return nil }
                return windows[..<i].first { $0.pid == kt.pid && $0.layer == 0 && actionable($0) } ?? windows[i]
            }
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
                // Snapshots from before a Stop, takeover or display change belong to a dead epoch and lease.
                var (windowObs, cached) = try await windowObservation(target, epoch: coordinator.stateEpoch, client: client)
                let tObserve = LiveClock.elapsedMilliseconds(since: startNS)
                guard isCurrent(epoch) else { return }
                let payload = proposal.payload.mapped(to: pointsCG)
                let offSpace = reachableOffSpace(target)
                let point = usesPointer ? proposal.targetPointCG : nil
                let background = offSpace || !preferences.preferForegroundControl
                func run(on obs: Observation, _ payload: CommandPayload, background: Bool) async -> ComputahActionReceipt {
                    await client.execute(proposal: proposal.regrounded(on: obs, payload: payload, targetPointCG: point, stayInBackground: background),
                                         liveObservation: obs, coordinator: coordinator)
                }
                receipt = await run(on: windowObs, try offSpacePayload(payload, offSpace: offSpace, proposal: proposal, obs: windowObs), background: background)
                var acted = target
                if !receipt.ok, Self.reobserveRefusals.contains(receipt.refusalCode ?? ""), isCurrent(epoch) {
                    windowObs = try await observeWindow(target, client: client)
                    windowSnapshots[target.windowID] = windowObs
                    receipt = await run(on: windowObs, try offSpacePayload(payload, offSpace: offSpace, proposal: proposal, obs: windowObs), background: background)
                }
                if !receipt.ok, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch),
                   let topID = Self.coveringWindowID(receipt.message), topID != target.windowID,
                   let top = windows.first(where: { $0.windowID == topID && actionable($0) }) {
                    // The driver saw a different window on top (overlapping windows): act on that one.
                    let topObs = try await observeWindow(top, client: client)
                    windowSnapshots[top.windowID] = topObs
                    receipt = await run(on: topObs, payload, background: !preferences.preferForegroundControl)
                    acted = top
                }
                if !receipt.ok, preferences.preferForegroundControl, !offSpace, receipt.refusalCode == "covered_target", isCurrent(epoch), usesPointer {
                    // Another app's window overlaps the target: bring the target's app forward for this one click.
                    var raised = payload
                    raised.activateTarget = true
                    receipt = await run(on: windowObs, raised, background: false)
                    acted = target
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
                    else if usesPointer { keyboardTarget = acted; keysFollowFocus = false; followWorkWindow = true }
                }
                Self.log(String(format: "%@%@ pid=%u wid=%llu list=%.0fms observe=%.0fms%@ total=%.0fms ok=%@ %@ chars=%d",
                                proposal.kind.rawValue, proposal.payload.hotkeyChord.map { " " + $0 } ?? "",
                                target.pid, target.windowID, tList, tObserve - tList, cached ? "(cached)" : "",
                                LiveClock.elapsedMilliseconds(since: startNS), receipt.ok ? "true" : "false",
                                receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))
            } else if usesPointer {
                receipt = refused("no_window_at_point", "No app window is under that point (menu bar, Dock and desktop are not clickable here). Use key instead.")
            } else {
                receipt = refused("no_focused_window", "Click the field or window you want to type into first.")
            }
        } catch let ComputahClientError.driverError(err) {
            receipt = refused(err.refusal ?? err.code, err.message)
        } catch {
            receipt = refused("driver_error", error.localizedDescription)
        }
        guard isCurrent(epoch) else { return }
        let doneNS = LiveClock.monotonicNanoseconds()
        let settleNS: UInt64 = [.click, .doubleClick, .rightClick, .drag].contains(proposal.kind) ? 30_000_000 : 18_000_000
        try? await Task.sleep(nanoseconds: settleNS)
        // Background input leaves focus where it was; only a system shortcut or a focus click moves it.
        let movesFocus = proposal.kind == .hotkey && Self.isSystemChord(proposal.payload.hotkeyChord) || proposal.payload.activateTarget
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok && movesFocus, doneNS: doneNS,
                              minFrameNS: doneNS + settleNS, kind: proposal.kind.rawValue)
    }

    /// `open(app)`: launch or switch to an app and bring its front window forward through the driver,
    /// on whatever display or Space it is on. Keys then follow focus into it.
    func executeOpenApp(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        let name = (proposal.payload.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var receipt = ComputahActionReceipt(ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "open",
                                            elapsedMS: 0, refusalCode: "app_not_found", message: "No app named \(name).")
        if let pid = await launchApp?(name) {
            var window: ComputahWindowInfo?
            func usable(_ w: ComputahWindowInfo) -> Bool {
                w.pid == pid && w.layer == 0 && w.bounds.width > 90 && w.bounds.height > 90
            }
            for _ in 0..<24 {
                guard isCurrent(epoch) else { return }
                if frontAppPID() == pid, let front = systemFrontWindow?(pid), usable(front), actionable(front) {
                    window = front
                    break
                }
                let windows = (try? await client.listWindows()) ?? []
                // Windows on another desktop count too: bringing the app forward switches to that desktop.
                window = windows.first { usable($0) && actionable($0) }
                    ?? windows.first { usable($0) && reachableOffSpace($0) }
                if window != nil || !isCurrent(epoch) { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            var raised = false
            var openedWindow: ComputahWindowInfo?
            if let window, isCurrent(epoch) {
                let alreadyFrontOnScreen = actionable(window)
                    && (systemFocusedPID?() == pid || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(pid))
                if alreadyFrontOnScreen {
                    raised = true
                    openedWindow = window
                } else if let obs = try? await observeWindow(window, client: client), let lease = obs.leaseID,
                          let fg = try? await client.foreground(leaseID: lease, windowID: window.windowID, reason: "open_app", maxDurationMS: 2_000) {
                    _ = try? await client.endForeground(leaseID: lease, foregroundID: fg.foregroundID, reason: "open_app_done")
                    raised = true
                } else {
                    // A Space switch can finish after the driver's foreground request returns.
                    let landed = await Navigation.verify(pid: pid, valid: { self.isCurrent(epoch) },
                        focused: frontAppPID, window: { self.systemFrontWindow?(pid) }, attempts: 24)
                    guard isCurrent(epoch) else { return }
                    let refreshedWindows = (try? await client.listWindows()) ?? []
                    let onScreenNow = landed ?? refreshedWindows.first { usable($0) && actionable($0) }
                    let isFront = systemFocusedPID?() == pid
                        || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(pid)
                    if let onScreenNow, isFront || landed != nil {
                        raised = true
                        openedWindow = onScreenNow
                    }
                }
                if raised {
                    offSpaceWorkWindow = nil
                    windowSnapshots[window.windowID] = nil
                    let finalWindow: ComputahWindowInfo
                    if let known = openedWindow {
                        finalWindow = known
                    } else {
                        finalWindow = (try? await client.listWindows())?.first { $0.windowID == window.windowID } ?? window
                    }
                    keyboardTarget = finalWindow
                    // Immediately point Terra's view at the display holding the opened app so it never wastes a separate `look` turn.
                    if let ownerDisplay = ComputahWindowSelector.ownerDisplayID(for: finalWindow, displays: cachedDisplays) {
                        shownDisplayID = ownerDisplay
                    }
                }
            }
            if !raised {
                keyboardTarget = nil
            }
            keysFollowFocus = keyboardTarget == nil
            focusBeforeChord = nil
            receipt = ComputahActionReceipt(ok: raised, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "open",
                                            elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                                            refusalCode: raised ? nil : "no_window",
                                            message: raised ? nil : "\(name) is running but I could not verify its window. Do not cycle Spaces, send shortcuts to another app, or switch to another browser. Report the issue if the requested window is still absent.")
        }
        Self.log(String(format: "open ok=%@ total=%.0fms", receipt.ok ? "true" : "false", LiveClock.elapsedMilliseconds(since: startNS)))
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok)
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
                                 doneNS: UInt64 = LiveClock.monotonicNanoseconds(), minFrameNS: UInt64 = 0, kind: String? = nil) async {
        guard isCurrent(epoch) else { return }
        lastReceipt = receipt
        onActionReceipt?(receipt)
        let json = Self.json(ok: receipt.ok, error: receipt.ok ? nil : [receipt.refusalCode, receipt.message].compactMap { $0 }.joined(separator: ": "))
        if !receipt.ok {
            lastProblem = Self.plainProblem(receipt.refusalCode)
            if receipt.refusalCode == "permission_denied" { return pauseForPermission(.accessibilityOff) }
        }
        if callID == instantCallID {
            instantCallID = nil
            markFirstActionDone()
            finishTask()
            return
        }
        var step = StepTiming(kind: kind ?? receipt.method, actionMS: receipt.elapsedMS, doneNS: doneNS)
        step.actions = (pendingStep?.sentNS == nil ? pendingStep?.actions ?? 0 : 0) + 1
        // More actions follow in this reply: the screenshot waits for the last of them. A failure skips them.
        let later = (screenshotLastActionOnly || receipt.refusalCode == "interrupted") ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: callID) ?? [] : []
        guard isCurrent(epoch) else { return }
        if !later.isEmpty {
            if receipt.ok {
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
            reply(callID, json, obs: screen?.observation, frame: screen?.frame)
        } else {
            reply(callID, json, frame: capturePipeline.mailbox.peekLatest())
        }
        refreshUIState()
    }

    static func json(ok: Bool, error: String? = nil) -> String {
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
        let delay = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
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
        let receipt = ComputahActionReceipt(ok: true, commandID: cmd.commandID, toolCallID: callID, method: "wait", elapsedMS: elapsed)
        await replyWithScreen(receipt, callID: callID, epoch: epoch)
    }

    /// Runs `body` after every earlier action, confirm, look and wait. If a confirm queued ahead of it
    /// is not approved, `body` is refused instead: Terra issued it before it could see the outcome.
    func inOrder(_ callID: String, _ body: @escaping @MainActor () async -> Void) {
        let previous = actionTail
        let denialsAtIssue = confirmDenials
        actionTail = trackTask { [weak self] in
            await previous?.value
            guard let self, !self.stoppedByUser, !Task.isCancelled else { return }
            if self.confirmDenials != denialsAtIssue {
                return self.reply(callID, Self.json(ok: false, error: "not_confirmed: the confirm before this action was not approved"))
            }
            if self.skippedCallIDs.remove(callID) != nil {
                return self.reply(callID, Self.json(ok: false, error: "skipped: an earlier action in this reply failed"))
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
        pointsCG: [CGPoint]
    ) async -> ComputahActionReceipt {
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            .refused(proposal, since: startNS, code: code, message: message)
        }
        if preferences.guideOnly && (proposal.kind.injectsOSInput || proposal.kind == .openApp) {
            return refused("guide_only", "Guide only is on. Explain or point instead.")
        }
        if coordinator.shouldRequireActionReview(kind: proposal.kind, payload: proposal.payload) {
            return refused("review_required", "Ask the main assistant to request approval for this action.")
        }
        guard isLive, let client = computahClient else {
            let liveObs = coordinator.latestObservation ?? proposal.sourceObservation
            return await activeDriver.execute(proposal: proposal, liveObservation: liveObs, coordinator: coordinator)
        }
        do {
            let windows = try await client.listWindows()
            let usesPointer = proposal.usesPointer
            let anchor = proposal.kind == .drag ? pointsCG.first : proposal.targetPointCG
            let target = usesPointer
                ? anchor.flatMap { topmostWindow(at: $0, in: windows) }
                : focusedWindow(in: windows)
            guard let target else {
                return refused("no_target_window", "No actionable window found at that location.")
            }
            var (windowObs, _) = try await windowObservation(target, epoch: epoch, client: client)
            guard isCurrent(epoch) else { return refused("stale_epoch", "Session state changed.") }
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
                windowObs = try await observeWindow(target, client: client)
                windowSnapshots[target.windowID] = windowObs
                let retry = proposal.regrounded(on: windowObs, payload: finalPayload, targetPointCG: point,
                                                stayInBackground: offSpace, validatedAtMonotonicNS: LiveClock.monotonicNanoseconds())
                receipt = await client.execute(proposal: retry, liveObservation: windowObs, coordinator: coordinator)
            }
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

import AppKit
import Foundation

/// One pointer or keyboard action on its way to an app: what was asked for, and what is learned as it goes.
@MainActor
final class LiveAction {
    let proposal: ValidatedActionProposal
    let client: ComputahProcessClient
    let epoch: UInt64
    let startNS = LiveClock.monotonicNanoseconds()
    /// Its points on the desktop, mapped through the screenshot it was planned on.
    let points: [CGPoint]
    let step: String
    let screenBefore: LumaGrid?
    let priorBlock: DialogBlock?

    var windows: [ComputahWindowInfo] = []
    var listedMS = 0.0
    var baseline: ActionBaseline?
    var opensMenu = false
    var inOverlay = false
    /// The field with the keyboard before a shortcut that opens a panel. What is typed next is meant for the panel's.
    var fieldBefore: ControlUnderPoint??
    /// The control a click landed on, in words for the model.
    var landedOn: String?

    init(_ proposal: ValidatedActionProposal, client: ComputahProcessClient, epoch: UInt64, screenBefore: LumaGrid? = nil, priorBlock: DialogBlock? = nil) {
        (self.proposal, self.client, self.epoch, self.screenBefore, self.priorBlock) = (proposal, client, epoch, screenBefore, priorBlock)
        points = proposal.payload.pointsCG(on: proposal.sourceObservation)
        step = LiveCompanionController.stepSignature(proposal, pointsCG: points)
    }

    var kind: CommandKind { proposal.kind }
    var source: Observation { proposal.sourceObservation }
    var usesPointer: Bool { proposal.usesPointer }
    var isClick: Bool { kind.isClick }
    var reviewed: Bool { proposal.approvedByReview != nil }
    var anchor: CGPoint? { kind == .drag ? points.first : proposal.targetPointCG }
    /// Acts on the system rather than an app: search, or another desktop.
    var systemChord: Bool { kind == .hotkey && LiveCompanionController.isSystemChord(proposal.payload.hotkeyChord) }
    var elapsedMS: Double { LiveClock.elapsedMilliseconds(since: startNS) }

    func refused(_ code: String, _ message: String) -> ComputahActionReceipt { .refused(proposal, since: startNS, code: code, message: message) }
}

extension LiveCompanionController {
    /// The task was stopped or moved on: this action ends without an answer.
    private struct Superseded: Error {}
    /// A nameless helper window was in the way. Nothing was sent, so the action starts over without it.
    private struct StartOver: Error {}

    private func check(_ action: LiveAction) throws {
        if !isCurrent(action.epoch) { throw Superseded() }
    }

    /// Runs one pointer or keyboard action: map the point through the screenshot it was grounded on,
    /// pick the window on top there (or the focused window for keys), lease and observe it, act with the
    /// foreground lock held for this action only, then reply with a fresh screenshot.
    func executeLiveAction(_ proposal: ValidatedActionProposal, attempt: Int = 0) async {
        guard let client = computahClient else { return }
        let action = LiveAction(proposal, client: client, epoch: coordinator.stateEpoch, screenBefore: lastScreenGrid, priorBlock: dialogBlock)
        clearDialogWait()
        if loopGuard.isLoop(action.step, on: action.screenBefore, revision: coordinator.steeringRevision) {
            if action.priorBlock?.blocked == true { dialogBlock = action.priorBlock }
            let receipt = action.refused("repeat_loop", "This exact step already left the screen unchanged \(ActionLoopGuard.limit) times, so it was not sent again. "
                + "Use a different control, key or approach, or tell the user what is blocking.")
            return await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: action.epoch, before: action.screenBefore, step: action.step)
        }
        let receipt: ComputahActionReceipt
        do {
            try await checkAim(action)
            action.windows = try await client.listWindows()
            action.listedMS = action.elapsedMS
            receipt = try await deliver(action)
        } catch is Superseded {
            return
        } catch is CancellationError {
            return
        } catch is StartOver {
            if attempt < 4 { return await executeLiveAction(proposal, attempt: attempt + 1) }
            receipt = action.refused("covered_target", "Helper windows kept covering the target after multiple retries.")
        } catch let ComputahClientError.driverError(err) {
            receipt = action.refused(err.refusal ?? err.code, err.message)
        } catch {
            receipt = action.refused("driver_error", error.localizedDescription)
        }
        guard isCurrent(action.epoch) else { return }
        await finish(action, receipt)
    }

    // MARK: - Before anything is sent

    /// What it was aimed at has to be there still, and be something it may touch.
    private func checkAim(_ action: LiveAction) async throws {
        guard let latest = coordinator.latestObservation, action.source.matchesLiveTarget(latest) else {
            throw Self.refusal("stale_input_context", "The screen changed after this action was issued; use the new screenshot.")
        }
        let aim = aims.removeValue(forKey: action.proposal.toolCallID)
        guard action.usesPointer else { return }
        if coveredFrameID == action.source.frameID {
            throw Self.refusal("screen_moved_on", "An app was opened after this was planned, so nothing was sent. Aim again from the new screenshot.")
        }
        if let spot = action.proposal.payload.points.first, await movedAway(from: spot, in: action.source, aim: aim, at: action.points.first) {
            throw Self.refusal("screen_moved_on", "An earlier action in this reply changed what is at this point, so nothing was sent. Aim again from the new screenshot.")
        }
        if let prompt = refusalOverPrompt(at: action.points) { throw prompt }
    }

    /// Finds who the action is for and hands it over.
    private func deliver(_ action: LiveAction) async throws -> ComputahActionReceipt {
        let proposal = action.proposal, windows = action.windows
        if action.systemChord && !preferences.preferForegroundControl {
            throw Self.refusal("foreground_disabled", "System shortcuts require Take focus for actions.")
        }
        // Spaces switch on the display under the pointer: put it on the display Terra is looking at.
        if action.systemChord, Self.isSpacesChord(proposal.payload.hotkeyChord), let bounds = shownDisplayID.flatMap(displayBounds),
           !bounds.contains(currentPointer?() ?? .zero) {
            movePointer?(CGPoint(x: bounds.midX, y: bounds.midY))
        }
        let groundedOffSpace = action.source.snapshotID.hasPrefix(Self.offSpacePrefix)
        if action.kind == .click, !groundedOffSpace, proposal.payload.option == nil,
           let point = action.anchor, let openMenuItem, let item = await Task.detached(operation: { openMenuItem(point) }).value {
            try check(action)
            return try await press(item, for: action)
        }
        // Grounded on the off-Space window's own screenshot: act on that window, never on whatever
        // window sits at the same coordinates on the user's current desktop.
        let offSpaceTarget = groundedOffSpace ? windows.first { $0.windowID == action.source.windowID && reachableOffSpace($0) } : nil
        if groundedOffSpace, offSpaceTarget == nil {
            throw Self.refusal("stale_input_context", "That window is back on screen or gone; use the new screenshot.")
        }
        // Typing and app shortcuts go to the window the agent last worked in (delivered in the
        // background, whatever has the user's focus); system shortcuts go to the real focus.
        // A dialog the work app opened (Save, Open, an alert) sits in front of its window: keys go there.
        let workWindow = workWindow(in: windows)
        let isInstant = proposal.toolCallID == instantCallID
        if !action.usesPointer, !action.systemChord, !isInstant {
            // Never type into whatever the user happens to have focused: keys go to the agent's work
            // window, or follow focus only right after the agent itself moved it with a system shortcut.
            if keysFollowFocus, let before = focusBeforeChord, systemFocusedPID?() == before {
                throw Self.refusal("focus_unchanged", "Focus didn't move after the shortcut; check the screenshot before typing.")
            }
            if offSpaceTarget == nil, let pid = systemOverlayKeyboardPID(windows: windows, hasWorkWindow: workWindow != nil) {
                return try await typeIntoOverlay(action, pid: pid)
            }
        }
        if action.systemChord { focusBeforeChord = systemFocusedPID?() }

        let target: ComputahWindowInfo? = if isInstant, action.kind == .hotkey {
            offSpaceTarget ?? focusedWindow(in: windows.filter { $0.bounds.cgRect.intersects(action.source.windowBoundsCG) })
        } else if action.systemChord {
            focusedWindow(in: windows)
        } else {
            offSpaceTarget ?? (action.usesPointer ? action.anchor.flatMap { topmostWindow(at: $0, in: windows) }
                : keysFollowFocus ? focusedWindow(in: windows) : workWindow)
        }
        if let target { return try await act(action, on: target) }
        return action.usesPointer
            ? action.refused("no_window_at_point", "No app window owns this point. Use open for a Dock app, the menu line of act for a menu command, or open Finder for desktop files. Moving the overlay cannot reveal the Dock.")
            : action.refused("no_focused_window", "Click the field or window you want to type into first.")
    }

    private var changedWhileDeciding: ComputahClientError {
        Self.refusal("target_moved_or_content_changed", "The window changed while the user was deciding, so nothing was pressed or sent yet. "
            + "They still want it. If something is in the way, such as a name that opened for renaming, close it with escape. Then do it again with the same review.")
    }

    /// Search and other system panels have the keyboard without being a window anyone can lease.
    private func typeIntoOverlay(_ action: LiveAction, pid: UInt32) async throws -> ComputahActionReceipt {
        guard allowsInputToPID(pid) else { throw Self.refusal("blocked_app", "This panel is outside the allowed apps.") }
        guard !action.reviewed else { throw changedWhileDeciding }
        action.inOverlay = true
        guard preferences.preferForegroundControl else { throw Self.refusal("foreground_disabled", "System search requires Take focus for actions.") }
        let receipt = await SystemOverlayKeyboard.deliver(proposal: action.proposal, expectedPID: pid, startNS: action.startNS,
                                                          focusedPIDProvider: { [weak self] in self?.systemFocusedPID?() },
                                                          deliverOverride: deliverOverlayKey)
        if receipt.ok {
            keyboardTarget = nil
            keysFollowFocus = true
            focusBeforeChord = nil
        }
        logAction(action, receipt, where: String(format: "overlay pid=%u", pid))
        return receipt
    }

    // MARK: - In a window

    private func act(_ action: LiveAction, on target: ComputahWindowInfo) async throws -> ComputahActionReceipt {
        guard allowsInputToPID(target.pid) else { throw Self.refusal("blocked_app", "This window is outside the allowed apps.") }
        let offSpace = reachableOffSpace(target)
        let checksWebPage = [.click, .doubleClick, .hotkey].contains(action.kind) || (action.kind == .text && action.proposal.payload.submitAfterTyping)
        let observation: Observation, cached: Bool
        if action.reviewed {
            action.baseline = offSpace ? nil : await actionBaseline(for: target, checkWebPage: checksWebPage)
            try check(action)
            guard let checked = try await reviewedObservation(action.source, to: target, at: action.usesPointer ? action.anchor : nil, client: action.client)
            else { throw changedWhileDeciding }
            windowSnapshots[target.windowID] = checked
            (observation, cached) = (checked, false)
        } else {
            (observation, cached) = try await windowObservation(target, epoch: action.epoch, client: action.client)
        }
        let observeMS = action.elapsedMS - action.listedMS
        try check(action)

        let inBackground = offSpace || !preferences.preferForegroundControl
        let nudged = try await aimAtControl(action, in: target, offSpace: offSpace)
        noteFirstInput(from: action.source)
        let points = nudged.map { [$0] } ?? action.points
        // Return, Space and Delete act on whatever has the focus, and the keys before them move it. Go there first, then see what it is.
        let steps = action.reviewed ? [] : Self.stepsToPress(action.proposal.payload.hotkeyChord)
        for n in steps.indices.dropLast() {
            let part = try await fitted(action, to: target, points: points, steps: steps, at: n)
            let (receipt, _) = try await sayingWhatIsLeft(of: steps, at: n) {
                try await self.send(action, Delivery(target: target, observation: observation, payload: part, offSpace: offSpace, point: nil, inBackground: inBackground))
            }
            try check(action)
            guard receipt.ok else { return Self.whatIsLeft(of: steps, at: n).map(receipt.saying) ?? receipt }
            try? await Task.sleep(for: .milliseconds(80))
        }
        let payload = try await fitted(action, to: target, points: points, steps: steps, at: steps.count - 1)
        if !action.reviewed && !offSpace { action.baseline = await actionBaseline(for: target, checkWebPage: checksWebPage) }
        try check(action)

        if action.kind == .hotkey, LiveSessionCoordinator.opensPanel(payload.hotkeyChord), let focusedField {
            let pid = target.pid
            action.fieldBefore = .some(await Task.detached { focusedField(pid) }.value)
            try check(action)
        }
        if action.kind == .text, !offSpace, let point = action.anchor,
           !stillOwnsField(target, at: point, in: action.source) {
            throw Self.refusal("screen_moved_on", "The field’s window could not be verified. Nothing was typed. Check the new screenshot.")
        }
        let delivery = Delivery(target: target, observation: observation, payload: payload, offSpace: offSpace,
                                point: action.usesPointer ? nudged ?? action.proposal.targetPointCG : nil, inBackground: inBackground)
        var (receipt, acted) = try await sayingWhatIsLeft(of: steps, at: steps.count - 1) { try await self.send(action, delivery) }
        try check(action)
        if !receipt.ok, let left = Self.whatIsLeft(of: steps, at: steps.count - 1) { receipt = receipt.saying(left) }
        if receipt.refusalCode == "window_moved", action.isClick, target.title.isEmpty {
            receipt = action.refused("menu_open", "An open menu can't be clicked. Press escape, then use choose on its control, or the arrow keys and return.")
        }
        if receipt.ok {
            // A system shortcut moves focus somewhere new (search, another app); keys follow focus
            // until the agent clicks somewhere, which makes that window the work window.
            if action.systemChord { keyboardTarget = nil; keysFollowFocus = true }
            else if action.usesPointer { keyboardTarget = pageWindow(under: acted, in: action.windows) ?? acted; keysFollowFocus = false; followWorkWindow = true }
        } else {
            leases[target.windowID] = nil
            windowSnapshots[target.windowID] = nil
            if acted.windowID != target.windowID {
                leases[acted.windowID] = nil
                windowSnapshots[acted.windowID] = nil
            }
        }
        if autoRecover, !offSpace, !action.systemChord, action.kind == .click || action.kind == .hotkey {
            dialogBlock = dialogCandidate(for: acted, in: action.windows, prior: action.priorBlock, epoch: action.epoch, call: action.proposal.toolCallID)
        }
        logAction(action, receipt, where: String(format: "pid=%u wid=%llu", acted.pid, acted.windowID), observed: String(format: " observe=%.0fms%@", observeMS, cached ? "(cached)" : ""))
        return receipt
    }

    /// Asks the app what the click will land on. Returns a better point when it was a hair beside a control.
    private func aimAtControl(_ action: LiveAction, in target: ComputahWindowInfo, offSpace: Bool) async throws -> CGPoint? {
        guard action.isClick, !offSpace, let anchor = action.anchor, let controlAt else { return nil }
        let pid = target.pid
        let (nudged, pressed) = await Task.detached { ControlUnderPoint.aim(anchor) { controlAt(pid, $0) } }.value
        try check(action)
        if !action.reviewed, let name = pressed?.needsYes(picking: action.proposal.payload.option) { throw Self.needsReview(name) }
        guard let pressed else { return nil }
        action.opensMenu = action.proposal.payload.option == nil && ["AXPopUpButton", "AXMenuButton"].contains(pressed.role)
        action.landedOn = pressed.inWords
        // A web page's list opens as a menu that can't be read or clicked from here. The words are enough.
        let hint = "\(coordinator.steeringRevision) \(action.step)"
        if action.opensMenu, pressed.answersLate, !pressed.value.isEmpty, dropdownHint != hint {
            dropdownHint = hint
            throw Self.refusal("dropdown", "\(pressed.inWords ?? "That") is a dropdown, so it was not opened. "
                + "Pick with choose X Y and the option's first words. Only if you can't tell what the options are, click it again to see them.")
        }
        if nudged != nil { Self.log("click nudged onto the control beside it") }
        return nudged
    }

    /// The payload as this window needs it, or the part of a run that goes now.
    private func fitted(_ action: LiveAction, to target: ComputahWindowInfo, points: [CGPoint], steps: [String], at n: Int) async throws -> CommandPayload {
        var payload = action.proposal.payload.mapped(to: points)
        if n >= 0 { payload.hotkeyChord = steps[n] }
        payload = try await sayingWhatIsLeft(of: steps, at: n) { [payload] in
            try await self.fittedToField(payload, of: action.proposal, in: target, at: action.anchor)
        }
        try check(action)
        payload.onFullScreenBar = action.isClick && pageWindow(under: target, in: action.windows) != nil
        return payload
    }

    /// Sent again whole, a run that is half done would press something else, so whatever stops part `n` says this.
    private static func whatIsLeft(of steps: [String], at n: Int) -> String? {
        n > 0 ? "Already pressed: \(steps[..<n].joined(separator: ",")). Left: \(steps[n...].joined(separator: ",")). Don't press the first ones again." : nil
    }

    private func sayingWhatIsLeft<T>(of steps: [String], at n: Int, _ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            guard let left = Self.whatIsLeft(of: steps, at: n) else { throw error }
            if case ComputahClientError.driverError(let why) = error { throw Self.refusal(why.refusal ?? why.code, "\(why.message) \(left)") }
            if error is StartOver { throw Self.refusal("window_moved", "Another window came up in between. \(left)") }
            throw error
        }
    }

    /// A run in parts, each starting at a Return, Space, Delete or guarded shortcut that other keys come before. One part
    /// when there is no such key.
    nonisolated static func stepsToPress(_ chordRun: String?) -> [String] {
        var parts: [[String]] = []
        for chord in ComputahProcessClient.keyRun(chordRun) {
            let deletes = LiveSessionCoordinator.presses("backspace", in: chord)
            let acts = deletes || LiveSessionCoordinator.returnKey(in: chord) != nil || LiveSessionCoordinator.presses("space", in: chord)
                || LiveSessionCoordinator.guardedHotkeySummary(for: chord) != nil
            // Deleting one letter after another moves the focus nowhere.
            let goesOn = deletes && LiveSessionCoordinator.presses("backspace", in: parts.last?.last)
            if parts.isEmpty || acts && !goesOn { parts.append([chord]) } else { parts[parts.count - 1].append(chord) }
        }
        return parts.map { $0.joined(separator: ",") }
    }

    /// Typing and keys as the field they go to needs them, and a last look at whether they would send or delete
    /// something nobody approved. Throws `needs_review` when they would.
    func fittedToField(_ original: CommandPayload, of proposal: ValidatedActionProposal, in target: ComputahWindowInfo, at anchor: CGPoint?) async throws -> CommandPayload {
        var payload = original
        let isText = proposal.kind == .text, reviewed = proposal.approvedByReview != nil, pid = target.pid
        guard isText || proposal.kind == .hotkey else { return payload }
        if !isText, !reviewed, LiveSessionCoordinator.guardedHotkeySummary(for: payload.hotkeyChord ?? "") != nil {
            // Fine in a Save panel, and a key before it may have closed that. One on its way out still answers, so look twice.
            for look in 0..<2 {
                if look > 0 { await pollPause(.milliseconds(300)) }
                let inPanel = if let inFilePanel { await Task.detached { inFilePanel(pid) }.value } else { false }
                if let effect = LiveSessionCoordinator.guardedHotkeySummary(for: payload.hotkeyChord ?? "", inFilePanel: inPanel) {
                    throw Self.refusal("needs_review", "\(effect) needs the user's yes, so it was not pressed. If they asked for it, call the key tool with that key and review naming the effect.")
                }
            }
        }
        var field = if isText, let anchor { await control(of: target, at: anchor) } else { ControlUnderPoint?.none }
        payload.replacesField = field?.isFilledOneLineField == true
        let hasLineBreaks = isText && payload.text?.contains(where: \.isNewline) == true
        let returnKey = isText ? payload.submitAfterTyping ? .plain : nil : LiveSessionCoordinator.returnKey(in: payload.hotkeyChord)
        let deletes = LiveSessionCoordinator.presses("backspace", in: payload.hotkeyChord)
        let presses = returnKey != nil || hasLineBreaks || LiveSessionCoordinator.presses("space", in: payload.hotkeyChord)
        guard presses && !reviewed || deletes && !reviewed || hasLineBreaks else { return payload }
        if anchor == nil || !isText, let focusedField {
            field = await Task.detached { focusedField(pid) }.value
        }
        if !reviewed, let underKeys {
            let now = await Task.detached { underKeys(pid) }.value
            if deletes, now.hasSelectedRows { throw Self.keyNeedsReview("remove what is selected in this list", typed: false) }
            // In a page of text Return is a new line, whatever button the window has.
            let offered = (returnKey != nil || hasLineBreaks) && field?.role != "AXTextArea" ? now.byDefault : nil
            if let name = (isText || !presses ? nil : now.focused?.needsYes()) ?? offered?.needsYes() { throw Self.keyNeedsReview("press “\(name.prefix(40))”", typed: isText) }
        }
        guard let field, LiveSessionCoordinator.returnSends(from: field.name, by: returnKey ?? .plain) else { return payload }
        payload.softLineBreaks = hasLineBreaks
        // An empty box has nothing to send.
        if returnKey != nil, !reviewed, isText || !field.value.isEmpty { throw Self.returnNeedsReview(field.name, typed: isText) }
        return payload
    }

    /// What goes to the driver, and the window it goes to.
    struct Delivery {
        let target: ComputahWindowInfo
        var observation: Observation
        let payload: CommandPayload
        let offSpace: Bool
        let point: CGPoint?
        let inBackground: Bool
    }

    private func run(_ action: LiveAction, _ delivery: Delivery, on observation: Observation, _ payload: CommandPayload) async -> ComputahActionReceipt {
        await action.client.execute(proposal: action.proposal.regrounded(on: observation, payload: payload, targetPointCG: delivery.point, stayInBackground: delivery.inBackground),
                                    liveObservation: observation, coordinator: coordinator)
    }

    func sendInPlace(_ action: LiveAction, _ delivery: Delivery) async throws -> ComputahActionReceipt {
        await run(action, delivery, on: delivery.observation,
                  try offSpacePayload(delivery.payload, offSpace: delivery.offSpace, proposal: action.proposal, obs: delivery.observation))
    }

    /// Where what the driver knew of the window was out of date, or the person was using it: once more, on a fresh look.
    /// Never retries if an earlier substep of this action already landed (partial delivery).
    func afterAnotherLook(_ action: LiveAction, _ delivery: inout Delivery, _ receipt: ComputahActionReceipt) async throws -> ComputahActionReceipt {
        guard !receipt.ok, !receipt.partialDelivery, let code = receipt.refusalCode, Self.reobserveRefusals.contains(code), isCurrent(action.epoch) else { return receipt }
        if code == "user_active", await !waitForUserQuiet(epoch: action.epoch) { return receipt }
        guard isCurrent(action.epoch) else { return receipt }
        delivery.observation = try await observeWindow(delivery.target, client: action.client)
        windowSnapshots[delivery.target.windowID] = delivery.observation
        return try await sendInPlace(action, delivery)
    }

    /// Sends it, and where the driver says why it could not, once more in the way that works. A review covers one
    /// attempt: a refusal never carries that decision to a different window, a new snapshot or a foreground retry.
    private func send(_ action: LiveAction, _ first: Delivery) async throws -> (ComputahActionReceipt, ComputahWindowInfo) {
        var delivery = first
        let target = delivery.target
        var receipt = try await sendInPlace(action, delivery)
        guard !receipt.ok, !receipt.partialDelivery, !action.reviewed, isCurrent(action.epoch) else { return (receipt, target) }

        // Helpers such as Siri's writing panel or an address bar's suggestions sit in front of the window without
        // being what is under the point or has the keyboard. The app says which window is.
        let isHelper = receipt.refusalCode == "window_moved" ? !action.usesPointer
            : receipt.refusalCode == "covered_target" && receipt.coveringWindowID != nil
        if isHelper, target.title.isEmpty, !isPassedOver(target.windowID) {
            let frame = coordinator.latestObservation?.frameID ?? action.source.frameID
            passedOver = (frame, (passedOver.frameID == frame ? passedOver.windows : []).union([target.windowID]))
            throw StartOver()
        }
        receipt = try await afterAnotherLook(action, &delivery, receipt)
        guard receipt.refusalCode == "covered_target", !receipt.ok, !receipt.partialDelivery, !delivery.offSpace, action.usesPointer, isCurrent(action.epoch) else { return (receipt, target) }
        var acted = target
        if action.kind != .text, let topID = receipt.coveringWindowID, topID != target.windowID,
           let anchor = action.anchor, let top = coveringPointerWindow(topID, at: anchor, in: action.windows) {
            let promptPoints = action.points
            if let prompt = refusalOverPrompt(at: promptPoints) { throw prompt }
            if action.isClick, let controlAt {
                let topPID = top.pid
                let topControl = await Task.detached { ControlUnderPoint.settled(anchor) { controlAt(topPID, $0) } }.value
                try check(action)
                if let name = topControl?.needsYes(picking: action.proposal.payload.option), !action.reviewed {
                    throw Self.needsReview(name)
                }
            }
            let onTop = try await observeWindow(top, client: action.client)
            windowSnapshots[top.windowID] = onTop
            var topPayload = delivery.payload.mapped(to: action.points)
            topPayload.onFullScreenBar = action.isClick && pageWindow(under: top, in: action.windows) != nil
            let topDelivery = Delivery(target: top, observation: onTop, payload: topPayload, offSpace: delivery.offSpace,
                                       point: action.proposal.targetPointCG, inBackground: delivery.inBackground)
            receipt = await run(action, topDelivery, on: onTop, topPayload)
            acted = top
        }
        if !delivery.inBackground, !receipt.ok, !receipt.partialDelivery, receipt.refusalCode == "covered_target", isCurrent(action.epoch) {
            if let prompt = refusalOverPrompt(at: delivery.payload.points) { throw prompt }
            // Another app's window overlaps the target: bring the target's app forward for this one click.
            var raised = delivery.payload
            raised.activateTarget = true
            receipt = await run(action, delivery, on: delivery.observation, raised)
            acted = target
        }
        return (receipt, acted)
    }

    // MARK: - After it

    /// A panel takes a moment to come up, and a name typed meanwhile goes into the document or the field behind it.
    private func waitForPanel(after before: ControlUnderPoint?, pid: UInt32, epoch: UInt64) async {
        guard let focusedField else { return }
        let end = ContinuousClock.now + .milliseconds(panelWaitMS)
        while ContinuousClock.now < end, isCurrent(epoch) {
            if let now = await Task.detached(operation: { focusedField(pid) }).value, now != before { return }
            try? await Task.sleep(for: .milliseconds(panelPollMS))
        }
    }

    nonisolated private static let namedKeys: Set<String> = [
        "return", "enter", "escape", "esc", "tab", "space", "delete", "backspace", "forward_delete", "left", "right", "up", "down",
        "home", "end", "pageup", "pagedown", "page_up", "page_down"]

    /// A shortcut or a named key is worth knowing; anything that could be words is only counted.
    nonisolated static func keysForLog(_ chordRun: String?) -> String {
        guard let chordRun else { return "" }
        let run = ComputahProcessClient.keyRun(chordRun)
        guard run.count == 1, let keys = normalizedChord(run[0]) else { return " \(run.count) keys" }
        let key = keys.split(separator: "+").last.map(String.init) ?? ""
        return namedKeys.contains(key) || key.count == 1 && (keys.hasPrefix("cmd+") || keys.hasPrefix("ctrl+")) ? " \(keys)" : " 1 key"
    }

    /// Codes, counts and times: never what was typed, clicked or read.
    private func logAction(_ action: LiveAction, _ receipt: ComputahActionReceipt, where place: String, observed: String = "") {
        let proposal = action.proposal
        Self.log(String(format: "%@%@ %@ list=%.0fms%@ total=%.0fms ok=%@ %@ chars=%d",
                        proposal.kind.rawValue, Self.keysForLog(proposal.payload.hotkeyChord), place, action.listedMS, observed, action.elapsedMS,
                        receipt.ok ? "true" : "false", receipt.refusalCode ?? "", proposal.payload.text?.count ?? 0))
    }

    /// Waits for what the action set off to show, then answers with the screen as it is.
    private func finish(_ action: LiveAction, _ receipt: ComputahActionReceipt) async {
        let proposal = action.proposal, doneNS = LiveClock.monotonicNanoseconds()
        if receipt.ok { lastInput = (action.source.frameID, doneNS) }
        // What comes next was planned on this having worked: Return after text that isn't in the field, or typing
        // into an app that search has only started to open, or into a menu that isn't up yet. Look again first.
        let missed = action.kind == .text && receipt.readBackDiffers
        let submitsSearch = action.inOverlay && (proposal.payload.submitAfterTyping
            || ["return", "enter"].contains { Self.normalizedChord(proposal.payload.hotkeyChord)?.hasSuffix($0) == true })
        let lookFirst = missed || action.opensMenu || submitsSearch
        let later = screenshotLastActionOnly && receipt.ok && !lookFirst ? await (modelAdapter as? LiveModelLifecycle)?.laterActions(after: proposal.toolCallID, all: false, timeoutMS: laterActionsTimeoutMS) ?? [] : []
        // An action with more following in the same reply gets no screenshot, and an off-Space window has no live
        // baseline: those keep a short pause.
        var settleNS: UInt64 = 0, observedChange = false
        if let baseline = action.baseline, receipt.ok, later.isEmpty || lookFirst || action.kind == .hover {
            observedChange = await awaitActionOutcome(baseline, doneNS: doneNS, epoch: action.epoch, click: action.usesPointer && action.kind != .scroll,
                                                         hover: action.kind == .hover)
            guard isCurrent(action.epoch) else { return }
        } else if receipt.ok, let before = action.fieldBefore, let pid = keyboardTarget?.pid ?? frontAppPID() {
            await waitForPanel(after: before, pid: pid, epoch: action.epoch)
            guard isCurrent(action.epoch) else { return }
        } else {
            let rawSettleNS: UInt64 = [.click, .doubleClick, .rightClick, .drag].contains(action.kind) ? 30_000_000 : 18_000_000
            settleNS = UInt64(Double(rawSettleNS) * outcomeTimeScale)
            if settleNS > 0 { try? await Task.sleep(nanoseconds: settleNS) }
        }
        // Background input leaves focus where it was; only a system shortcut, a search panel or a focus click moves it.
        let movesFocus = action.systemChord || proposal.payload.activateTarget || action.inOverlay && (action.kind == .hotkey || proposal.payload.submitAfterTyping)
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: action.epoch, followFocus: receipt.ok && movesFocus, doneNS: doneNS,
                              minFrameNS: settleNS == 0 ? 0 : doneNS + settleNS, before: action.screenBefore, step: action.step, kind: action.kind.rawValue,
                              observedChange: observedChange, landedOn: action.landedOn, endsReply: lookFirst)
    }
}

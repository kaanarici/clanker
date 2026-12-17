import AppKit
import Foundation

enum Navigation {
    enum WindowPick {
        case onScreen(ComputahWindowInfo)
        case offSpace(ComputahWindowInfo)
        case minimized(ComputahWindowInfo)
    }

    static func isUsableWindow(_ w: ComputahWindowInfo, pid: UInt32) -> Bool {
        w.pid == pid && w.layer == 0 && w.bounds.width > 90 && w.bounds.height > 90
    }

    /// Selects the best standard window for `pid`, preferring the focused on-screen window,
    /// then z-top on-screen, then titled/largest off-Space, then minimized.
    /// Thin toolbars (<=90 pt) and non-layer-0 overlays are skipped.
    static func pickTargetWindow(
        for pid: UInt32,
        in windows: [ComputahWindowInfo],
        actionable: (ComputahWindowInfo) -> Bool,
        reachableOffSpace: (ComputahWindowInfo) -> Bool
    ) -> WindowPick? {
        let usable = windows.filter { isUsableWindow($0, pid: pid) }
        let visible = usable.filter(actionable)
        if let hit = visible.first(where: \.focused) ?? visible.first {
            return .onScreen(hit)
        }
        let offSpace = usable.filter(reachableOffSpace)
        if let hit = offSpace.max(by: {
            ($0.title.isEmpty ? 0 : 1, $0.bounds.area) < ($1.title.isEmpty ? 0 : 1, $1.bounds.area)
        }) {
            return .offSpace(hit)
        }
        let minimized = usable.filter { !$0.onScreen && !$0.offSpace && $0.minimized }
        if let hit = minimized.max(by: { $0.bounds.area < $1.bounds.area }) {
            return .minimized(hit)
        }
        return nil
    }

    /// Surfaces an off-Space or full-screen window when its app is already frontmost without an on-screen window.
    /// Injectable so unit tests verify the recovery path without touching live macOS windows.
    @MainActor static var surfaceOffSpaceWindow: (_ pid: UInt32, _ preferredTitle: String?) -> Bool = { pid, title in
        AppLaunch.surfaceOffSpaceWindow(pid: pid, preferredTitle: title)
    }

    @MainActor static func verify(
        pid: UInt32,
        valid: () -> Bool,
        focused: () -> UInt32?,
        window: () -> ComputahWindowInfo?,
        attempts: Int = 12,
        pollInterval: Duration = .milliseconds(25)
    ) async -> ComputahWindowInfo? {
        for i in 0..<attempts {
            guard !Task.isCancelled, valid() else { return nil }
            if focused() == pid, let w = window(), isUsableWindow(w, pid: pid),
               w.onScreen, !w.minimized, !w.offSpace {
                return w
            }
            if i + 1 < attempts { try? await Task.sleep(for: pollInterval) }
        }
        return nil
    }
}

extension LiveCompanionController {
    /// `open(app)`: launch or switch to an app and bring its front window forward,
    /// on whatever display or Space it is on. Keys then follow focus into it.
    func executeOpenApp(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        let name = (proposal.payload.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func makeFailure(_ code: String, _ message: String) -> ComputahActionReceipt {
            ComputahActionReceipt(
                ok: false,
                commandID: proposal.commandID,
                toolCallID: proposal.toolCallID,
                method: "open",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: code,
                message: message
            )
        }

        guard !name.isEmpty else {
            let receipt = makeFailure("app_not_found", "No app name was given.")
            Self.log(String(format: "open ok=false refusal=app_not_found total=%.0fms", receipt.elapsedMS))
            return await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: false)
        }

        guard let pid = await launchApp?(name) else {
            guard isCurrent(epoch) else { return }
            let failure = AppLaunch.consumeRecentLaunchFailure(for: name)
            let receipt: ComputahActionReceipt
            switch failure {
            case .ambiguous(let matches):
                receipt = makeFailure(
                    "ambiguous_app",
                    "Multiple apps match \(name): \(matches.joined(separator: ", ")). Name the exact app."
                )
            case .launchFailed(let reason):
                receipt = makeFailure("launch_failed", "Could not launch \(name): \(reason).")
            case .notFound, .none:
                receipt = makeFailure("app_not_found", "\(name) isn't installed.")
            }
            Self.log(String(format: "open ok=false refusal=%@ total=%.0fms",
                            receipt.refusalCode ?? "none", receipt.elapsedMS))
            return await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: false)
        }

        guard isCurrent(epoch) else { return }

        func isFrontmost() -> Bool {
            frontAppPID() == pid || systemFocusedPID?() == pid
        }

        func usableFrontWindow() -> ComputahWindowInfo? {
            guard let front = systemFrontWindow?(pid),
                  Navigation.isUsableWindow(front, pid: pid),
                  actionable(front) else { return nil }
            return front
        }

        func pollForLandedWindow(attempts: Int, listEvery: Int = 6) async -> (window: ComputahWindowInfo?, lastPick: Navigation.WindowPick?) {
            var lastPick: Navigation.WindowPick?
            for i in 0..<attempts {
                guard !Task.isCancelled, isCurrent(epoch) else { return (nil, lastPick) }
                if isFrontmost(), let front = usableFrontWindow() {
                    return (front, .onScreen(front))
                }
                if i % listEvery == 0 || i + 1 == attempts {
                    let list = (try? await client.listWindows()) ?? []
                    guard isCurrent(epoch) else { return (nil, lastPick) }
                    lastPick = Navigation.pickTargetWindow(
                        for: pid, in: list, actionable: actionable, reachableOffSpace: reachableOffSpace
                    )
                    if case .onScreen(let w) = lastPick, isFrontmost() {
                        return (w, lastPick)
                    }
                }
                if i + 1 < attempts {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            return (nil, lastPick)
        }

        func raiseViaDriver(_ target: ComputahWindowInfo) async -> Bool {
            guard let obs = try? await observeWindow(target, client: client),
                  let lease = obs.leaseID,
                  let fg = try? await client.foreground(
                    leaseID: lease, windowID: target.windowID, reason: "open_app", maxDurationMS: 2_000
                  ) else {
                return false
            }
            _ = try? await client.endForeground(leaseID: lease, foregroundID: fg.foregroundID, reason: "open_app_done")
            return true
        }

        var openedWindow: ComputahWindowInfo?
        var lastPick: Navigation.WindowPick?

        // Fast path: launchApp already brought the app frontmost with a visible standard window.
        if isFrontmost(), let front = usableFrontWindow() {
            openedWindow = front
        }

        if openedWindow == nil {
            let initialWindows = (try? await client.listWindows()) ?? []
            guard isCurrent(epoch) else { return }
            lastPick = Navigation.pickTargetWindow(
                for: pid, in: initialWindows, actionable: actionable, reachableOffSpace: reachableOffSpace
            )

            // Cold launch or reopened windowless app: wait briefly for a standard window to appear.
            if lastPick == nil {
                for i in 0..<48 {
                    guard !Task.isCancelled, isCurrent(epoch) else { return }
                    if isFrontmost(), let front = usableFrontWindow() {
                        openedWindow = front
                        lastPick = .onScreen(front)
                        break
                    }
                    if i > 0 && (i % 6 == 0 || i == 47) {
                        let windows = (try? await client.listWindows()) ?? []
                        guard isCurrent(epoch) else { return }
                        lastPick = Navigation.pickTargetWindow(
                            for: pid, in: windows, actionable: actionable, reachableOffSpace: reachableOffSpace
                        )
                        if lastPick != nil { break }
                    }
                    if i < 47 { try? await Task.sleep(for: .milliseconds(25)) }
                }
            }
        }

        if openedWindow == nil, let pick = lastPick, isCurrent(epoch) {
            switch pick {
            case .onScreen(let w):
                if isFrontmost() {
                    openedWindow = w
                } else if await raiseViaDriver(w) {
                    guard isCurrent(epoch) else { return }
                    if systemFrontWindow == nil || isFrontmost() {
                        openedWindow = usableFrontWindow() ?? w
                    } else {
                        let settled = await pollForLandedWindow(attempts: 24)
                        openedWindow = settled.window
                        if let updated = settled.lastPick { lastPick = updated }
                    }
                } else {
                    let result = await pollForLandedWindow(attempts: 60)
                    openedWindow = result.window
                    if let updated = result.lastPick { lastPick = updated }
                }

            case .offSpace(let w):
                if isFrontmost() {
                    // Brief wait for an in-flight Space / full-screen animation.
                    let initial = await pollForLandedWindow(attempts: 10)
                    openedWindow = initial.window
                    if let updated = initial.lastPick { lastPick = updated }
                    // App is in front but its window stayed off screen (e.g. AppleSpacesSwitchOnActivate=0
                    // or a dropped Space swoosh): actively surface the off-Space window, then wait for it to land.
                    if openedWindow == nil, isCurrent(epoch) {
                        _ = Navigation.surfaceOffSpaceWindow(pid, w.title)
                        let result = await pollForLandedWindow(attempts: 64)
                        openedWindow = result.window
                        if let updated = result.lastPick { lastPick = updated }
                    }
                    if openedWindow == nil, isCurrent(epoch), await raiseViaDriver(w) {
                        if systemFrontWindow == nil {
                            openedWindow = w
                        } else {
                            let settled = await pollForLandedWindow(attempts: 24)
                            openedWindow = settled.window
                            if let updated = settled.lastPick { lastPick = updated }
                        }
                    }
                } else if await raiseViaDriver(w) {
                    guard isCurrent(epoch) else { return }
                    if systemFrontWindow == nil {
                        openedWindow = w
                    } else {
                        let settled = await pollForLandedWindow(attempts: 20)
                        openedWindow = settled.window
                        if let updated = settled.lastPick { lastPick = updated }
                        if openedWindow == nil, isCurrent(epoch), isFrontmost() {
                            _ = Navigation.surfaceOffSpaceWindow(pid, w.title)
                            let surfaced = await pollForLandedWindow(attempts: 64)
                            openedWindow = surfaced.window
                            if let updated = surfaced.lastPick { lastPick = updated }
                        }
                    }
                } else {
                    // Driver foreground failed (e.g. user_active or 200ms Space race); wait for the Space switch.
                    let result = await pollForLandedWindow(attempts: 64)
                    openedWindow = result.window
                    if let updated = result.lastPick { lastPick = updated }
                    if openedWindow == nil, isCurrent(epoch), isFrontmost() {
                        _ = Navigation.surfaceOffSpaceWindow(pid, w.title)
                        let surfaced = await pollForLandedWindow(attempts: 64)
                        openedWindow = surfaced.window
                        if let updated = surfaced.lastPick { lastPick = updated }
                    }
                }

            case .minimized:
                // AppLaunch already attempted AX deminiaturize + reopen; wait for the unminimize animation.
                let result = await pollForLandedWindow(attempts: 40)
                openedWindow = result.window
                if let updated = result.lastPick { lastPick = updated }
            }
        }

        guard isCurrent(epoch) else { return }

        let receipt: ComputahActionReceipt
        if let finalWindow = openedWindow {
            if cachedDisplays.isEmpty { await refreshDisplays() }
            offSpaceWorkWindow = nil
            windowSnapshots[finalWindow.windowID] = nil
            keyboardTarget = finalWindow
            keysFollowFocus = false
            focusBeforeChord = nil
            if let ownerDisplay = ComputahWindowSelector.ownerDisplayID(for: finalWindow, displays: cachedDisplays) {
                shownDisplayID = ownerDisplay
            }
            receipt = ComputahActionReceipt(
                ok: true,
                commandID: proposal.commandID,
                toolCallID: proposal.toolCallID,
                method: "open",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS)
            )
        } else {
            keyboardTarget = nil
            keysFollowFocus = true
            focusBeforeChord = nil
            switch lastPick {
            case .offSpace:
                receipt = makeFailure(
                    "off_space",
                    "\(name) has a window on another Space, and macOS did not switch to it."
                )
            case .minimized:
                receipt = makeFailure(
                    "window_minimized",
                    "\(name)'s window is minimized and could not be restored."
                )
            case .onScreen:
                receipt = makeFailure(
                    "focus_blocked",
                    "\(name) has an open window, but macOS did not bring it to the front."
                )
            case .none:
                receipt = makeFailure(
                    "no_window",
                    "\(name) is running, but it has no open window."
                )
            }
        }

        Self.log(String(format: "open ok=%@ refusal=%@ total=%.0fms",
                        receipt.ok ? "true" : "false",
                        receipt.refusalCode ?? "none",
                        LiveClock.elapsedMilliseconds(since: startNS)))
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok)
    }
}

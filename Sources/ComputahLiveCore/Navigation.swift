import AppKit
import Foundation

enum Navigation {
    @MainActor static func verify(pid: UInt32, valid: () -> Bool, focused: () -> UInt32?,
                                  window: () -> ComputahWindowInfo?, attempts: Int = 12) async -> ComputahWindowInfo? {
        for i in 0..<attempts {
            guard !Task.isCancelled, valid() else { return nil }
            if focused() == pid, let w = window(), w.pid == pid, w.layer == 0, w.onScreen,
               !w.minimized, !w.offSpace, w.bounds.width > 90, w.bounds.height > 90 { return w }
            if i + 1 < attempts { try? await Task.sleep(for: .milliseconds(25)) }
        }
        return nil
    }
}

extension LiveCompanionController {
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
}

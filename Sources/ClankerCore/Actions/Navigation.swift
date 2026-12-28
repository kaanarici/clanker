import AppKit
import Foundation

/// The window of an app to work in, and where it is.
enum Navigation {
    case onScreen(ComputahWindowInfo)
    case offSpace(ComputahWindowInfo)
    case minimized(ComputahWindowInfo)

    /// A thin strip is a full-screen browser's toolbar, and a higher layer is an overlay.
    static func isUsableWindow(_ w: ComputahWindowInfo, pid: UInt32) -> Bool {
        w.pid == pid && w.layer == 0 && w.bounds.width > 90 && w.bounds.height > 90
    }
}

extension LiveCompanionController {
    /// The focused window on screen or the frontmost, else the largest with a title on another desktop, else a minimized one.
    private func windowToOpen(of pid: UInt32, in windows: [ComputahWindowInfo]) -> Navigation? {
        let usable = windows.filter { Navigation.isUsableWindow($0, pid: pid) }
        func largest(_ list: [ComputahWindowInfo]) -> ComputahWindowInfo? {
            list.max { ($0.title.isEmpty ? 0 : 1, $0.bounds.area) < ($1.title.isEmpty ? 0 : 1, $1.bounds.area) }
        }
        let visible = usable.filter(actionable)
        return (visible.first(where: \.focused) ?? visible.first).map(Navigation.onScreen)
            ?? largest(usable.filter(reachableOffSpace)).map(Navigation.offSpace)
            ?? largest(usable.filter { !$0.onScreen && !$0.offSpace && $0.minimized }).map(Navigation.minimized)
    }

    /// Waits until a window of the app just launched is in front. Looks every 25 ms, asks the driver for all windows every
    /// 150 ms, and where macOS left the window behind helps once in each way there is: raising it, and bringing it back
    /// from the Dock or another desktop. Each gets 0.6 s before the other is tried, and 1.6 s to work.
    private func windowInFront(of pid: UInt32, epoch: UInt64, client: ComputahProcessClient) async -> (window: ComputahWindowInfo?, seen: Navigation?) {
        func isFrontmost() -> Bool { frontAppPID() == pid || systemFocusedPID?() == pid }
        var seen: Navigation?, raised = false, surfaced = false, nextHelp = 0, last = 47
        for tick in 0... {
            guard tick <= last, isCurrent(epoch) else { break }
            if isFrontmost(), let front = systemFrontWindow?(pid), Navigation.isUsableWindow(front, pid: pid), actionable(front) {
                return (front, .onScreen(front))
            }
            if tick % 6 == 0 || tick == last {
                let windows = (try? await client.listWindows()) ?? []
                guard isCurrent(epoch) else { break }
                seen = windowToOpen(of: pid, in: windows)
                if case .onScreen(let window) = seen, isFrontmost() { return (window, seen) }
                switch seen {
                case _ where tick < nextHelp: break
                case .offSpace(let window) where isFrontmost() && !surfaced, .minimized(let window) where !surfaced:
                    guard tick > 0 else { break } // it may be on its way
                    surfaced = true
                    _ = await surfaceOffSpaceWindow(pid, window.title)
                    (nextHelp, last) = (tick + 24, tick + 64)
                case .onScreen(let window) where !raised, .offSpace(let window) where !raised:
                    raised = true
                    let done = await raise(window, client: client)
                    if done, systemFrontWindow == nil { return (window, seen) }
                    (nextHelp, last) = (tick + 24, tick + 64)
                    continue
                default: break
                }
            }
            await pollPause(.milliseconds(25))
        }
        return (nil, seen)
    }

    /// The driver refuses while the person types, and when macOS keeps another window in front.
    private func raise(_ window: ComputahWindowInfo, client: ComputahProcessClient) async -> Bool {
        guard let lease = try? await observeWindow(window, client: client).leaseID,
              let held = try? await client.foreground(leaseID: lease, windowID: window.windowID, reason: "open_app", maxDurationMS: 2_000)
        else { return false }
        _ = try? await client.endForeground(leaseID: lease, foregroundID: held.foregroundID, reason: "open_app_done")
        return true
    }

    /// `open(app)`: launch or switch to an app and bring its front window forward,
    /// on whatever display or Space it is on. Keys then follow focus into it.
    func executeOpenApp(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch
        let startNS = LiveClock.monotonicNanoseconds()
        let name = (proposal.payload.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func finish(_ refusal: (code: String, message: String)? = nil) async {
            let receipt = ComputahActionReceipt(
                ok: refusal == nil, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "open",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS), refusalCode: refusal?.code, message: refusal?.message
            )
            Self.log(String(format: "open ok=%@ refusal=%@ total=%.0fms",
                            receipt.ok ? "true" : "false", receipt.refusalCode ?? "none", receipt.elapsedMS))
            await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, followFocus: receipt.ok)
        }

        guard !name.isEmpty else { return await finish(("app_not_found", "No app name was given.")) }
        noteFirstInput(from: proposal.sourceObservation)
        let frontBefore = frontAppPID()
        let launchOutcome: Result<UInt32, AppLaunch.LaunchFailure>
        if let launchAppResult {
            launchOutcome = await launchAppResult(name)
        } else if let pid = await launchApp?(name) {
            launchOutcome = .success(pid)
        } else {
            launchOutcome = .failure(.notFound)
        }
        let pid: UInt32
        switch launchOutcome {
        case .success(let launchedPID):
            guard allowsInputToPID(launchedPID) else { return await finish(("blocked_app", "This app is outside the allowed apps.")) }
            pid = launchedPID
        case .failure(let failure):
            guard isCurrent(epoch) else { return }
            switch failure {
            case .ambiguous(let matches):
                return await finish(("ambiguous_app", "Multiple apps match \(name): \(matches.joined(separator: ", ")). Name the exact app."))
            case .launchFailed(let reason):
                return await finish(("launch_failed", "Could not launch \(name): \(reason)."))
            case .notFound:
                return await finish(("app_not_found", "\(name) isn't installed."))
            }
        }
        let (window, seen) = await windowInFront(of: pid, epoch: epoch, client: client)
        guard isCurrent(epoch) else { return }

        lastInput = (proposal.sourceObservation.frameID, LiveClock.monotonicNanoseconds())
        if frontBefore != pid { coveredFrameID = proposal.sourceObservation.frameID }
        focusBeforeChord = nil
        if let window {
            if cachedDisplays.isEmpty { await refreshDisplays() }
            offSpaceWorkWindow = nil
            windowSnapshots[window.windowID] = nil
            keyboardTarget = window
            keysFollowFocus = false
            if let display = ComputahWindowSelector.ownerDisplayID(for: window, displays: cachedDisplays) { shownDisplayID = display }
            await finish()
        } else {
            // Whatever has the focus now isn't this app, or not a window of it: keys would go to someone else.
            keyboardTarget = nil
            openedApp = pid
            keysFollowFocus = false
            switch seen {
            case .offSpace: await finish(("off_space", "\(name) has a window on another Space, and macOS did not switch to it."))
            case .minimized: await finish(("window_minimized", "\(name)'s window is minimized and could not be restored."))
            case .onScreen: await finish(("focus_blocked", "\(name) has an open window, but macOS did not bring it to the front."))
            case nil: await finish(("no_window", "\(name) is running, but it has no open window. Its menu can make one, like menu File > New."))
            }
        }
    }
}

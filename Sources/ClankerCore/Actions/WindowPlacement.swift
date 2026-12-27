import AppKit
import ApplicationServices
import Carbon

/// Where the `window` line of a script puts a window. Title bars can't be dragged from the background, and macOS has
/// no shortcut for this that every app listens to.
enum WindowPlacement: String, CaseIterable {
    case left, right, top, bottom, fill, center, minimize, fullscreen

    /// `area` is the screen without menu bar and Dock. Nil for the two that aren't a frame.
    func frame(in area: CGRect, size: CGSize) -> CGRect? {
        switch self {
        case .left: return CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        case .right: return CGRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
        case .top: return CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height / 2)
        case .bottom: return CGRect(x: area.minX, y: area.midY, width: area.width, height: area.height / 2)
        case .fill: return area
        case .center:
            let w = min(size.width, area.width)
            let h = min(size.height, area.height)
            return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        case .minimize, .fullscreen: return nil
        }
    }

    /// The screen a window is on, without menu bar and Dock, measured from the top left like windows are.
    @MainActor static func area(around window: CGRect) -> CGRect? {
        guard let primary = NSScreen.screens.first?.frame.height else { return nil }
        func flipped(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: primary - r.maxY, width: r.width, height: r.height) }
        let screen = NSScreen.screens.first { flipped($0.frame).contains(CGPoint(x: window.midX, y: window.midY)) } ?? NSScreen.main
        return screen.map { flipped($0.visibleFrame) }
    }

    /// Asks the app itself to move its window. False when it has no such window or won't be moved. A busy app takes
    /// its time over every question, so none of this may run on the main thread.
    nonisolated func apply(to window: ComputahWindowInfo, area: CGRect?) async -> Bool {
        guard let pidT = pid_t(exactly: window.pid), pidT > 0,
              !SystemOverlayKeyboard.isScreenLocked(), !IsSecureEventInputEnabled() else { return false }
        let app = AXUIElementCreateApplication(pidT)
        AXUIElementSetMessagingTimeout(app, 1)
        let box = window.bounds.cgRect, all = app.elements(kAXWindowsAttribute)
        guard let target = all.first(where: { w in w.frame.map { abs($0.midX - box.midX) < 40 && $0.intersects(box) } == true && w.text(kAXTitleAttribute) == window.title })
            ?? all.first(where: { $0.frame == box }) else { return false }
        AXUIElementSetMessagingTimeout(target, 1)
        let isFull = target.isTrue("AXFullScreen")
        func set(_ name: String, _ v: CFTypeRef) -> Bool { AXUIElementSetAttributeValue(target, name as CFString, v) == .success }
        /// True once `done` is, looked at for as long as macOS takes over its window animations.
        func settles(_ done: () -> Bool) async -> Bool {
            for _ in 0..<40 {
                if Task.isCancelled || SystemOverlayKeyboard.isScreenLocked() || IsSecureEventInputEnabled() { return false }
                if done() { return true }
                try? await Task.sleep(for: .milliseconds(75))
            }
            guard !Task.isCancelled, !SystemOverlayKeyboard.isScreenLocked(), !IsSecureEventInputEnabled() else { return false }
            return done()
        }
        if self == .fullscreen {
            let sent = set("AXFullScreen", (isFull ? kCFBooleanFalse : kCFBooleanTrue)!)
            return sent ? await settles { target.isTrue("AXFullScreen") != isFull } : false
        }
        if isFull {
            guard set("AXFullScreen", kCFBooleanFalse) else { return false }
            // The attribute changes when the animation starts; until it ends the window ignores being moved.
            var last: CGRect?
            _ = await settles { defer { last = target.frame }; return !target.isTrue("AXFullScreen") && target.frame == last && last != box }
            try? await Task.sleep(for: .milliseconds(300))
        }
        if self == .minimize {
            return await settles { set(kAXMinimizedAttribute, kCFBooleanTrue) && target.isTrue(kAXMinimizedAttribute) }
        }
        guard !Task.isCancelled, let area, let wanted = frame(in: area, size: target.frame?.size ?? box.size) else { return false }
        let startFrame = target.frame ?? box
        var origin = wanted.origin, size = wanted.size
        guard let place = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return false }
        // Size first so it fits where it goes, and again because an app may have cut it to the old screen edge.
        // Stop early only once the frame moved measurably closer to `wanted` and stopped changing across 2 polls.
        let startPosDist = hypot(startFrame.minX - origin.x, startFrame.minY - origin.y)
        let startSizeDist = abs(startFrame.width - size.width) + abs(startFrame.height - size.height)
        var lastFrame: CGRect?
        var stableTicks = 0
        return await settles {
            _ = set(kAXSizeAttribute, extent)
            let moved = set(kAXPositionAttribute, place)
            _ = set(kAXSizeAttribute, extent)
            guard moved, let now = target.frame else { return false }
            if abs(now.minX - origin.x) < 2 && abs(now.minY - origin.y) < 2 { return true }
            let movedCloser = hypot(now.minX - origin.x, now.minY - origin.y) < startPosDist - 2
                || (abs(now.width - size.width) + abs(now.height - size.height)) < startSizeDist - 2
            if movedCloser && now == lastFrame {
                stableTicks += 1
                if stableTicks >= 2 { return true }
            } else {
                stableTicks = 0
            }
            lastFrame = now
            return false
        }
    }
}

extension LiveCompanionController {
    /// `window left`: moves the window the agent works in, or without one the window in front.
    func executePlaceWindow(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch, startNS = LiveClock.monotonicNanoseconds()
        var receipt = ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "window", elapsedMS: 0)
        if let place = proposal.payload.text.flatMap(WindowPlacement.init(rawValue:)) {
            let windows = (try? await client.listWindows()) ?? []
            let target = await commandTarget(in: windows, client: client)
            guard isCurrent(epoch) else { return }
            let moved = if let window = target?.window { await placeWindow(window, place) } else { false }
            if !moved {
                if SystemOverlayKeyboard.isScreenLocked() {
                    receipt = .refused(proposal, since: startNS, code: "screen_locked", message: "Screen is locked.")
                } else if IsSecureEventInputEnabled() {
                    receipt = .refused(proposal, since: startNS, code: "secure_input", message: "Secure input is active.")
                } else {
                    receipt = .refused(proposal, since: startNS, code: "window_unmoved", message: "That window can't be moved.")
                }
            }
        } else {
            receipt = .refused(proposal, since: startNS, code: "invalid_action", message: "Say window and one of: \(WindowPlacement.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        guard isCurrent(epoch) else { return }
        Self.log("window ok=\(receipt.ok) \(receipt.refusalCode ?? "")")
        // Every window has a new place: nothing seen before still holds.
        if receipt.ok { windowSnapshots.removeAll() }
        let doneNS = LiveClock.monotonicNanoseconds()
        let settleMS = receipt.ok ? Int((450.0 * outcomeTimeScale).rounded()) : 0
        if settleMS > 0 { try? await Task.sleep(for: .milliseconds(settleMS)) }
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, doneNS: doneNS, minFrameNS: LiveClock.monotonicNanoseconds(), endsReply: true)
    }
}

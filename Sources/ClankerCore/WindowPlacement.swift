import AppKit
import ApplicationServices

/// Where the `window` line of a script puts a window. Title bars can't be dragged from the background, and macOS has
/// no shortcut for this that every app listens to.
enum WindowPlacement: String, CaseIterable {
    case left, right, top, bottom, fill, center, minimize, fullscreen

    /// `area` is the screen without menu bar and Dock. Nil for the two that aren't a frame.
    func frame(in area: CGRect, size: CGSize) -> CGRect? {
        switch self {
        case .left: CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        case .right: CGRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
        case .top: CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height / 2)
        case .bottom: CGRect(x: area.minX, y: area.midY, width: area.width, height: area.height / 2)
        case .fill: area
        case .center: CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        case .minimize, .fullscreen: nil
        }
    }

    /// Asks the app itself to move its window. False when it has no such window or won't be moved.
    @MainActor func apply(to window: ComputahWindowInfo) async -> Bool {
        let app = AXUIElementCreateApplication(pid_t(window.pid))
        AXUIElementSetMessagingTimeout(app, 1)
        func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        func frame(_ e: AXUIElement) -> CGRect {
            var r = CGRect.zero
            if let v = value(e, "AXFrame"), CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgRect, &r) }
            return r
        }
        let all = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let box = window.bounds.cgRect
        guard let target = all.first(where: { abs(frame($0).midX - box.midX) < 40 && frame($0).intersects(box) && (value($0, kAXTitleAttribute) as? String ?? "") == window.title })
            ?? all.first(where: { frame($0) == box }) else { return false }
        let isFull = value(target, "AXFullScreen") as? Bool == true
        func set(_ name: String, _ v: CFTypeRef) -> Bool { AXUIElementSetAttributeValue(target, name as CFString, v) == .success }
        if self == .fullscreen { return set("AXFullScreen", (isFull ? kCFBooleanFalse : kCFBooleanTrue)!) }
        if isFull {
            guard set("AXFullScreen", kCFBooleanFalse) else { return false }
            try? await Task.sleep(for: .milliseconds(1_200))
        }
        if self == .minimize { return set(kAXMinimizedAttribute, kCFBooleanTrue) }
        guard let primary = NSScreen.screens.first?.frame.height,
              let screen = NSScreen.screens.first(where: { CGRect(x: $0.frame.minX, y: primary - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height).contains(CGPoint(x: box.midX, y: box.midY)) }) ?? NSScreen.main
        else { return false }
        let area = CGRect(x: screen.visibleFrame.minX, y: primary - screen.visibleFrame.maxY, width: screen.visibleFrame.width, height: screen.visibleFrame.height)
        guard let wanted = self.frame(in: area, size: frame(target).size) else { return false }
        var origin = wanted.origin, size = wanted.size
        guard let place = AXValueCreate(.cgPoint, &origin), let extent = AXValueCreate(.cgSize, &size) else { return false }
        // Size first so it fits where it goes, and again because an app may have cut it to the old screen edge.
        _ = set(kAXSizeAttribute, extent)
        let moved = set(kAXPositionAttribute, place)
        _ = set(kAXSizeAttribute, extent)
        return moved
    }
}

extension LiveCompanionController {
    /// `window left`: moves the window the agent works in, or without one the window in front.
    func executePlaceWindow(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch, startNS = LiveClock.monotonicNanoseconds()
        var receipt = ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "window", elapsedMS: 0)
        let windows = (try? await client.listWindows()) ?? []
        if preferences.guideOnly {
            receipt = .refused(proposal, since: startNS, code: "guide_only", message: "Guide only is on. Explain or point instead.")
        } else if let place = proposal.payload.text.flatMap(WindowPlacement.init(rawValue:)) {
            let window = workWindow(in: windows) ?? focusedWindow(in: windows)
            let moved = if let window { await placeWindow(window, place) } else { false }
            if !moved { receipt = .refused(proposal, since: startNS, code: "window_unmoved", message: "That window can't be moved.") }
        } else {
            receipt = .refused(proposal, since: startNS, code: "invalid_action", message: "Say window and one of: \(WindowPlacement.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        guard isCurrent(epoch) else { return }
        Self.log("window ok=\(receipt.ok) \(receipt.refusalCode ?? "")")
        // Every window has a new place: nothing seen before still holds.
        windowSnapshots.removeAll()
        let doneNS = LiveClock.monotonicNanoseconds()
        try? await Task.sleep(for: .milliseconds(receipt.ok ? 450 : 0))
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, doneNS: doneNS, minFrameNS: LiveClock.monotonicNanoseconds(), endsReply: true)
    }
}

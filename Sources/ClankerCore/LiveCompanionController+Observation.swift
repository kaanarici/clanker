import AppKit
import Foundation
import ImageIO

/// Seeing the desk: displays, windows, the desk map, and the screenshots every action is grounded on.
extension LiveCompanionController {
    func refreshDisplays() async {
        guard let displays = try? await computahClient?.listDisplays(), !displays.isEmpty else { return }
        cachedDisplays = displays
        if let main = displays.first(where: \.isMain) {
            primaryDisplayHeight = CGFloat(main.bounds.height)
        }
    }

    /// Our own windows (composer, overlays) stay hidden from Terra unless the app marks them as practice surfaces.
    private func hiddenFromAgent(_ w: ComputahWindowInfo) -> Bool {
        w.pid == UInt32(ProcessInfo.processInfo.processIdentifier)
            && !(agentVisibleOwnWindowNumbers?() ?? []).contains(UInt32(truncatingIfNeeded: w.windowID))
    }

    func actionable(_ w: ComputahWindowInfo) -> Bool {
        !hiddenFromAgent(w) && w.onScreen && w.selectable && !w.minimized && !w.offSpace && !isPassedOver(w.windowID)
    }

    func isPassedOver(_ id: UInt64) -> Bool {
        passedOver.frameID == coordinator.latestObservation?.frameID && passedOver.windows.contains(id)
    }

    /// A standard window on another Space (the user swiped away, or it went full screen). The driver
    /// reaches it with element actions only, in the background.
    func reachableOffSpace(_ w: ComputahWindowInfo) -> Bool {
        !hiddenFromAgent(w) && w.offSpace && w.selectable && w.layer == 0
    }

    /// Front-to-back on-screen windows from the window server, skipping our own (unless practice surfaces),
    /// the menu bar, the Dock and other system chrome (layer 20 and above).
    public static func windowServerTopmost(at p: CGPoint, ownVisible: Set<UInt32>) -> ComputahWindowInfo? {
        windowServerFront(ownVisible: ownVisible) { $0.contains(p) }
    }

    /// The frontmost on-screen window of `pid` from the window server.
    public static func windowServerFrontWindow(pid: UInt32) -> ComputahWindowInfo? {
        // A full-screen browser can place a separate 68 pt toolbar above its actual window.
        windowServerFront(ownVisible: [], pid: pid) { $0.width > 90 && $0.height > 90 }
    }

    /// Passive floating overlays (a dictation HUD above layer 0, owned by an accessory app without keyboard
    /// focus) must never take clicks or typing from the app windows under them. Focused accessory panels
    /// (a search or launcher panel) stay clickable.
    public nonisolated static func isPassiveOverlayWindow(
        layer: Int,
        ownerName: String,
        isRegularApp: Bool,
        isFocusedApp: Bool
    ) -> Bool {
        if passThroughOwners.contains(ownerName) { return true }
        if layer > 0 && !isRegularApp && !isFocusedApp { return true }
        return false
    }

    private static func windowServerFront(ownVisible: Set<UInt32>, pid only: UInt32? = nil, where match: (CGRect) -> Bool) -> ComputahWindowInfo? {
        let own = Int(ProcessInfo.processInfo.processIdentifier)
        let focusedPID = only == nil ? accessibilityFocusedPID() : nil
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int, let num = w[kCGWindowNumber as String] as? Int,
                  let layer = w[kCGWindowLayer as String] as? Int, layer < 1000,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  only.map({ UInt32(pid) == $0 }) ?? true,
                  match(CGRect(x: x, y: y, width: width, height: height)) else { continue }
            if only != nil && layer != 0 { continue }
            if pid == own && !ownVisible.contains(UInt32(num)) { continue }
            if only == nil {
                let owner = w[kCGWindowOwnerName as String] as? String ?? ""
                let isRegular = layer == 0 || NSRunningApplication(processIdentifier: pid_t(pid))?.activationPolicy == .regular
                if isPassiveOverlayWindow(layer: layer, ownerName: owner, isRegularApp: isRegular, isFocusedApp: focusedPID == UInt32(pid)) {
                    continue
                }
            }
            return ComputahWindowInfo(windowID: UInt64(num), pid: UInt32(pid), title: w[kCGWindowName as String] as? String ?? "",
                                      bounds: ComputahRect(x: x, y: y, width: width, height: height), layer: Int32(layer))
        }
        return nil
    }

    /// System processes whose windows sit above apps but never take clicks for them.
    nonisolated private static let passThroughOwners: Set<String> = [
        "Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center",
        "NotificationCenter", "ControlCenter", "WindowManager", "screencaptureui", "Screenshot",
    ]

    /// The processes macOS asks through: permissions, passwords, Touch ID, an app it doesn't trust yet.
    nonisolated static let promptOwners: Set<String> = [
        "UserNotificationCenter", "SecurityAgent", "universalAccessAuthWarn", "CoreServicesUIAgent", "coreautha",
    ]

    /// Every prompt of that kind on screen.
    public static func windowServerPrompts() -> [CGRect] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard promptOwners.contains(w[kCGWindowOwnerName as String] as? String ?? ""), (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: b)
        }
    }

    /// The answer to such a prompt is the person's: an agent that could click Allow could grant itself anything.
    func refusalOverPrompt(at points: [CGPoint]) -> ComputahProtocolError? {
        guard let prompts = systemPrompts?(), points.contains(where: { p in prompts.contains { $0.contains(p) } }) else { return nil }
        return ComputahProtocolError(code: "system_prompt", message: "macOS is asking the user something there, and only they may answer. Nothing was sent. "
            + "Carry on with what isn't covered, or tell them with a label that it waits for them.")
    }

    /// The app that currently has keyboard focus, which can be a panel that never becomes frontmost.
    /// Uses the focused UI element (what keystrokes actually reach), falling back to the focused app.
    public static func accessibilityFocusedPID() -> UInt32? {
        let system = AXUIElementCreateSystemWide()
        for attribute in [kAXFocusedUIElementAttribute, kAXFocusedApplicationAttribute] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(system, attribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            var pid: pid_t = 0
            if AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 { return UInt32(pid) }
        }
        return nil
    }

    /// The window under a global point. The driver lists standard windows front to back, then floating
    /// ones, so a higher layer wins and list order breaks ties. Open/Save panels are drawn by a helper
    /// process the driver doesn't list; the point lands on the host app's panel window, whose lease acts for it.
    func topmostWindow(at pointCG: CGPoint, in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        guard let sys = systemWindowAt?(pointCG), !isPassedOver(sys.windowID) else { return listedWindow(at: pointCG, in: windows) }
        let candidate = windows.first { $0.windowID == sys.windowID && $0.pid == sys.pid } ?? sys
        if let page = pageWindow(under: candidate, in: windows), page.bounds.cgRect.contains(pointCG) { return page }
        guard sys.layer > 0 else { return candidate }

        // A regular app may have a transparent floating window that ignores mouse events.
        // Only cross that layer when accessibility and the front document agree on the hit.
        guard let hit = Self.accessibilityHit(at: pointCG) else { return nil }
        if hit.pid == sys.pid { return candidate }
        return documentUnderOverlay(at: pointCG, in: windows, hit: hit)
    }

    /// In full screen an app's tabs and toolbar are nameless windows of their own, above the one with the page and a
    /// little over its top edge. What shows through them belongs to the page, and so does the keyboard.
    func pageWindow(under bar: ComputahWindowInfo, in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        guard bar.layer == 0, bar.title.isEmpty else { return nil }
        let bar = (pid: bar.pid, box: bar.bounds.cgRect)
        return windows.first {
            let page = $0.bounds.cgRect
            return $0.pid == bar.pid && $0.layer == 0 && !$0.title.isEmpty && actionable($0)
                && page.width == bar.box.width && page.minX == bar.box.minX
                && bar.box.minY < page.minY && bar.box.maxY < page.minY + 60
        }
    }

    /// A driver refusal can name a newly visible window. Recheck the actual pointer
    /// recipient before moving the click and subsequent keyboard focus to it.
    func coveringPointerWindow(_ id: UInt64, at point: CGPoint, in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        guard let top = windows.first(where: { $0.windowID == id && actionable($0) && $0.bounds.cgRect.contains(point) })
        else { return nil }
        // Without a system hit test only the driver's normal document windows are eligible.
        guard systemWindowAt != nil else { return top.layer == 0 ? top : nil }
        guard let hit = topmostWindow(at: point, in: windows), hit.pid == top.pid, hit.windowID == id else { return nil }
        return top
    }

    struct WindowHit {
        let pid: UInt32
        let frame: CGRect?
    }

    func documentUnderOverlay(at point: CGPoint, in windows: [ComputahWindowInfo], hit: WindowHit) -> ComputahWindowInfo? {
        guard let frame = hit.frame, frame.contains(point),
              let document = windows.first(where: { $0.layer == 0 && actionable($0) && $0.bounds.cgRect.contains(point) }),
              document.pid == hit.pid, document.bounds.cgRect == frame,
              // Right after a request is typed the keyboard is in our own pill, which says nothing about the windows below.
              [document.pid, UInt32(ProcessInfo.processInfo.processIdentifier)].contains(systemFocusedPID?()) || (document.pid == keyboardTarget?.pid && document.windowID == keyboardTarget?.windowID),
              !windows.contains(where: { $0.windowID != document.windowID && $0.pid == hit.pid && $0.layer == 0 &&
                                          actionable($0) && $0.bounds.cgRect == frame })
        else { return nil }
        return document
    }

    private static func accessibilityHit(at point: CGPoint) -> WindowHit? {
        var element: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element, AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        func frame() -> CGRect? {
            var w: CFTypeRef?, p: CFTypeRef?, s: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &w) == .success,
                  let w, CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
            let window = w as! AXUIElement
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
                  AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success,
                  let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
                  AXValueGetValue(p as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: origin, size: size)
        }
        return WindowHit(pid: UInt32(pid), frame: frame())
    }

    private func listedWindow(at pointCG: CGPoint, in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        windows.enumerated()
            .filter { actionable($0.element) && $0.element.bounds.contains(x: Double(pointCG.x), y: Double(pointCG.y)) }
            .min { ($1.element.layer, $0.offset) < ($0.element.layer, $1.offset) }?
            .element
    }

    /// Where `type` and `key` go: the frontmost app's focused window.
    func focusedWindow(in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        if let pid = systemFocusedPID?(), pid != UInt32(ProcessInfo.processInfo.processIdentifier) {
            let own = windows.filter { $0.pid == pid && actionable($0) && $0.layer == 0 }
            // A focused system panel (search) isn't leasable; keystrokes reach it through the frontmost app's lease.
            if let w = own.first(where: \.focused) ?? own.first { return w }
        }
        let eligible = windows.filter { actionable($0) && $0.layer == 0 }
        guard let front = eligible.first else { return nil }
        return eligible.first { $0.pid == front.pid && $0.focused } ?? front
    }

    func workWindow(in windows: [ComputahWindowInfo]) -> ComputahWindowInfo? {
        guard var kt = keyboardTarget else { return nil }
        if let windowBefore, !windows.contains(where: { $0.windowID == kt.windowID }) { kt = windowBefore }
        guard let i = windows.firstIndex(where: {
            $0.windowID == kt.windowID && $0.pid == kt.pid && (actionable($0) || reachableOffSpace($0))
        }) else { return nil }
        return windows[..<i].first { $0.pid == kt.pid && $0.layer == 0 && actionable($0) && pageWindow(under: $0, in: windows)?.windowID != kt.windowID } ?? windows[i]
    }

    struct ReviewScene {
        let frameID: UInt64
        let windows: [ComputahWindowInfo]
        let grid: LumaGrid?
        let keyboard: ComputahWindowInfo?
    }

    /// Driver leases are acquired after review. Never treat that fresh lease as evidence that
    /// the user saw this window, or let a new sheet inherit a decision about its parent.
    func reviewedObservation(_ source: Observation, to target: ComputahWindowInfo, at point: CGPoint?,
                            client: ComputahProcessClient) async throws -> Observation? {
        guard let scene = reviewScenes.last(where: { $0.frameID == source.frameID }),
              let before = scene.grid else { return nil }
        let offSpace = source.snapshotID.hasPrefix(Self.offSpacePrefix)
        func recipient(_ windows: [ComputahWindowInfo], keyboard: ComputahWindowInfo?) -> ComputahWindowInfo? {
            if offSpace { return windows.first { $0.windowID == source.windowID && reachableOffSpace($0) } }
            if let point { return listedWindow(at: point, in: windows) }
            return keyboard
        }
        func matches(_ w: ComputahWindowInfo?) -> Bool {
            guard let w else { return false }
            return w.windowID == target.windowID && w.pid == target.pid && w.title == target.title
                && w.bounds == target.bounds && w.offSpace == target.offSpace
        }
        guard matches(recipient(scene.windows, keyboard: scene.keyboard)) else { return nil }

        let (snapshot, image) = try await observeWindowWithImage(target, client: client, screenshot: offSpace)
        guard snapshot.windowID == target.windowID, isCurrent(source.epoch) else { return nil }
        let jpeg: Data
        if offSpace {
            guard let image, let data = Self.imageData(fromDataURL: image.dataURL) else { return nil }
            jpeg = data
        } else {
            let shot = try await captureScreen(source.transform.displayID, minFrameNS: LiveClock.monotonicNanoseconds())
            guard source.transform.imagePixelSize == CGSize(width: shot.width, height: shot.height) else { return nil }
            jpeg = shot.jpegData
        }
        guard let after = LumaGrid(jpeg: jpeg) else { return nil }
        if !before.matches(after, inside: target.bounds.cgRect, on: source.windowBoundsCG),
           try await !looksTheSameWithinABlink(since: source, before: before, after: after, target: target) {
            guard await onlyTheSurroundingsMoved(since: source, to: snapshot, before: before, after: after, target: target, at: point) else { return nil }
        }
        let windows = try await client.listWindows()
        let keyboard = keysFollowFocus ? focusedWindow(in: windows) : workWindow(in: windows)
        guard matches(recipient(windows, keyboard: keyboard)),
              let latest = coordinator.latestObservation, source.matchesLiveTarget(latest),
              isCurrent(source.epoch) else { return nil }
        return snapshot
    }

    func control(of window: ComputahWindowInfo, at point: CGPoint) async -> ControlUnderPoint? {
        guard let controlAt else { return nil }
        return await Task.detached { ControlUnderPoint.settled(point) { controlAt(window.pid, $0) } }.value
    }

    /// What a waiting approval is about: the control, and what the form around it says.
    struct ReviewedControl {
        let frameID: UInt64
        let control: ControlUnderPoint
        let form: [String]
    }

    func noteReviewedControl(_ review: ActionReviewRequest, at point: CGPoint) async {
        reviewedControl = nil
        guard isLive, let client = computahClient, let windows = try? await client.listWindows(),
              let target = topmostWindow(at: point, in: windows), let snapshot = try? await observeWindow(target, client: client) else { return }
        guard let control = await control(of: target, at: point), control.isControl else { return }
        reviewedControl = ReviewedControl(frameID: review.sourceObservation.frameID, control: control, form: Self.form(snapshot))
    }

    private static func form(_ window: Observation) -> [String] {
        window.computahElements.filter { e in
            ["TextField", "TextArea", "ComboBox", "SearchField", "CheckBox", "RadioButton", "PopUpButton"].contains { e.role.hasSuffix($0) }
        }.map { "\($0.role)|\($0.label)|\($0.value ?? "")|\($0.flags.filter { $0 != "focused" }.joined(separator: ","))" }
    }

    /// A page with a moving ad never looks the same twice. The approval still stands when the control is the same one
    /// in the same place, nothing around it changed, the form says what it said, and most of the window kept still.
    /// A text cursor blinks, and on a small screen that alone looks like a change. A changed letter is no bigger, so a
    /// speck is never waved through: the window has to look exactly as it did, once, within about one blink.
    private func looksTheSameWithinABlink(since source: Observation, before: LumaGrid, after: LumaGrid, target: ComputahWindowInfo) async throws -> Bool {
        let window = target.bounds.cgRect, display = source.windowBoundsCG
        guard !source.snapshotID.hasPrefix(Self.offSpacePrefix),
              let changed = before.changedCells(after, inside: window, on: display), changed <= 8 else { return false }
        let end = ContinuousClock.now + .milliseconds(1_200)
        while ContinuousClock.now < end, isCurrent(source.epoch) {
            try await Task.sleep(for: .milliseconds(80))
            let shot = try await captureScreen(source.transform.displayID, minFrameNS: LiveClock.monotonicNanoseconds())
            if let again = LumaGrid(jpeg: shot.jpegData), before.matches(again, inside: window, on: display) { return true }
        }
        return false
    }

    private func onlyTheSurroundingsMoved(since source: Observation, to snapshot: Observation, before: LumaGrid, after: LumaGrid,
                                          target: ComputahWindowInfo, at point: CGPoint?) async -> Bool {
        guard let point, let seen = reviewedControl, seen.frameID == source.frameID,
              let now = await control(of: target, at: point) else { return false }
        let sameControl = now.role == seen.control.role && now.name == seen.control.name
            && abs(now.frame.midX - seen.control.frame.midX) < 3 && abs(now.frame.midY - seen.control.frame.midY) < 3
        let sameForm = Self.form(snapshot) == seen.form
        let display = source.windowBoundsCG
        let spot = CGPoint(x: (point.x - display.minX) / display.width, y: (point.y - display.minY) / display.height)
        let sameSpot = before.matches(after, around: spot), changed = before.changedShare(after, inside: target.bounds.cgRect, on: display)
        Self.log(String(format: "approved scene moved: control=%@ form=%@ spot=%@ changed=%.2f", "\(sameControl)", "\(sameForm)", "\(sameSpot)", changed))
        return sameControl && sameForm && sameSpot && changed < 0.35
    }

    /// Display names by id, as the desk map shows them.
    var displayNames: [UInt32: String] {
        let descriptors = displayDescriptorsOverride ?? ComputahDesktopContext.describeLiveDisplays(cachedDisplays)
        return Dictionary(descriptors.map { ($0.info.displayID, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    private func deskMap(windows: [ComputahWindowInfo], shownDisplayID: UInt32) -> String {
        if let app = capturePipeline.sharedApplicationID {
            return "Sharing only \(app). Guide-only mode is active. Explain and annotate only."
        }
        if capturePipeline.restricted { return "Some apps are hidden. Guide only. Explain and annotate only." }
        if displayScreenshotProvider != nil, let fixtureDesktopContext { return fixtureDesktopContext }
        let displayNames = self.displayNames
        let map = ComputahDesktopContext.format(
            displays: cachedDisplays,
            descriptors: displayDescriptorsOverride,
            windows: windows.filter { !hiddenFromAgent($0) },
            apps: cachedApps,
            focusedWindowID: focusedWindow(in: windows)?.windowID,
            shownDisplayID: shownDisplayID,
            composerDisplayID: displayForNewTask?(),
            cursorDisplayID: preferredDisplayForComposerSummon()
        )
        // An app can be frontmost with no windows (just launched); say so, plus where keystrokes go.
        let defaultBrowserID = AppLaunch.defaultBrowserBundleID()
        let appName = { (pid: UInt32?) in pid.flatMap { p in NSRunningApplication(processIdentifier: pid_t(p))?.localizedName } }
        let taggedAppName = { (pid: UInt32?) -> String? in
            guard let p = pid, let app = NSRunningApplication(processIdentifier: pid_t(p)) else { return nil }
            return AppLaunch.annotatedAppName(for: app, defaultBrowserID: defaultBrowserID)
        }
        var lines = [map]
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .compactMap { AppLaunch.annotatedAppName(for: $0, defaultBrowserID: defaultBrowserID) }
        if !running.isEmpty { lines.append("Running apps: \(running.joined(separator: ", "))") }
        if let front = taggedAppName(NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) }) {
            lines.append("Frontmost app: \(front)")
        }
        if let focus = appName(systemFocusedPID?()) { lines.append("Keyboard focus: \(focus)") }
        let elsewhere = windows.filter(reachableOffSpace).prefix(8).compactMap { w -> String? in
            guard let name = taggedAppName(w.pid) else { return nil }
            let disp = ComputahWindowSelector.ownerDisplayID(for: w, displays: cachedDisplays).flatMap { displayNames[$0] }
            let onDisp = disp.map { " on \($0)" } ?? ""
            return w.title.isEmpty ? "\(name)\(onDisp)" : "\(name) (\(w.title.prefix(40)))\(onDisp)"
        }
        if !elsewhere.isEmpty { lines.append("Windows on other desktops (open brings one here): \(elsewhere.joined(separator: ", "))") }
        if let w = offSpaceWorkWindow { lines.append(Self.offSpaceLine(app: appName(w.pid) ?? "the app", title: w.title)) }
        if preferences.appNotesEnabled, !appNotes.isEmpty {
            var visibleNames: [String] = []
            if let front = appName(NSWorkspace.shared.frontmostApplication.map { UInt32($0.processIdentifier) }) {
                visibleNames.append(front)
            }
            if let focus = appName(systemFocusedPID?()) { visibleNames.append(focus) }
            if let kt = keyboardTarget, let targetName = appName(kt.pid) { visibleNames.append(targetName) }
            for w in windows where !hiddenFromAgent(w) && w.onScreen {
                if let name = appName(w.pid) ?? cachedApps.first(where: { $0.pid == w.pid })?.name {
                    visibleNames.append(name)
                }
            }
            if let section = AppNotesStore.promptSection(forActiveApps: visibleNames, notes: appNotes) {
                lines.append(section)
            }
        }
        if preferences.guideOnly {
            lines.append("Guide-only mode is active: explain, point, circle, spotlight, label, or show widgets only; never open apps, click, drag, scroll, type, or press keys.")
        }
        if systemPrompts?().isEmpty == false {
            lines.append("macOS is asking the user for a permission or password. Only they may answer: never click it. Do the task around it as if it weren't there.")
        }
        if let drawings = drawingsSummary() { lines.append(drawings) }
        return lines.joined(separator: "\n")
    }

    func captureScreen(_ id: UInt32, minFrameNS: UInt64 = 0) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect) {
        if let provider = displayScreenshotProvider { return try await provider(id) }
        return try await capturePipeline.captureDisplaySnapshot(
            displayID: id,
            maxSide: 1280,
            keepingOwnWindows: agentVisibleOwnWindowNumbers?() ?? [],
            minFrameNS: minFrameNS
        )
    }

    /// Captures the display Terra is looking at, builds the desk map, and registers the screenshot
    /// as the observation every following tool call is grounded on.
    @discardableResult
    public func observeScreen(displayID: UInt32? = nil, minFrameNS: UInt64 = 0) async throws -> (observation: Observation, frame: CapturedFrame) {
        guard let client = computahClient else {
            throw ComputahClientError.binaryNotFound("Live computah driver is not started")
        }
        if cachedDisplays.isEmpty { await refreshDisplays() }
        let target = displayID ?? shownDisplayID ?? displayForNewTask?() ?? cachedDisplays.first(where: \.isMain)?.displayID ?? CGMainDisplayID()

        let windows: [ComputahWindowInfo]
        let shot: (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)
        if capturePipeline.restricted {
            windows = []
            shot = try await captureScreen(target, minFrameNS: minFrameNS)
        } else if displayID == nil, followWorkWindow, let kt = keyboardTarget {
            windows = (try? await client.listWindows()) ?? []
            if let work = windows.first(where: { $0.windowID == kt.windowID && reachableOffSpace($0) }),
               let seen = try? await observeOffSpaceWindow(work, windows: windows, client: client) {
                return seen
            }
            shot = try await captureScreen(target, minFrameNS: minFrameNS)
        } else {
            // Overlap window listing with warm display capture so both complete together instead of serially.
            async let windowsTask = client.listWindows()
            async let shotTask = captureScreen(target, minFrameNS: minFrameNS)
            windows = (try? await windowsTask) ?? []
            shot = try await shotTask
        }
        offSpaceWorkWindow = nil
        if !Set(windows.map(\.pid)).isSubset(of: cachedApps.map(\.pid)), let apps = try? await client.listApps() {
            cachedApps = apps
        }
        shownDisplayID = target

        let display = cachedDisplays.first { $0.displayID == target }
        return registerScreenshot(
            shot.jpegData, size: CGSize(width: shot.width, height: shot.height), windowID: UInt64(target),
            title: capturePipeline.sharedApplicationID ?? displayNames[target] ?? "Display \(target)",
            boundsCG: display?.bounds.cgRect ?? shot.boundsCG, displayID: target, scale: CGFloat(display?.scale ?? 2.0),
            snapshotPrefix: "screen-\(target)", windows: windows, deskMapDisplayID: target)
    }

    /// The display as it is now, for a helper: seen through the main agent's observation, which stays the current one,
    /// so nothing the main agent has planned goes stale. Nil while it looks at a single window on another desktop.
    func helperScreen() async -> (observation: Observation, frame: CapturedFrame)? {
        guard isLive else { return nil }
        if coordinator.latestObservation == nil { _ = try? await observeScreen() }
        guard let obs = coordinator.latestObservation, !obs.snapshotID.hasPrefix(Self.offSpacePrefix),
              let shot = try? await captureScreen(obs.transform.displayID) else { return nil }
        return (obs, CapturedFrame(frameID: obs.frameID, width: shot.width, height: shot.height, windowID: obs.windowID,
                                   windowBoundsCG: obs.windowBoundsCG, displayID: obs.transform.displayID,
                                   displayScale: obs.transform.backingScaleFactor, lumaGrid16x16: [], targetCropHash: obs.frameID, jpegData: shot.jpegData))
    }

    /// Publishes a screenshot and registers it as the observation the following tool calls are grounded on.
    private func registerScreenshot(_ jpeg: Data, size: CGSize, windowID: UInt64, title: String, boundsCG: CGRect,
                                    displayID: UInt32, scale: CGFloat, snapshotPrefix: String,
                                    windows: [ComputahWindowInfo], deskMapDisplayID: UInt32) -> (observation: Observation, frame: CapturedFrame) {
        nextScreenFrameID += 1
        lastScreenGrid = LumaGrid(jpeg: jpeg)
        let frameID = nextScreenFrameID
        if reviewScenes.count == 2 { reviewScenes.removeFirst() }
        reviewScenes.append(ReviewScene(frameID: frameID, windows: windows, grid: lastScreenGrid,
                                        keyboard: keysFollowFocus ? focusedWindow(in: windows) : workWindow(in: windows)))
        latestFrameCGImage = CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let frame = CapturedFrame(
            frameID: frameID, width: Int(size.width), height: Int(size.height),
            windowID: windowID, windowBoundsCG: boundsCG, displayID: displayID, displayScale: scale,
            lumaGrid16x16: [], targetCropHash: frameID, jpegData: jpeg
        )
        capturePipeline.mailbox.publish(frame)
        let obs = Observation(
            frameID: frameID, epoch: coordinator.stateEpoch, displayGeneration: coordinator.displayGeneration,
            windowID: windowID, windowTitle: title, windowBoundsCG: boundsCG,
            transform: CoordinateTransform(
                displayGeneration: coordinator.displayGeneration, displayID: displayID,
                primaryDisplayHeight: primaryDisplayHeight, targetBoundsCG: boundsCG,
                imagePixelSize: size, backingScaleFactor: scale
            ),
            snapshotID: "\(snapshotPrefix)-\(frameID)",
            regionRevision: frameID, targetRegionHash: frameID,
            desktopContext: deskMap(windows: windows, shownDisplayID: deskMapDisplayID)
        )
        coordinator.registerObservation(obs)
        return (obs, frame)
    }

    nonisolated static func offSpaceLine(app: String, title: String) -> String {
        let name = title.isEmpty ? app : "\(app) — \"\(title.prefix(48))\""
        return "Working in \(name) on another desktop: the screenshot shows only that window. "
            + "Clicks press its controls and typing goes to it; dragging and hovering can't reach it there."
    }

    /// Shows Terra the off-Space work window: the driver's screenshot of that window becomes the
    /// observation, and the window's accessibility snapshot is kept for turning clicks into element actions.
    private func observeOffSpaceWindow(_ w: ComputahWindowInfo, windows: [ComputahWindowInfo],
                                       client: ComputahProcessClient) async throws -> (observation: Observation, frame: CapturedFrame) {
        let (windowObs, image) = try await observeWindowWithImage(w, client: client, screenshot: true)
        guard let image, let jpeg = Self.imageData(fromDataURL: image.dataURL) else {
            throw ComputahClientError.invalidResponse("no screenshot of the off-Space window")
        }
        windowSnapshots[w.windowID] = windowObs
        offSpaceWorkWindow = w
        let bounds = image.capturedBounds.cgRect.isEmpty ? windowObs.windowBoundsCG : image.capturedBounds.cgRect
        let displayID = ComputahWindowSelector.ownerDisplayID(for: w, displays: cachedDisplays) ?? shownDisplayID ?? 0
        return registerScreenshot(
            jpeg, size: CGSize(width: Int(image.width), height: Int(image.height)), windowID: w.windowID, title: w.title,
            boundsCG: bounds, displayID: displayID, scale: CGFloat(cachedDisplays.first { $0.displayID == displayID }?.scale ?? 2.0),
            snapshotPrefix: "\(Self.offSpacePrefix)\(w.windowID)", windows: windows, deskMapDisplayID: shownDisplayID ?? displayID)
    }

    nonisolated static let offSpacePrefix = "offspace-"

    nonisolated static func imageData(fromDataURL url: String) -> Data? {
        guard let comma = url.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
    }

    func observeWindow(_ w: ComputahWindowInfo, client: ComputahProcessClient) async throws -> Observation {
        try await observeWindowWithImage(w, client: client, screenshot: false).0
    }

    /// Leases (cached per window) and observes the window an action targets. Without a screenshot the
    /// driver still calibrates points to window coordinates, and the fresh snapshot id passes its stale checks.
    private func observeWindowWithImage(_ w: ComputahWindowInfo, client: ComputahProcessClient,
                                        screenshot: Bool) async throws -> (Observation, ComputahCapturedImage?) {
        var lastError: Error = ComputahClientError.missingLease
        for _ in 0..<2 {
            do {
                let lease: ComputahStartResponse
                if let cached = leases[w.windowID] {
                    lease = cached
                } else {
                    lease = try await client.startLease(ComputahStartRequest(
                        sessionID: "computah-live", pid: w.pid, windowID: w.windowID, deliveryMode: .background, resetUserStop: true
                    ))
                    leases[w.windowID] = lease
                }
                let resp = try await client.observe(ComputahObserveRequest(
                    leaseID: lease.leaseID, generation: lease.generation, windowID: w.windowID, disableDiffing: true, includeScreenshot: screenshot
                ))
                let bounds = resp.bounds.cgRect
                return (Observation(
                    frameID: 0, epoch: coordinator.stateEpoch, displayGeneration: coordinator.displayGeneration,
                    windowID: resp.windowID, windowTitle: resp.title, windowBoundsCG: bounds,
                    transform: CoordinateTransform(
                        displayGeneration: coordinator.displayGeneration, displayID: 0, primaryDisplayHeight: primaryDisplayHeight,
                        targetBoundsCG: bounds, imagePixelSize: bounds.size
                    ),
                    leaseID: resp.leaseID, leaseGeneration: resp.generation, snapshotID: resp.snapshotID,
                    regionRevision: 0, targetRegionHash: 0,
                    computahElements: resp.elements, computahScaleX: resp.scaleX, computahScaleY: resp.scaleY,
                    computahImageWidth: resp.imageWidth, computahImageHeight: resp.imageHeight
                ), resp.screenshot)
            } catch {
                lastError = error
                leases[w.windowID] = nil
            }
        }
        throw lastError
    }

    /// The display containing the focused app's front window, when the system can tell.
    func displayHoldingFocus() -> UInt32? {
        guard let pid = systemFocusedPID?(), pid != UInt32(ProcessInfo.processInfo.processIdentifier),
              let w = systemFrontWindow?(pid) else { return nil }
        let center = CGPoint(x: w.bounds.x + w.bounds.width / 2, y: w.bounds.y + w.bounds.height / 2)
        return cachedDisplays.first { $0.bounds.cgRect.contains(center) }?.displayID
    }
}

// MARK: - Waiting for what an action set off

/// Whether a window's web content is still arriving, and which page it shows.
public struct PageState: Equatable, Sendable {
    public var busy: Bool
    public var title: String
    public var url: String
    public init(busy: Bool, title: String = "", url: String = "") { (self.busy, self.title, self.url) = (busy, title, url) }
}

/// Reads `PageState` for one app's focused window through accessibility: the first web area under the window,
/// busy while it reports `AXElementBusy` or not `AXLoaded`. Nil for windows without web content.
final class PageWatcher: @unchecked Sendable {
    private let app: AXUIElement
    /// The web area found last time; reads run one at a time.
    private let lock = NSLock()
    private var web: AXUIElement?

    init(pid: UInt32) {
        app = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(app, 0.05)
    }

    func read() -> PageState? {
        lock.withLock { readLocked() }
    }

    private func readLocked() -> PageState? {
        guard let window = Self.element(app, kAXFocusedWindowAttribute) ?? Self.element(app, kAXMainWindowAttribute) else { return nil }
        if web.map({ Self.value($0, "AXURL") == nil && Self.value($0, kAXRoleAttribute) == nil }) ?? true { web = Self.webArea(in: window) }
        guard let web else { return nil }
        let busy = Self.value(web, "AXElementBusy") as? Bool == true || Self.value(web, "AXLoaded") as? Bool == false
        let url = (Self.value(web, "AXURL") as? URL)?.absoluteString ?? ""
        return PageState(busy: busy, title: Self.value(window, kAXTitleAttribute) as? String ?? "", url: url)
    }

    private static func value(_ e: AXUIElement, _ attribute: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success ? v : nil
    }

    private static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = value(e, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Breadth-first, a few levels and a few hundred nodes deep: web content sits under the window's groups.
    private static func webArea(in window: AXUIElement) -> AXUIElement? {
        var level = [window], seen = 0
        for _ in 0..<8 {
            var next: [AXUIElement] = []
            for e in level {
                if value(e, kAXRoleAttribute) as? String == "AXWebArea" { return e }
                seen += 1
                if seen > 400 { return nil }
                next += (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            level = next
        }
        return nil
    }
}

/// The target window's pixels and page just before an action.
struct ActionBaseline {
    let displayID: UInt32
    /// The target window in the display's normalized space, or the whole display.
    let region: CGRect
    let grid: [UInt8]
    /// Reads the target's page; nil when it shows no web content.
    let readPage: (@Sendable () -> PageState?)?
    let page: PageState?
}

extension LiveCompanionController {
    /// Records the target window's pixels and page before an action, so the wait after it can tell when the
    /// change it set off begins. The frame rate goes up so a change shows within a frame.
    /// `checkWebPage` is true only for actions that can trigger navigation/page loads (clicks, keys, submit);
    /// scrolling, dragging, and plain typing skip the expensive AX web-area walk completely.
    func actionBaseline(for window: ComputahWindowInfo, checkWebPage: Bool = true) async -> ActionBaseline? {
        guard isLive, let displayID = shownDisplayID,
              let display = cachedDisplays.first(where: { $0.displayID == displayID })?.bounds.cgRect, !display.isEmpty else { return nil }
        let pipeline = capturePipeline
        Task { await pipeline.setActiveFrameRateBoost(true) }
        let w = window.bounds.cgRect.intersection(display)
        let region = w.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1)
            : CGRect(x: (w.minX - display.minX) / display.width, y: (w.minY - display.minY) / display.height,
                     width: w.width / display.width, height: w.height / display.height)
        let pid = window.pid
        let read: (@Sendable () -> PageState?)?
        let page: PageState?
        if checkWebPage {
            let override = pageState, watcher = PageWatcher(pid: pid)
            let reader: @Sendable () -> PageState? = { if let override { return override(pid) }; return watcher.read() }
            page = await Task.detached { reader() }.value
            read = page == nil ? nil : reader
        } else {
            page = nil
            read = nil
        }
        var grid = await regionGrid(displayID, region)
        if grid == nil, regionLuma == nil, displayScreenshotProvider == nil, (try? await captureScreen(displayID)) != nil {
            grid = await regionGrid(displayID, region)
        }
        guard let grid else { return nil }
        return ActionBaseline(displayID: displayID, region: region, grid: grid, readPage: read, page: page)
    }

    /// The window being worked in, or without one the display below its menu bar, whose clock moves by itself.
    func waitBaseline() async -> ActionBaseline? {
        if let window = keyboardTarget { return await actionBaseline(for: window) }
        guard isLive, let displayID = shownDisplayID else { return nil }
        let region = CGRect(x: 0, y: 0.05, width: 1, height: 0.95)
        return await regionGrid(displayID, region).map { ActionBaseline(displayID: displayID, region: region, grid: $0, readPage: nil, page: nil) }
    }

    /// Mean luma of a 64×48 grid over `region` of the display, from the warm stream's latest frame.
    func regionGrid(_ displayID: UInt32, _ region: CGRect) async -> [UInt8]? {
        if let regionLuma { return await regionLuma(displayID, region) }
        return capturePipeline.latestWarmROILumaGrid(displayID: displayID, normalizedRect: region, columns: 64, rows: 48)?.grid
    }

    nonisolated static func differs(_ a: [UInt8]?, _ b: [UInt8]?) -> Bool {
        guard let a, let b, a.count == b.count else { return a != nil && b != nil }
        return zip(a, b).contains { abs(Int($0) - Int($1)) > 16 }
    }

    /// After an action, waits until what it set off has shown. The change has a short window to begin: the target
    /// window's pixels move, its page goes busy, or its title or address changes. A click first lights its button up,
    /// so what it opened counts only once the pixels hold still. Otherwise, without web content, the first changed
    /// frame is the result. Web content gets a longer window, since a link's page starts loading a moment
    /// after the click lands, and is done once it is no longer busy and its pixels have held still (its last image
    /// paints a moment after). Never longer than `motionCapMS` of motion without a page load (video, spinners)
    /// or `loadCapMS` in all.
    static let clickQuietMS = 120.0

    @discardableResult
    func awaitActionOutcome(_ baseline: ActionBaseline, doneNS: UInt64, epoch: UInt64, click: Bool = false) async -> Bool {
        let web = baseline.page != nil
        let startMS = web ? 400.0 : 110.0, quietMS = click ? Self.clickQuietMS : web ? 24.0 : 0, loadedQuietMS = 100.0, motionCapMS = 1_500.0, loadCapMS = 6_000.0
        var began = false, loading = false, busy = false, last: [UInt8]? = baseline.grid, lastChangeNS = doneNS
        var lastPagePollNS: UInt64 = 0
        var cachedPage: PageState? = baseline.page
        var trace: [String] = []
        let ms = { (ns: UInt64) in Double(ns &- doneNS) / 1e6 }
        while isCurrent(epoch), !Task.isCancelled {
            let grid = await regionGrid(baseline.displayID, baseline.region)
            let now = LiveClock.monotonicNanoseconds()
            // Poll AX web state at most every 24 ms instead of every 4 ms to avoid choking browser IPC.
            if let read = baseline.readPage, (lastPagePollNS == 0 || now &- lastPagePollNS >= 24_000_000) {
                cachedPage = await Task.detached { read() }.value
                lastPagePollNS = LiveClock.monotonicNanoseconds()
            }
            let page = cachedPage
            let t = ms(now)
            if Self.differs(grid, last) { lastChangeNS = now; last = grid; trace.append(String(format: "frame@%.0f", t)) }
            let wasBusy = busy
            busy = page?.busy == true
            if busy, !loading { loading = true; trace.append(String(format: "busy@%.0f", t)) }
            if wasBusy, !busy { lastChangeNS = now; trace.append(String(format: "loaded@%.0f", t)) }
            let navigated = page.map { $0.title != baseline.page?.title || $0.url != baseline.page?.url } ?? false
            if !began, Self.differs(grid, baseline.grid) || busy || navigated {
                began = true
                trace.append(String(format: "began@%.0f", t))
            }
            let still = t - ms(lastChangeNS) >= (loading ? loadedQuietMS : quietMS)
            let mayStillStart = web && !loading && !navigated && t < startMS
            if began, !busy, still, !mayStillStart { break }
            if !began, t >= startMS { break }
            if t >= (loading ? loadCapMS : motionCapMS) { trace.append("cap"); break }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        Self.log(String(format: "outcome changed=%@ waited=%.0fms %@", began ? "true" : "false",
                        ms(LiveClock.monotonicNanoseconds()), trace.joined(separator: " ")))
        return began
    }
}

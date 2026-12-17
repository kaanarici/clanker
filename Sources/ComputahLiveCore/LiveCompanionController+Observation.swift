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
        !hiddenFromAgent(w) && w.onScreen && w.selectable && !w.minimized && !w.offSpace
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

    /// Passive floating overlay windows (e.g. voice-dictation HUDs like Aqua Voice at layer > 0 owned by
    /// non-regular accessory apps that do not hold keyboard focus) must never steal clicks or typing from
    /// real app windows underneath them. Focused accessory panels (Spotlight, Raycast) remain clickable.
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
        if let sys = systemWindowAt?(pointCG) {
            return windows.first { $0.windowID == sys.windowID } ?? sys
        }
        return windows.enumerated()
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
        if let drawings = drawingsSummary() { lines.append(drawings) }
        return lines.joined(separator: "\n")
    }

    private func captureScreen(_ id: UInt32, minFrameNS: UInt64 = 0) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect) {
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

    /// Publishes a screenshot and registers it as the observation the following tool calls are grounded on.
    private func registerScreenshot(_ jpeg: Data, size: CGSize, windowID: UInt64, title: String, boundsCG: CGRect,
                                    displayID: UInt32, scale: CGFloat, snapshotPrefix: String,
                                    windows: [ComputahWindowInfo], deskMapDisplayID: UInt32) -> (observation: Observation, frame: CapturedFrame) {
        nextScreenFrameID += 1
        let frameID = nextScreenFrameID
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

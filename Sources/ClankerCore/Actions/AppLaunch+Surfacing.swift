import AppKit
import ApplicationServices
import Foundation

/// Bringing an app's window into view, wherever it is: behind others, minimized, or on another desktop.
extension AppLaunch {
    @MainActor static func activateAndSurface(_ app: NSRunningApplication) async {
        let pid = UInt32(app.processIdentifier)
        if app.isHidden { app.unhide() }

        func isFrontNow() -> Bool {
            app.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }

        let hadOnScreenWindow = hasOnScreenStandardWindow(pid: pid)
        if hadOnScreenWindow {
            // Fast in-process raise via Accessibility + AppKit activation for same-Space windows.
            raiseAppViaAccessibility(pid: pid)
            let activated = app.activate()
            for attempt in 0..<8 {
                if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) {
                    return
                }
                if attempt == 2 {
                    raiseAppViaAccessibility(pid: pid)
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            let isActiveAndRaised = (activated || isFrontNow()) && isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid)
            if let bundleURL = app.bundleURL, !isActiveAndRaised {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
                if hasOnScreenStandardWindow(pid: pid) {
                    raiseAppViaAccessibility(pid: pid)
                    for _ in 0..<12 {
                        if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) { break }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
            return
        }

        // Off-Space, full-screen, minimized, or windowless: deminiaturize first, then ask LaunchServices
        // to reopen without poisoning frontmost state via app.activate() beforehand.
        unminimizeFirstStandardWindow(pid: pid)
        if let bundleURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
        } else {
            _ = app.activate()
        }

        for _ in 0..<16 {
            if hasOnScreenStandardWindow(pid: pid) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        // App is in front (or activated) but its window stayed off screen (e.g. AppleSpacesSwitchOnActivate=0
        // or macOS dropped the Space swoosh). Actively surface it via its Window menu, then Dock icon.
        if !hasOnScreenStandardWindow(pid: pid) {
            if !isFrontNow() {
                _ = app.activate()
                try? await Task.sleep(for: .milliseconds(50))
            }
            if surfaceOffSpaceWindowViaWindowMenu(pid: pid, preferredTitle: nil) {
                for _ in 0..<24 {
                    if hasOnScreenStandardWindow(pid: pid) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            if !hasOnScreenStandardWindow(pid: pid), pressDockIcon(forPID: pid) {
                for _ in 0..<28 {
                    if hasOnScreenStandardWindow(pid: pid) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }

        if hasOnScreenStandardWindow(pid: pid) {
            raiseAppViaAccessibility(pid: pid)
            for _ in 0..<12 {
                if isFrontNow() && isTopmostStandardWindowOnOwnDisplay(pid: pid) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Pure selection of which item in an app's `Window` menu represents an off-Space window.
    /// Prefers an exact or truncated ("…") match against `preferredTitles`, falling back to the
    /// first enabled window entry after the last separator (where macOS lists open windows).
    static func pickWindowMenuItemIndex(
        titles: [String],
        preferredTitles: [String],
        enabledFlags: [Bool]
    ) -> Int? {
        let count = min(titles.count, enabledFlags.count)
        let normalizedPrefs = preferredTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let skipNames: Set<String> = [
            "bring all to front", "arrange in front", "minimize", "minimize all", "zoom",
            "fill", "center", "move & resize", "tile window to left of screen", "tile window to right of screen"
        ]

        func matchesPreferred(_ rawTitle: String) -> Bool {
            let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !t.isEmpty, !skipNames.contains(t) else { return false }
            for pref in normalizedPrefs {
                if t == pref || pref.contains(t) || t.contains(pref) { return true }
                // Handle macOS/browser middle or trailing ellipsis truncation ("Prefix…Suffix" or "Prefix…")
                if t.contains("…") {
                    let parts = t.split(separator: "…", omittingEmptySubsequences: true).map(String.init)
                    if !parts.isEmpty && parts.allSatisfy({ pref.contains($0) }) { return true }
                }
            }
            return false
        }

        for i in 0..<count where enabledFlags[i] {
            if matchesPreferred(titles[i]) { return i }
        }
        if let lastSep = (0..<count).last(where: { titles[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            for i in (lastSep + 1)..<count where enabledFlags[i] {
                let t = titles[i].trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !skipNames.contains(t.lowercased()) {
                    return i
                }
            }
        }
        return nil
    }

    /// Surfaces an off-Space or full-screen window of `pid` even when `AppleSpacesSwitchOnActivate == 0`
    /// or macOS left the app frontmost without switching Spaces. Tries the app's `Window` menu first
    /// (targeting `preferredTitle` if given), then falls back to pressing its Dock icon.
    @MainActor static func surfaceOffSpaceWindow(pid: UInt32, preferredTitle: String? = nil) -> Bool {
        if surfaceOffSpaceWindowViaWindowMenu(pid: pid, preferredTitle: preferredTitle) {
            return true
        }
        return pressDockIcon(forPID: pid)
    }

    private static func offSpaceStandardWindowTitles(pid: UInt32) -> [String] {
        let onList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let onIDs = Set(onList.compactMap { $0[kCGWindowNumber as String] as? Int })
        let allList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return allList.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int).map({ UInt32($0) == pid }) == true,
                  let num = w[kCGWindowNumber as String] as? Int, !onIDs.contains(num),
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  (b["Width"] ?? 0) > 90, (b["Height"] ?? 0) > 90,
                  let name = w[kCGWindowName as String] as? String, !name.isEmpty else { return nil }
            return name
        }
    }

    @MainActor static func surfaceOffSpaceWindowViaWindowMenu(pid: UInt32, preferredTitle: String?) -> Bool {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.35)
        guard let barItems = appAX.element(kAXMenuBarAttribute)?.elements(kAXChildrenAttribute) else { return false }
        var preferred: [String] = []
        if let t = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            preferred.append(t)
        }
        preferred.append(contentsOf: offSpaceStandardWindowTitles(pid: pid))

        // Prefer the "Window" menu, falling back to the menu right before "Help" (handles localized UI).
        var orderedMenus: [AXUIElement] = []
        if let winMenu = barItems.first(where: { $0.text(kAXTitleAttribute).lowercased() == "window" }) {
            orderedMenus.append(winMenu)
        }
        if barItems.count >= 2 {
            let secondLast = barItems[barItems.count - 2]
            if !orderedMenus.contains(where: { CFEqual($0, secondLast) }) {
                orderedMenus.append(secondLast)
            }
        }
        for barItem in orderedMenus {
            guard let items = barItem.elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute), !items.isEmpty else { continue }
            let titles = items.map { $0.text(kAXTitleAttribute) }
            let enabledFlags = items.map { $0.value(kAXEnabledAttribute) as? Bool ?? true }
            if let idx = pickWindowMenuItemIndex(titles: titles, preferredTitles: preferred, enabledFlags: enabledFlags) {
                if AXUIElementPerformAction(items[idx], kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    @MainActor static func pressDockIcon(forPID pid: UInt32) -> Bool {
        guard let targetApp = NSRunningApplication(processIdentifier: pid_t(pid)),
              let dock = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) else {
            return false
        }
        let targetURL = targetApp.bundleURL?.standardizedFileURL
        let targetName = targetApp.localizedName ?? ""
        let dockAX = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockAX, 0.35)
        for item in dockAX.elements(kAXChildrenAttribute).flatMap({ $0.elements(kAXChildrenAttribute) }) {
            let url = (item.value(kAXURLAttribute) as? URL)?.standardizedFileURL
            if url != nil && url == targetURL || !targetName.isEmpty && item.text(kAXTitleAttribute).caseInsensitiveCompare(targetName) == .orderedSame {
                return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    /// Sets AXFrontmost on the application and AXRaise on its focused/main/first standard window.
    private static func raiseAppViaAccessibility(pid: UInt32) {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        _ = AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

        let candidates = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { appAX.element($0) } + appAX.elements(kAXWindowsAttribute)
        if let window = candidates.first(where: { !$0.isTrue(kAXMinimizedAttribute) && isStandardSize($0) }) {
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }

    /// If the app has a minimized window and no visible standard window, deminiaturizes the first one.
    private static func unminimizeFirstStandardWindow(pid: UInt32) {
        let appAX = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        if let minimized = appAX.elements(kAXWindowsAttribute).first(where: { $0.isTrue(kAXMinimizedAttribute) }) {
            _ = AXUIElementSetAttributeValue(minimized, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    /// One that doesn't say how big it is counts.
    private static func isStandardSize(_ window: AXUIElement) -> Bool { window.frame.map { $0.width > 90 && $0.height > 90 } ?? true }

    private static func hasOnScreenStandardWindow(pid: UInt32) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? Int).map({ UInt32($0) == pid }) == true,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let width = b["Width"], let height = b["Height"] else { return false }
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            return isStandardOnScreenWindow(layer: layer, onScreen: onScreen, alpha: alpha, width: width, height: height)
        }
    }

    /// True when `pid`'s frontmost standard window sits at the top of WindowServer z-order on its own display
    /// (ignoring system chrome, our own process, and windows on other displays).
    static func isTopmostStandardWindowOnOwnDisplay(pid: UInt32) -> Bool {
        let ownPID = UInt32(ProcessInfo.processInfo.processIdentifier)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var standardWindows: [(pid: UInt32, rect: CGRect)] = []
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? Int,
                  UInt32(owner) != ownPID,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"] else { continue }
            let ownerName = w[kCGWindowOwnerName as String] as? String ?? ""
            if LiveCompanionController.passThroughOwners.contains(ownerName) { continue }
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? true
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard isStandardOnScreenWindow(layer: layer, onScreen: onScreen, alpha: alpha, width: width, height: height) else { continue }
            standardWindows.append((UInt32(owner), CGRect(x: x, y: y, width: width, height: height)))
        }
        guard let target = standardWindows.first(where: { $0.pid == pid }) else { return false }
        let targetCenter = CGPoint(x: target.rect.midX, y: target.rect.midY)
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        var displayBounds = target.rect
        if CGGetActiveDisplayList(16, &displayIDs, &count) == .success {
            for i in 0..<Int(count) {
                let bounds = CGDisplayBounds(displayIDs[i])
                if bounds.contains(targetCenter) {
                    displayBounds = bounds
                    break
                }
            }
        }
        for candidate in standardWindows {
            let center = CGPoint(x: candidate.rect.midX, y: candidate.rect.midY)
            if displayBounds.contains(center) || candidate.rect.intersects(target.rect) {
                return candidate.pid == pid
            }
        }
        return false
    }
}

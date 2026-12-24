import AppKit
import ApplicationServices
import Foundation

/// Bringing an app's window into view, wherever it is: behind others, minimized, or on another desktop.
extension AppLaunch {
    @MainActor static func bringForward(_ app: NSRunningApplication) async {
        guard let pid = app.pid else { return }
        if app.isHidden { app.unhide() }

        /// Raises the window as soon as one is on screen, again in case that was too early, until nothing covers it.
        func comesForward(within ticks: Int) async -> Bool {
            var seen = 0
            for _ in 0..<ticks {
                if isCovered(pid) != nil {
                    if seen == 0 || seen == 2 { raise(app, pid) }
                    seen += 1
                    let isFront = app.isActive || NSWorkspace.shared.frontmostApplication?.pid == pid
                    if isFront, isCovered(pid) == false { return true }
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            return false
        }

        if isCovered(pid) != nil {
            if await comesForward(within: 8) { return }
        } else {
            element(pid).elements(kAXWindowsAttribute).first { $0.isTrue(kAXMinimizedAttribute) }?.set(kAXMinimizedAttribute, false)
        }
        // Opened again the way the Dock does it, macOS switches desktops, and an app without a window makes one.
        // Activating it first would leave it in front with its window elsewhere.
        if let url = app.bundleURL { _ = try? await open(url) } else { app.activate() }
        _ = await comesForward(within: 20)
    }

    private static func raise(_ app: NSRunningApplication, _ pid: UInt32) {
        let ax = element(pid)
        ax.set(kAXFrontmostAttribute, true)
        let windows = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { ax.element($0) } + ax.elements(kAXWindowsAttribute)
        // One that doesn't say how big it is counts.
        if let window = windows.first(where: { !$0.isTrue(kAXMinimizedAttribute) && $0.frame.map { $0.width > 90 && $0.height > 90 } ?? true }) {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        app.activate()
    }

    /// Whether another app's window lies over the front one of `pid`. Nil when it has none on screen.
    private static func isCovered(_ pid: UInt32) -> Bool? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.compactMap { w -> (pid: Int, frame: CGRect)? in
            guard let owner = w[kCGWindowOwnerPID as String] as? Int, owner != ProcessInfo.processInfo.processIdentifier,
                  !LiveCompanionController.passThroughOwners.contains(w[kCGWindowOwnerName as String] as? String ?? ""),
                  let layer = w[kCGWindowLayer as String] as? Int, let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  isStandardOnScreenWindow(layer: layer, onScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? true,
                                           alpha: w[kCGWindowAlpha as String] as? Double ?? 1, width: frame.width, height: frame.height)
            else { return nil }
            return (owner, frame)
        }
        guard let own = windows.first(where: { $0.pid == Int(pid) }) else { return nil }
        return windows.first { $0.frame.intersects(own.frame) }?.pid != own.pid
    }

    /// Excludes the empty windows AppKit keeps off screen, see-through strips, overlays and full-screen toolbars.
    static func isStandardOnScreenWindow(layer: Int, onScreen: Bool, alpha: Double, width: Double, height: Double) -> Bool {
        layer == 0 && onScreen && alpha > 0.01 && width > 90 && height > 90
    }

    /// For someone who told macOS not to switch desktops with the app, and for when it doesn't: picks the window in the
    /// app's Window menu, or presses its Dock icon.
    @MainActor static func surfaceOffSpaceWindow(pid: UInt32, title: String) -> Bool {
        pickInWindowMenu(pid: pid, title: title) || pressDockIcon(pid: pid)
    }

    private static func pickInWindowMenu(pid: UInt32, title: String) -> Bool {
        let bar = element(pid).element(kAXMenuBarAttribute)?.elements(kAXChildrenAttribute) ?? []
        // In other languages, it is the one before Help.
        let menu = bar.first { $0.text(kAXTitleAttribute).lowercased() == "window" } ?? bar.dropLast().last
        let items = menu?.elements(kAXChildrenAttribute).first?.elements(kAXChildrenAttribute) ?? []
        let pick = pickWindowMenuItemIndex(titles: items.map { $0.text(kAXTitleAttribute) }, preferredTitles: [title],
                                           enabledFlags: items.map { $0.value(kAXEnabledAttribute) as? Bool ?? true })
        return pick.map { AXUIElementPerformAction(items[$0], kAXPressAction as CFString) == .success } ?? false
    }

    /// The item of a Window menu with one of these titles, or the first window it lists, which is after the last separator.
    static func pickWindowMenuItemIndex(titles: [String], preferredTitles: [String], enabledFlags: [Bool]) -> Int? {
        func plain(_ title: String) -> String { title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let commands: Set<String> = [
            "", "bring all to front", "arrange in front", "minimize", "minimize all", "zoom",
            "fill", "center", "move & resize", "tile window to left of screen", "tile window to right of screen"
        ]
        let titles = titles.map(plain), wanted = preferredTitles.map(plain).filter { !$0.isEmpty }
        let windows = titles.indices.filter { enabledFlags[$0] && !commands.contains(titles[$0]) }
        func isWanted(_ t: String) -> Bool {
            for pref in wanted {
                if t == pref || pref.contains(t) || t.contains(pref) { return true }
                let parts = t.split(separator: "…") // a long title is cut: “Prefix…Suffix” or “Prefix…”
                if !parts.isEmpty, parts.allSatisfy({ pref.contains($0) }) { return true }
            }
            return false
        }
        return windows.first { isWanted(titles[$0]) } ?? titles.lastIndex(of: "").flatMap { end in windows.first { $0 > end } }
    }

    private static func pressDockIcon(pid: UInt32) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid_t(pid)),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.pid else { return false }
        let file = app.bundleURL?.standardizedFileURL, name = app.localizedName ?? ""
        let icon = element(dock).elements(kAXChildrenAttribute).flatMap { $0.elements(kAXChildrenAttribute) }.first {
            let url = ($0.value(kAXURLAttribute) as? URL)?.standardizedFileURL
            return url != nil && url == file || !name.isEmpty && $0.text(kAXTitleAttribute).caseInsensitiveCompare(name) == .orderedSame
        }
        return icon.map { AXUIElementPerformAction($0, kAXPressAction as CFString) == .success } ?? false
    }

    /// An app that hangs doesn't hold us up for long.
    private static func element(_ pid: UInt32) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(app, 0.3)
        return app
    }
}

private extension AXUIElement {
    func set(_ name: String, _ on: Bool) { AXUIElementSetAttributeValue(self, name as CFString, on as CFBoolean) }
}

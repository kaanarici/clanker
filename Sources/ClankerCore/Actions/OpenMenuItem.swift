import AppKit
import ApplicationServices

/// An item of a menu that is open on screen: a dropdown's list, or what a right click opened. Such a menu is no window
/// anyone can lease, and may reach far outside the one it came from. The app is asked to do what the item does.
public struct OpenMenuItem: Sendable {
    var name: String
    var isEnabled = true
    /// Opens another menu beside it.
    var opensMore = false
    var shortcut: String?
    var pid: UInt32
    var press: @Sendable () -> Bool

    private static let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))

    /// Only looks closer when there is an open menu at this point at all.
    static func at(_ point: CGPoint) -> OpenMenuItem? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard windows.contains(where: { w in
            w[kCGWindowLayer as String] as? Int == menuLayer
                && (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }?.contains(point) == true
        }) else { return nil }
        var hit: AXUIElement?, pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let item = hit, item.role == kAXMenuItemRole, AXUIElementGetPid(item, &pid) == .success else { return nil }
        AXUIElementSetMessagingTimeout(item, 1)
        nonisolated(unsafe) let element = item
        return OpenMenuItem(name: item.text(kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute), isEnabled: item.isTrue(kAXEnabledAttribute),
                            opensMore: item.elements(kAXChildrenAttribute).contains { $0.role == kAXMenuRole },
                            shortcut: MenuCommand.shortcut(of: item), pid: UInt32(pid),
                            press: { MenuCommand.wasSent(AXUIElementPerformAction(element, kAXPressAction as CFString)) })
    }
}

extension LiveCompanionController {
    /// A click on an open menu's item.
    func press(_ item: OpenMenuItem, for action: LiveAction, in windows: [ComputahWindowInfo]) async throws -> ComputahActionReceipt {
        guard item.pid == keyboardTarget?.pid ?? frontAppPID() else {
            return action.refused("menu_open", "The menu open there belongs to another app, so it was left alone.")
        }
        guard item.isEnabled else { return action.refused("menu_disabled", "“\(item.name.prefix(40))” is greyed out right now.") }
        if action.reviewed {
            guard let asked = reviewedItem, asked.frameID == action.source.frameID, asked.name == item.name else {
                return action.refused("target_moved_or_content_changed", "The menu changed while the user was deciding, so nothing was pressed yet. "
                    + "They still want it: open it again if it closed, and do it again with the same review.")
            }
        } else if MenuCommand.asksFirst(item.name, shortcut: item.shortcut) {
            return action.refused("needs_review", "“\(item.name.prefix(40))” needs the user's yes, so nothing was pressed. If they asked for it, press escape "
                + "and use the menu line with \" ! \" and what it does, or its shortcut with the key tool and review.")
        }
        if let window = workWindow(in: windows) { action.baseline = await actionBaseline(for: window) }
        guard isCurrent(action.epoch) else { throw CancellationError() }
        action.opensMenu = item.opensMore
        action.landedOn = "the menu item “\(item.name.prefix(40))”"
        let press = item.press
        guard await Task.detached(operation: { press() }).value else { return action.refused("menu_open", "The menu closed before that could be pressed. Look again.") }
        // What the item did may show anywhere: nothing seen before still holds.
        windowSnapshots.removeAll()
        Self.log("menu item pid=\(item.pid) ok=true total=\(Int(action.elapsedMS))ms")
        return ComputahActionReceipt(ok: true, commandID: action.proposal.commandID, toolCallID: action.proposal.toolCallID, method: "menu item", elapsedMS: action.elapsedMS)
    }
}

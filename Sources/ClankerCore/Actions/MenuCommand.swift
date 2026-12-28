import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// `menu Insert > Chart > 2D Bar`: an app's menu command by name. Menus open over everything and vanish at a glance
/// elsewhere, so nothing is opened: the app is asked to do what the item does.
enum MenuCommand {
    enum Outcome: Equatable {
        case done
        /// `after` has no such item; these are there.
        case missing(String, after: [String], found: [String])
        case disabled(String)
        /// Quits, closes, sends or deletes: the person decides.
        case needsReview(String)
        /// Security boundary (Secure Event Input, screen lock, or invalid PID): never retry by stealing focus.
        case blocked(code: String, reason: String)
    }

    /// Names as people say them: any case, without the dots that promise a dialog.
    static func same(_ a: String, _ b: String) -> Bool {
        func plain(_ s: String) -> String { s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .…")) }
        return plain(a) == plain(b)
    }

    /// By its name, or in any language by a shortcut that means the same in every app: ⌘Q, ⌘W, ⌘⌫.
    static func asksFirst(_ name: String, shortcut: String?) -> Bool {
        if let shortcut, LiveSessionCoordinator.guardedHotkeySummary(for: shortcut) != nil { return true }
        let first = name.lowercased().split { !$0.isLetter }.first.map(String.init) ?? ""
        return LiveSessionCoordinator.isConsequential(label: name) || ["quit", "close", "empty", "erase", "log", "revert", "reset"].contains(first)
    }

    /// Follows `path` down from the menu bar. `items` lists a menu's named items; `press` does what one does.
    static func follow<Item>(_ path: [String], from bar: Item, reviewed: Bool = false, items: (Item) -> [(name: String, enabled: Bool, item: Item)],
                             shortcut: (Item) -> String?, press: (Item) -> Bool) -> Outcome {
        var at = bar
        for (depth, name) in path.enumerated() {
            let here = items(at)
            guard let next = here.first(where: { same($0.name, name) }) else {
                return .missing(name, after: Array(path[..<depth]), found: here.map(\.name))
            }
            guard depth == path.count - 1 else { at = next.item; continue }
            let inside = items(next.item)
            guard inside.isEmpty else { return .missing("", after: path, found: inside.map(\.name)) }
            if !reviewed, asksFirst(next.name, shortcut: shortcut(next.item)) { return .needsReview(next.name) }
            guard next.enabled, press(next.item) else { return .disabled(next.name) }
        }
        return .done
    }

    /// Background clipboard menu commands are refused until the app is brought forward, matching the driver policy.
    static func isClipboardCommand(_ name: String) -> Bool {
        let plain = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .…"))
        if ["copy", "cut", "paste", "paste and match style", "paste without formatting",
            "paste and retain style", "paste special"].contains(plain) {
            return true
        }
        return plain.hasPrefix("copy ") || plain.hasPrefix("cut ") || plain.hasPrefix("paste ")
    }

    /// Recognizes Cmd+C / Cmd+X / Cmd+V (and Shift/Opt+Cmd+V) shortcuts so localized macOS clipboard items are caught too.
    static func isClipboardShortcut(of item: AXUIElement) -> Bool {
        let key = item.text(kAXMenuItemCmdCharAttribute).lowercased()
        let modifiers = item.value(kAXMenuItemCmdModifiersAttribute) as? Int ?? 0
        guard modifiers & 8 == 0 else { return false } // 8 == no Command key
        if (key == "c" || key == "x") && (modifiers & 7) == 0 { return true }
        if key == "v" && (modifiers & 4) == 0 { return true } // Cmd+V, Cmd+Shift+V, Cmd+Opt+Shift+V
        return false
    }

    /// The leftmost item of every macOS menu bar is the Apple menu (title may be localized or ``).
    static func isAppleMenuBarItem(_ item: AXUIElement, index: Int? = nil) -> Bool {
        if index == 0 { return true }
        let title = item.text(kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty || title.caseInsensitiveCompare("Apple") == .orderedSame || title == "\u{F8FF}" {
            return true
        }
        if let parent = item.parent, parent.role == kAXMenuBarRole,
           let first = parent.elements(kAXChildrenAttribute).first, CFEqual(first, item) {
            return true
        }
        return false
    }

    /// Runs it in the app itself. The Apple menu, with its Sleep, Restart and Log Out, isn't on offer.
    /// `mayPress` is asked right before: a busy app takes seconds to find the item in, and the person may stop meanwhile.
    static func run(_ path: [String], pid: UInt32, reviewed: Bool, mayPress: () -> Bool) -> Outcome {
        if SystemOverlayKeyboard.isScreenLocked() {
            return .blocked(code: "screen_locked", reason: "Screen is locked; refusing menu command.")
        }
        if IsSecureEventInputEnabled() {
            return .blocked(code: "secure_input", reason: "OS Secure Event Input is active; refusing menu command.")
        }
        guard let pidT = pid_t(exactly: pid), pidT > 0 else {
            return .blocked(code: "blocked_app", reason: "Invalid target process identifier.")
        }
        let app = AXUIElementCreateApplication(pidT)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let bar = app.element(kAXMenuBarAttribute) else { return .missing(path.first ?? "", after: [], found: []) }
        let checkFrontmost = { NSWorkspace.shared.frontmostApplication?.processIdentifier == pidT }
        let isFrontmost = Thread.isMainThread ? checkFrontmost() : DispatchQueue.main.sync(execute: checkFrontmost)
        var securityBlock: (code: String, reason: String)?
        let outcome = follow(path, from: bar, reviewed: reviewed, items: { parent in
            let isBar = parent.role == kAXMenuBarRole
            let menu = isBar ? parent : parent.elements(kAXChildrenAttribute).first { $0.role == kAXMenuRole }
            return (menu?.elements(kAXChildrenAttribute) ?? []).enumerated().compactMap { index, item in
                let name = item.text(kAXTitleAttribute)
                if name.isEmpty || (isBar && isAppleMenuBarItem(item, index: index)) { return nil }
                let blockedClipboard = !isFrontmost && (isClipboardCommand(name) || isClipboardShortcut(of: item))
                let enabled = item.isTrue(kAXEnabledAttribute) && !blockedClipboard
                return (name, enabled, item)
            }
        }, shortcut: shortcut(of:), press: {
            if SystemOverlayKeyboard.isScreenLocked() {
                securityBlock = ("screen_locked", "Screen is locked; refusing menu command.")
                return false
            }
            if IsSecureEventInputEnabled() {
                securityBlock = ("secure_input", "OS Secure Event Input is active; refusing menu command.")
                return false
            }
            guard mayPress() else {
                securityBlock = ("cancelled", "Stopped before the menu command ran.")
                return false
            }
            return wasSent(AXUIElementPerformAction($0, kAXPressAction as CFString))
        })
        if let block = securityBlock { return .blocked(code: block.code, reason: block.reason) }
        return outcome
    }

    static func shortcut(of item: AXUIElement) -> String? {
        shortcut(key: item.text(kAXMenuItemCmdCharAttribute), code: item.value(kAXMenuItemCmdVirtualKeyAttribute) as? Int,
                 modifiers: item.value(kAXMenuItemCmdModifiersAttribute) as? Int ?? 0)
    }

    /// An app busy with what the item set off, such as a dialog, answers too late. It has the command all the same.
    static func wasSent(_ answer: AXError) -> Bool { [.success, .cannotComplete].contains(answer) }

    /// An item's shortcut as `cmd+shift+w`, for Q, W and Delete only: what other keys do differs from app to app.
    static func shortcut(key: String, code: Int?, modifiers: Int) -> String? {
        let key = code == 51 || ["\u{8}", "\u{7f}"].contains(key) ? "backspace" : key.lowercased()
        guard ["q", "w", "backspace"].contains(key), modifiers & 8 == 0 else { return nil }
        return (["cmd"] + [(1, "shift"), (2, "opt"), (4, "ctrl")].filter { modifiers & $0.0 != 0 }.map(\.1) + [key]).joined(separator: "+")
    }
}

extension LiveCompanionController {
    /// What a menu command or a move is for: the window it works in, or else its app, which may have closed or minimized
    /// that window or have none yet. Before any work, the app in front. Never another app that happens to have a window.
    func commandTarget(in windows: [ComputahWindowInfo], client: ComputahProcessClient) async -> (window: ComputahWindowInfo?, pid: UInt32)? {
        if let window = workWindow(in: windows) { return allowsInputToPID(window.pid) ? (window, window.pid) : nil }
        var app = keyboardTarget?.pid ?? openedApp ?? frontAppPID()
        // The person is typing to Clanker itself: they mean the app behind it.
        if app == UInt32(ProcessInfo.processInfo.processIdentifier) { app = focusedWindow(in: windows)?.pid }
        guard let app, allowsInputToPID(app) else { return nil }
        let its = windows.filter { $0.pid == app && actionable($0) && $0.layer == 0 }
        if let window = its.first(where: \.focused) ?? its.first { return (window, app) }
        // The driver leaves password managers and the like out of its lists, and nobody else would stop a menu command.
        guard let apps = try? await client.listApps(), apps.contains(where: { $0.pid == app }) else { return nil }
        return (nil, app)
    }

    /// Remembers where the command a card asks about would go.
    func noteReviewedMenu(_ review: ActionReviewRequest, epoch: UInt64) async {
        reviewedMenu = nil
        guard isLive, let client = computahClient, let windows = try? await client.listWindows(),
              isCurrent(epoch), coordinator.pendingReview?.commandID == review.commandID,
              let target = await commandTarget(in: windows, client: client),
              isCurrent(epoch), coordinator.pendingReview?.commandID == review.commandID else { return }
        reviewedMenu = (review.commandID, target.window, target.pid)
    }

    /// Whether a yes still means the same app, the same window and what that window showed.
    private func isStillWhatWasApproved(_ target: (window: ComputahWindowInfo?, pid: UInt32)?, _ proposal: ValidatedActionProposal) async -> Bool {
        guard let target, let seen = reviewedMenu, seen.commandID == proposal.commandID,
              seen.pid == target.pid, seen.window?.windowID == target.window?.windowID, seen.window?.title == target.window?.title else { return false }
        guard let window = target.window else { return true }
        return (try? await looksUnchanged(window, since: proposal.sourceObservation)) == true
    }

    func executeMenuCommand(_ proposal: ValidatedActionProposal) async {
        guard let client = computahClient else { return }
        let epoch = coordinator.stateEpoch, startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt { .refused(proposal, since: startNS, code: code, message: message) }
        let path = (proposal.payload.text ?? "").split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let windows = (try? await client.listWindows()) ?? []
        let target = await commandTarget(in: windows, client: client)
        guard isCurrent(epoch) else { return }
        var receipt = ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "menu", elapsedMS: 0)
        var baseline: ActionBaseline?
        if proposal.approvedByReview != nil, await !isStillWhatWasApproved(target, proposal) {
            receipt = refused("target_moved_or_content_changed", "The app in front or its window changed while the user was deciding, so nothing happened yet. "
                + "If this is still what they approved, say the same line again.")
        } else if let (window, pid) = target, !path.isEmpty {
            if let window { baseline = await actionBaseline(for: window) }
            guard isCurrent(epoch) else { return }
            let run = runMenu, reviewed = proposal.approvedByReview != nil
            let mayPress: @Sendable () -> Bool = { [weak self] in
                let onMain: (() -> Bool) -> Bool = { body in
                    Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
                }
                return onMain { MainActor.assumeIsolated { self?.isCurrent(epoch) == true } }
            }
            var outcome = await Task.detached { run(path, pid, reviewed, mayPress) }.value
            // Apps grey out commands while another app is in front.
            if case .disabled = outcome, preferences.preferForegroundControl, frontAppPID() != pid, isCurrent(epoch) {
                bringForward(pid)
                await pollPause(.milliseconds(400))
                guard isCurrent(epoch) else { return }
                outcome = await Task.detached { run(path, pid, reviewed, mayPress) }.value
            }
            switch outcome {
            case .done: break
            case .missing(let name, let after, let found):
                let place = after.isEmpty ? "The menu bar" : after.joined(separator: " > ")
                receipt = refused("no_such_menu", (name.isEmpty ? "\(place) opens a menu. " : "\(place) has no “\(name.prefix(40))”. ")
                    + "It has: \(found.prefix(45).joined(separator: ", ")).")
            case .disabled(let name): receipt = refused("menu_disabled", "“\(name.prefix(40))” is greyed out right now. It may need something selected first.")
            case .needsReview(let name): receipt = refused("needs_review", "“\(name.prefix(40))” needs the user's yes, so nothing happened. If they asked for it, say the same line with \" ! \" and what it does after it.")
            case .blocked(let code, let reason): receipt = refused(code, reason)
            }
        } else if target == nil {
            receipt = refused("no_app", "There is no app to run that in. Open the one you mean first.")
        } else {
            receipt = refused("invalid_action", "Say menu and the path, like menu File > Export.")
        }
        guard isCurrent(epoch) else { return }
        Self.log("menu ok=\(receipt.ok) \(receipt.refusalCode ?? "")")
        let doneNS = LiveClock.monotonicNanoseconds()
        if receipt.ok {
            // Dialogs and other apps' windows can follow a command; keys go wherever it leads.
            windowSnapshots.removeAll()
            if let baseline { await awaitActionOutcome(baseline, doneNS: doneNS, epoch: epoch, click: true) } else { await pollPause(.milliseconds(400)) }
        }
        await replyWithScreen(receipt, callID: proposal.toolCallID, epoch: epoch, doneNS: doneNS, endsReply: receipt.ok)
    }
}

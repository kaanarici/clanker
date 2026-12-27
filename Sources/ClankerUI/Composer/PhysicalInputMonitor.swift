import AppKit
import ApplicationServices
import ClankerCore
import Combine
import Foundation

/// Monitors physical user input (Escape, stop shortcut, physical mouse movement/click)
/// to immediately preempt active companion work and hand control back to the user.
/// Never prompts or modifies macOS permissions; global monitoring activates only when already trusted.
@MainActor
public final class PhysicalInputMonitor {
    private let controller: LiveCompanionController
    private var localKeyMonitor: Any?
    private var globalMonitor: Any?
    private var lastPointerLocation: CGPoint?
    private let moveThresholdPoints: CGFloat = 12.0
    private var confirmKey: ConfirmTabKey?
    private var confirmWatch: AnyCancellable?
    private var cardWaits = false
    private var lastTyped: ContinuousClock.Instant?
    private var rearm: Task<Void, Never>?
    /// Tab means yes to a card, but not from someone in the middle of typing: there it moves to the next field.
    static let typingPause = Duration.seconds(1.5)
    var typingPause = PhysicalInputMonitor.typingPause

    var hasInterruptibleWork: Bool {
        controller.isSessionRunning || controller.pendingReview != nil || controller.activeConfirm != nil
            || controller.activeHelpers.contains { $0.phase != .done && $0.phase != .stopping }
    }

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    isolated deinit {
        stop()
    }

    public func start() {
        stop()

        // Tab approves a waiting confirmation; the key is only held while one waits.
        let key = ConfirmTabKey { [weak self] in
            self?.controller.overlayEngine.resolveConfirm(approved: true)
        }
        confirmKey = key
        confirmWatch = controller.frame.$snapshot
            .map { $0.confirms.contains { $0.outcome == .waiting } }
            .removeDuplicates()
            .sink { [weak self] waiting in MainActor.assumeIsolated { self?.cardWaits = waiting; self?.armTab() } }

        // Always monitor Escape & ⌘. locally inside our companion windows
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            // Tab approves a waiting card; Return/Enter submits a command whose immediate review card should accept Tab right away.
            if ![48, 36, 76].contains(event.keyCode) { self.personTyped() }
            if event.keyCode == 53 { // Escape
                let hadWork = self.hasInterruptibleWork
                // Esc declines a waiting confirmation before anything else.
                self.controller.overlayEngine.resolveConfirm(approved: false)
                if hadWork {
                    self.controller.triggerPhysicalTakeover(reason: .escapeKey)
                    return nil
                }
            } else if Self.isStopShortcut(keyCode: event.keyCode, flags: event.modifierFlags, global: false) {
                self.controller.triggerPhysicalTakeover(reason: .stopShortcut)
                return nil
            }
            return event
        }

        watchOtherApps()
        // Accessibility is often switched on while Clanker is already running. Esc must work from other apps from then on.
        trustWatch = DistributedNotificationCenter.default().addObserver(forName: Self.trustChanged, object: nil, queue: .main) { [weak self] _ in
            // The system says so a moment before it is true.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self?.watchOtherApps() } }
        }
        permissionWatch = controller.$permissions.sink { [weak self] _ in MainActor.assumeIsolated { self?.watchOtherApps() } }
    }

    static let trustChanged = Notification.Name("com.apple.accessibility.api")
    var isTrusted: () -> Bool = { AXIsProcessTrusted() }
    var watchesOtherApps: Bool { globalMonitor != nil }
    private var trustWatch: NSObjectProtocol?
    private var permissionWatch: AnyCancellable?

    /// Passive, and only when Accessibility is already trusted (never mutates permissions).
    private func watchOtherApps() {
        if globalMonitor == nil, isTrusted() {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]
            ) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleGlobalEvent(event)
                }
            }
        }
    }

    private func armTab() {
        rearm?.cancel()
        let left = lastTyped.map { typingPause - $0.duration(to: .now) } ?? .zero
        confirmKey?.setActive(cardWaits && left <= .zero)
        guard cardWaits, left > .zero else { return }
        rearm = Task { [weak self] in
            try? await Task.sleep(for: left)
            if !Task.isCancelled { self?.armTab() }
        }
    }

    func personTyped() {
        lastTyped = .now
        if cardWaits { armTab() }
    }

    public var tabAnswersCard: Bool { confirmKey?.isActive == true }

    /// The driver stamps every event it posts with this marker (and posts from its own process);
    /// those are the agent's own clicks and keystrokes, never the user taking over.
    nonisolated private static let driverEventMarker: Int64 = 0x434D_5054_4148_5359

    nonisolated static func isDriverEvent(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        if cg.getIntegerValueField(.eventSourceUserData) == driverEventMarker { return true }
        let pid = pid_t(cg.getIntegerValueField(.eventSourceUnixProcessID))
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return false }
        var name = [CChar](repeating: 0, count: 64)
        return proc_name(pid, &name, UInt32(name.count)) > 0 && String(cString: name) == "computah"
    }

    /// Stop from anywhere: ⌘⇧. (the period key, by key code so any keyboard layout works); inside our
    /// own windows ⌘. is enough.
    nonisolated static func isStopShortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags, global: Bool) -> Bool {
        guard keyCode == 47, flags.contains(.command) else { return false }
        return !global || flags.contains(.shift)
    }

    /// Return or keypad Enter with no modifier: the person confirming the dialog that blocked the agent.
    nonisolated static func isDialogReturn(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        (keyCode == 36 || keyCode == 76) && flags.isDisjoint(with: [.command, .option, .control, .shift])
    }

    private func handleGlobalEvent(_ event: NSEvent) {
        if Self.isDriverEvent(event) {
            lastPointerLocation = NSEvent.mouseLocation
            return
        }
        if event.type == .keyDown { personTyped() }
        if event.type == .keyDown, Self.isStopShortcut(keyCode: event.keyCode, flags: event.modifierFlags, global: true) {
            controller.triggerPhysicalTakeover(reason: .stopShortcut)
            return
        }
        if event.type == .keyDown, event.keyCode == 53, hasInterruptibleWork {
            controller.overlayEngine.resolveConfirm(approved: false)
            controller.triggerPhysicalTakeover(reason: .escapeKey)
            return
        }
        guard controller.isSessionRunning else {
            if event.type == .mouseMoved {
                lastPointerLocation = NSEvent.mouseLocation
            }
            return
        }

        if controller.waitingForDialog {
            if event.type == .leftMouseDown, let point = event.cgEvent?.location {
                controller.dialogClick(at: point)
            } else if event.type == .keyDown, !event.isARepeat,
                      Self.isDialogReturn(keyCode: event.keyCode, flags: event.modifierFlags) {
                controller.dialogReturn()
            }
            return
        }

        let collides = { (input: LiveCompanionController.PhysicalInput, pid: UInt32?) in
            LiveCompanionController.inputCollides(input, agentHoldsControl: self.controller.agentHoldsControl,
                                                  workPID: self.controller.agentWorkPID, inputPID: pid)
        }
        switch event.type {
        case .mouseMoved:
            let loc = NSEvent.mouseLocation
            if let prev = lastPointerLocation {
                if hypot(loc.x - prev.x, loc.y - prev.y) >= moveThresholdPoints {
                    lastPointerLocation = loc
                    if collides(.pointerMove, nil) { controller.triggerPhysicalTakeover(reason: .physicalPointerMoved) }
                }
            } else {
                lastPointerLocation = loc
            }
        case .leftMouseDown, .rightMouseDown:
            let cgPoint = event.cgEvent?.location ?? .zero
            if collides(.click, controller.systemWindowAt?(cgPoint)?.pid) {
                controller.triggerPhysicalTakeover(reason: .physicalClick)
            }
        case .keyDown:
            if collides(.keystroke, controller.systemFocusedPID?()) {
                controller.triggerPhysicalTakeover(reason: .physicalKeystroke)
            }
        default:
            break
        }
    }

    public func stop() {
        confirmWatch = nil
        rearm?.cancel()
        if let trustWatch { DistributedNotificationCenter.default().removeObserver(trustWatch) }
        trustWatch = nil
        permissionWatch = nil
        confirmKey?.setActive(false)
        confirmKey = nil
        if let local = localKeyMonitor {
            NSEvent.removeMonitor(local)
            localKeyMonitor = nil
        }
        if let global = globalMonitor {
            NSEvent.removeMonitor(global)
            globalMonitor = nil
        }
    }
}

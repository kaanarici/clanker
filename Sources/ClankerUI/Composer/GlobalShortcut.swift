import AppKit
import Carbon.HIToolbox

/// A keyboard shortcut stored as a virtual key code plus Cocoa modifier flags.
public struct LiveShortcut: Equatable, Codable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt   // NSEvent.ModifierFlags raw value (device-independent part)

    /// ⌃⌥Space: free on a stock Mac and not taken by common launchers (which favour ⌥Space or ⌘Space).
    public static let defaultCall = LiveShortcut(keyCode: UInt32(kVK_Space),
                                                 modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)

    public var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    /// Keycap labels in macOS order, e.g. ["⌥", "Space"].
    public var keycaps: [String] {
        var caps: [String] = []
        if flags.contains(.control) { caps.append("⌃") }
        if flags.contains(.option) { caps.append("⌥") }
        if flags.contains(.shift) { caps.append("⇧") }
        if flags.contains(.command) { caps.append("⌘") }
        caps.append(Self.keyName(keyCode))
        return caps
    }

    static func keyName(_ code: UInt32) -> String {
        switch Int(code) {
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Escape: return "Esc"
        case kVK_Tab: return "Tab"
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Semicolon: return ";"
        default:
            let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
            guard let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
            let layout = unsafeBitCast(data, to: CFData.self)
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = CFDataGetBytePtr(layout).withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) {
                UCKeyTranslate($0, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
            }
            guard status == noErr, length > 0 else { return "Key \(code)" }
            return String(utf16CodeUnits: chars, count: length).uppercased()
        }
    }

    /// Well-known system shortcuts we should not take over.
    public var systemConflict: String? {
        let f = flags.intersection([.command, .option, .control, .shift])
        switch (Int(keyCode), f) {
        case (kVK_Space, [.command]): return "Spotlight"
        case (kVK_Space, [.control]): return "switching input sources"
        case (kVK_Space, [.command, .option]): return "Finder search"
        case (kVK_Tab, [.command]): return "the app switcher"
        case (kVK_ANSI_Q, [.command]), (kVK_ANSI_W, [.command]), (kVK_ANSI_C, [.command]), (kVK_ANSI_V, [.command]),
             (kVK_ANSI_X, [.command]), (kVK_ANSI_Z, [.command]), (kVK_ANSI_A, [.command]), (kVK_ANSI_S, [.command]):
            return "a standard edit command"
        default: return nil
        }
    }

    /// A shortcut needs at least one of ⌘ ⌥ ⌃ so plain typing never triggers it.
    public var isUsable: Bool { !flags.intersection([.command, .option, .control]).isEmpty }

    static let defaultsKey = "ComputahLive.callShortcut"

    public static var saved: LiveShortcut {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let value = try? JSONDecoder().decode(LiveShortcut.self, from: data), value.keyCode <= UInt16.max else { return .defaultCall }
            return value
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: defaultsKey)
            NotificationCenter.default.post(name: GlobalShortcut.changed, object: nil)
        }
    }
}

/// Registers one system-wide hot key (Carbon; no Accessibility permission needed).
@MainActor
public final class GlobalShortcut {
    public nonisolated static let changed = Notification.Name("ComputahLive.shortcutChanged")
    public nonisolated static let pressed = Notification.Name("ComputahLive.shortcutPressed")

    private var ref: EventHotKeyRef?
    private let hotKeyID: UInt32
    /// True when another app already holds the requested shortcut.
    public private(set) var registrationFailed = false
    private var observer: NSObjectProtocol?
    private let action: () -> Void

    public init(action: @escaping () -> Void) {
        self.action = action
        let id = HotKeyCenter.nextID()
        self.hotKeyID = id
        HotKeyCenter.on(id: id) { [weak self] in
            guard let self else { return }
            self.action()
            NotificationCenter.default.post(name: GlobalShortcut.pressed, object: nil)
        }
        register(LiveShortcut.saved)
        observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.register(LiveShortcut.saved) }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        HotKeyCenter.remove(id: hotKeyID)
        suspend()
    }

    /// Temporarily release the key so the onboarding can record a new one.
    public func suspend() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }

    public func register(_ shortcut: LiveShortcut) {
        suspend()
        var carbon: UInt32 = 0
        if shortcut.flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if shortcut.flags.contains(.option) { carbon |= UInt32(optionKey) }
        if shortcut.flags.contains(.control) { carbon |= UInt32(controlKey) }
        if shortcut.flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        let id = EventHotKeyID(signature: OSType(0x434D_5054), id: hotKeyID)   // "CMPT"
        registrationFailed = RegisterEventHotKey(shortcut.keyCode, carbon, id, GetApplicationEventTarget(), 0, &ref) != noErr
    }
}

/// One Carbon hot-key handler for the whole app, dispatching presses by hot-key id.
@MainActor
enum HotKeyCenter {
    nonisolated(unsafe) private static var actions: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var installed = false
    private static var next: UInt32 = 1

    static func nextID() -> UInt32 {
        defer { next &+= 1; if next == 0 { next = 1 } }
        return next
    }

    static func remove(id: UInt32) {
        actions.removeValue(forKey: id)
    }

    static func on(id: UInt32, perform action: @escaping () -> Void) {
        actions[id] = action
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKey = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            guard status == noErr else { return noErr }
            let id = hotKey.id
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKeyCenter.actions[id]?() } }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// While a confirmation waits, Tab belongs to it: a temporary system-wide hot key, so the press
/// approves the prompt and never reaches the app underneath. Released as soon as nothing waits.
@MainActor
final class ConfirmTabKey {
    private var ref: EventHotKeyRef?
    private let hotKeyID: UInt32
    private let approve: () -> Void

    init(approve: @escaping () -> Void) {
        self.approve = approve
        let id = HotKeyCenter.nextID()
        self.hotKeyID = id
        HotKeyCenter.on(id: id) { [weak self] in self?.approve() }
    }

    isolated deinit {
        HotKeyCenter.remove(id: hotKeyID)
        setActive(false)
    }

    var isActive: Bool { ref != nil }

    func setActive(_ active: Bool) {
        if active, ref == nil {
            let id = EventHotKeyID(signature: OSType(0x434D_5054), id: hotKeyID)
            var registered: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(kVK_Tab), 0, id, GetApplicationEventTarget(), 0, &registered) == noErr {
                ref = registered
            }
        } else if !active, let ref {
            UnregisterEventHotKey(ref)
            self.ref = nil
        }
    }
}

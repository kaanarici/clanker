import AppKit
import Carbon.HIToolbox
import os

/// Which key types a letter. Shortcuts are named by letter ("cmd+a") but sent as a key position, and positions differ:
/// where a US keyboard has A, a French one has Q, so ⌘A sent by US position would quit the app.
struct KeyboardLayout: Sendable {
    private let codes: [String: UInt16]

    /// The layout in use now, as it reads with ⌘ held: a Russian or Greek layout types Latin letters then, and some switch to QWERTY.
    @MainActor static var current: KeyboardLayout {
        let active = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        return active.flatMap(KeyboardLayout.init)
            ?? ascii.flatMap(KeyboardLayout.init)
            ?? KeyboardLayout(codes: [:])
    }

    private static let cache = OSAllocatedUnfairLock<KeyboardLayout?>(initialState: nil)
    /// The layout as last seen; macOS only tells it on the main thread, and shortcuts are sent from others. See `follow`.
    static var latest: KeyboardLayout { cache.withLock { $0 } ?? KeyboardLayout(codes: [:]) }

    @MainActor private static var following: NSObjectProtocol?
    @MainActor private static var distributedFollowing: NSObjectProtocol?
    /// Keeps `latest` up to date from here on, including when the user switches layouts in another app.
    @MainActor static func follow() {
        let now = current
        cache.withLock { $0 = now }
        if following == nil {
            following = NotificationCenter.default.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { follow() }
            }
        }
        if distributedFollowing == nil {
            distributedFollowing = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { follow() }
            }
        }
    }

    /// The key for a single character. Nil when the layout doesn't type it without Shift or Option.
    func keyCode(typing character: String) -> UInt16? { codes[character.lowercased()] }

    private init(codes: [String: UInt16]) { self.codes = codes }

    init?(_ source: TISInputSource) {
        guard let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layout = Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layout), CFDataGetLength(layout) >= MemoryLayout<UCKeyboardLayout>.size else { return nil }
        var codes: [String: UInt16] = [:]
        bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { table in
            for code in UInt16(0)..<UInt16(kVK_ANSI_KeypadDecimal) where code != UInt16(kVK_Return) && code != UInt16(kVK_Tab) {
                var dead: UInt32 = 0, length = 0
                var typed = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(table, code, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &typed)
                guard status == noErr, length == 1 else { continue }
                let character = String(utf16CodeUnits: typed, count: 1).lowercased()
                if codes[character] == nil { codes[character] = code }
            }
        }
        guard codes["a"] != nil else { return nil }
        self.codes = codes
    }
}

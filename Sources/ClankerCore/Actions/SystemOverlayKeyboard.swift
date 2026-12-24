import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Safe foreground keyboard delivery for focused system overlays (Spotlight, Siri search,
/// launcher panels above layer 0) that are not leasable standard windows.
enum SystemOverlayKeyboard {
    private static let syntheticEventMarker: Int64 = 0x434D_5054_4148_5359
    private static let blockedBundleTokens = ["loginwindow", "keychain", "password"] + LiveCompanionController.promptOwners.map { $0.lowercased() }

    /// Test hook so unit tests verify overlay routing without posting real OS keystrokes.
    @MainActor static var testOverride: ((_ proposal: ValidatedActionProposal, _ pid: UInt32) -> ComputahActionReceipt)?

    @MainActor
    static func deliver(
        proposal: ValidatedActionProposal,
        expectedPID: UInt32,
        startNS: UInt64,
        focusedPIDProvider: @MainActor () -> UInt32?
    ) async -> ComputahActionReceipt {
        func fail(_ code: String, _ message: String) -> ComputahActionReceipt {
            .refused(proposal, method: proposal.kind.rawValue, since: startNS, code: code, message: message)
        }
        // This direct CGEvent path never goes through the driver's chord policy.
        // Validate the entire run before posting even the first key.
        var keys: [(keycode: CGKeyCode, flags: CGEventFlags)] = []
        let layout = KeyboardLayout.current
        if proposal.kind == .hotkey {
            for chord in ComputahProcessClient.keyRun(proposal.payload.hotkeyChord) {
                guard let key = parseChord(chord) else {
                    return fail("invalid_action", "Unsupported key chord.")
                }
                guard !blocked(key.keycode, key.flags) else {
                    return fail("blocked_key_chord", "That key combination is blocked.")
                }
                keys.append((layout.keyCode(typing: key.name) ?? key.keycode, key.flags))
            }
            guard !keys.isEmpty else { return fail("invalid_action", "No key chord provided.") }
        }
        if let testOverride { return testOverride(proposal, expectedPID) }
        if IsSecureEventInputEnabled() {
            return fail("secure_input", "OS Secure Event Input is active; refusing system overlay keyboard input.")
        }
        if isBlockedProcess(pid: expectedPID) {
            return fail("blocked_app", "System security or password app is blocked.")
        }
        if let safetyFailure = verifyFocusedOverlayElement(expectedPID: expectedPID) {
            return fail(safetyFailure.code, safetyFailure.message)
        }

        switch proposal.kind {
        case .text:
            let text = proposal.payload.text ?? ""
            guard !text.isEmpty else {
                return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                             method: "text", elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                                             typedTextCommitted: "")
            }
            if let err = await postUnicodeText(text, expectedPID: expectedPID, focusedPIDProvider: focusedPIDProvider) {
                return fail(err.code, err.message)
            }
            if proposal.payload.submitAfterTyping {
                try? await Task.sleep(for: .milliseconds(25))
                if IsSecureEventInputEnabled() {
                    return fail("secure_input", "OS Secure Event Input became active before Return.")
                }
                guard focusedPIDProvider() == expectedPID else {
                    return fail("focus_unchanged", "System search closed before Return could be sent.")
                }
                guard postKey(keycode: 36, flags: []) else {
                    return fail("permission_denied", "Could not create keyboard event for Return.")
                }
            }
            return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                         method: "text", elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                                         typedTextCommitted: text)

        case .hotkey:
            for (i, key) in keys.enumerated() {
                if IsSecureEventInputEnabled() {
                    return fail("secure_input", "OS Secure Event Input is active.")
                }
                guard !Task.isCancelled, focusedPIDProvider() == expectedPID else {
                    return fail("focus_unchanged", "System search lost focus during key sequence.")
                }
                guard postKey(keycode: key.keycode, flags: key.flags) else {
                    return fail("permission_denied", "Could not create keyboard event.")
                }
                if i + 1 < keys.count {
                    try? await Task.sleep(nanoseconds: ComputahProcessClient.keyRunGapNS)
                }
            }
            return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                         method: "hotkey", elapsedMS: LiveClock.elapsedMilliseconds(since: startNS))

        default:
            return fail("invalid_action", "Only typing and keys can target a system search overlay.")
        }
    }

    // Match policy.rs BLOCKED_CHORDS_MACOS by US key position, including modifier aliases.
    // Only the driver's attended foreground route can open Spotlight.
    private static func blocked(_ code: CGKeyCode, _ flags: CGEventFlags) -> Bool {
        switch code {
        case 12: // Q
            return flags == [.maskControl, .maskCommand] || flags == [.maskShift, .maskCommand]
                || flags == [.maskAlternate, .maskShift, .maskCommand]
        case 48, 49: return flags == .maskCommand // Tab, Space
        case 53: return flags == [.maskAlternate, .maskCommand] // Escape
        case 51, 117: // Delete, Forward Delete
            return flags == [.maskControl, .maskAlternate] || flags == [.maskShift, .maskCommand]
                || flags == [.maskAlternate, .maskCommand] || flags == [.maskAlternate, .maskShift, .maskCommand]
        default: return false
        }
    }

    private static func isBlockedProcess(pid: UInt32) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        let hay = [app.bundleIdentifier, app.localizedName].compactMap { $0?.lowercased() }.joined(separator: " ")
        return blockedBundleTokens.contains { hay.contains($0) }
    }

    private static func verifyFocusedOverlayElement(expectedPID: UInt32) -> (code: String, message: String)? {
        let sys = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return ("focus_unchanged", "System search no longer has keyboard focus.")
        }
        let el = ref as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, UInt32(pid) == expectedPID else {
            return ("focus_unchanged", "Keyboard focus moved away from system search.")
        }
        for attr in [kAXRoleAttribute, kAXSubroleAttribute] {
            var val: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
               let s = val as? String, s.lowercased().contains("secure") {
                return ("password_field", "Refused to type into a password field.")
            }
        }
        return nil
    }

    @MainActor
    private static func postUnicodeText(
        _ text: String,
        expectedPID: UInt32,
        focusedPIDProvider: @MainActor () -> UInt32?
    ) async -> (code: String, message: String)? {
        var chunk: [UniChar] = []
        func flushChunk() -> Bool {
            guard !chunk.isEmpty else { return true }
            let ok = postUnicodeChunk(chunk)
            chunk.removeAll(keepingCapacity: true)
            return ok
        }
        var chunksSent = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                guard flushChunk() else { return ("permission_denied", "Could not post text to system search.") }
                let code: CGKeyCode = scalar == "\t" ? 48 : 36
                guard postKey(keycode: code, flags: []) else { return ("permission_denied", "Could not post control key.") }
                try? await Task.sleep(for: .milliseconds(2))
                continue
            }
            let units = Array(scalar.utf16)
            if chunk.count + units.count > 20 {
                guard flushChunk() else { return ("permission_denied", "Could not post text to system search.") }
                chunksSent += 1
                if chunksSent % 4 == 0 {
                    if IsSecureEventInputEnabled() { return ("secure_input", "OS Secure Event Input became active.") }
                    if focusedPIDProvider() != expectedPID { return ("focus_unchanged", "System search closed while typing.") }
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            chunk.append(contentsOf: units)
        }
        guard flushChunk() else { return ("permission_denied", "Could not post text to system search.") }
        return nil
    }

    private static func stamp(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(ProcessInfo.processInfo.processIdentifier))
    }

    private static func postUnicodeChunk(_ units: [UniChar]) -> Bool {
        guard let src = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
            return false
        }
        units.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
            up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
        }
        down.flags = []
        up.flags = []
        stamp(down)
        stamp(up)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private static func postKey(keycode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let src = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keycode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keycode, keyDown: false) else {
            return false
        }
        var stamped = flags
        if (123...126).contains(keycode) {
            stamped.insert(.maskSecondaryFn)
            stamped.insert(.maskNumericPad)
        } else if [96, 97, 98, 99, 100, 101, 103, 109, 111, 115, 116, 117, 118, 119, 120, 121, 122].contains(keycode) {
            stamped.insert(.maskSecondaryFn)
        }
        down.flags = stamped
        up.flags = stamped
        stamp(down)
        stamp(up)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// The key by its US position, which is also how the block list names keys.
    static func parseChord(_ raw: String) -> (name: String, keycode: CGKeyCode, flags: CGEventFlags)? {
        let tokens = raw.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let keyName = tokens.last else { return nil }
        var flags: CGEventFlags = []
        for mod in tokens.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: return nil
            }
        }
        let table: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
            "backspace": 51, "delete": 51, "escape": 53, "esc": 53,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
            "f10": 109, "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117,
            "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
            "left": 123, "right": 124, "down": 125, "up": 126
        ]
        guard let code = table[keyName] else { return nil }
        return (keyName, code, flags)
    }
}

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin

/// Safe foreground keyboard delivery for focused system overlays (Spotlight, Siri search,
/// launcher panels above layer 0) that are not leasable standard windows.
enum SystemOverlayKeyboard {
    private static let syntheticEventMarker: Int64 = 0x434D_5054_4148_5359

    // Mirrors driver/crates/computah/src/policy.rs BLOCKED_PREFIXES and BLOCKED_EXACT.
    private static let blockedPrefixes: [String] = [
        "com.1password.", "com.agilebits.", "com.bitwarden.", "com.lastpass.", "com.dashlane.",
        "com.apple.securityagent", "com.apple.coreautha", "com.apple.authorizationhost",
        "com.apple.localauthenticationuiagent", "com.apple.authenticationservices.",
        "com.apple.passbookuiservice", "com.apple.tcc.", "com.apple.usernotificationcenter",
        "com.apple.accessibility.universalaccessauthwarn", "com.apple.coreservices.uiagent",
        "com.apple.security.", "me.proton.pass.", "com.nordpass.", "com.mcguill.strongbox.",
        "com.keepersecurity.", "com.siber.roboform", "com.hicknhacksoftware.macpass",
        "in.sinew.enpass.", "pinentry"
    ]

    private static let blockedExact: Set<String> = [
        "com.apple.keychainaccess", "com.apple.passwords", "com.apple.loginwindow",
        "com.apple.screensaver.engine", "securityagent", "coreautha", "authorizationhost",
        "localauthenticationuiagent", "authtrampoline", "usernotificationcenter",
        "universalaccessauthwarn", "coreservicesuiagent", "screensaverengine", "loginwindow",
        "keychainaccess", "passwords", "computah", "computah-driver",
        "org.keepassxc.keepassxc", "keepassxc", "keepass", "1password", "1password-cli",
        "bitwarden", "lastpass", "dashlane", "keeper", "keeperpasswordmanager",
        "roboform", "macpass", "enpass", "in.sinew.enpass-desktop",
        "org.gpgtools.pinentry-mac", "ssh-askpass", "ssh-askpass-fullscreen", "x11-ssh-askpass"
    ]

    private static let blockedTokens = ["loginwindow", "keychain", "password"]
        + LiveCompanionController.promptOwners.map { $0.lowercased() }

    // Mirrors driver/crates/computah/src/policy.rs SENSITIVE_FIELD_PATTERNS.
    private static let sensitiveFieldPatterns: [String] = [
        "password", "passwort", "mot de passe", "contraseña", "contrasena", "senha",
        "passcode", "pin code", "pin number", "enter pin", "your pin", "security pin",
        "card pin", "atm pin", "debit pin", "bank pin", "account pin",
        "unlock pin", "login pin", "device pin", "sim pin", "digit pin", "verification pin",
        "personal identification number",
        "cvv", "cvc", "card number", "credit card",
        "one-time", "one time", "otp", "verification code", "security code", "2fa", "totp",
        "secret key", "api key", "recovery key", "recovery phrase", "seed phrase", "mnemonic", "private key"
    ]

    /// Strips zero-width/BiDi/control chars (preserving tab/newline/CR for whitespace collapse)
    /// and folds Cyrillic/Greek confusable letters (mirroring policy.rs::is_stripped_char).
    static func normalizedCredentialLabel(_ label: String) -> String {
        var out = ""
        out.reserveCapacity(label.count)
        var lastWasSpace = true
        for scalar in label.unicodeScalars {
            let v = scalar.value
            let stripped = (v <= 0x1F && v != 0x09 && v != 0x0A && v != 0x0D)
                || (0x7F...0x9F).contains(v)
                || v == 0x00AD || v == 0x034F || v == 0x061C
                || (0x115F...0x1160).contains(v) || (0x17B4...0x17B5).contains(v)
                || (0x180B...0x180F).contains(v) || (0x200B...0x200F).contains(v)
                || (0x202A...0x202E).contains(v) || (0x2060...0x206F).contains(v)
                || v == 0x3164 || (0xFE00...0xFE0F).contains(v) || v == 0xFEFF || v == 0xFFA0
                || (0xE0000...0xE007F).contains(v)
            if stripped { continue }
            if scalar.properties.isWhitespace {
                if !lastWasSpace { out.append(" "); lastWasSpace = true }
                continue
            }
            lastWasSpace = false
            let folded: Character = switch Character(scalar) {
            case "а", "А", "α", "Α": "a"
            case "в", "В", "β", "Β": "b"
            case "с", "С": "c"
            case "е", "Е", "ε", "Ε": "e"
            case "н", "Н", "η", "Η": "h"
            case "і", "І", "ι", "Ι": "i"
            case "ј", "Ј": "j"
            case "к", "К", "κ", "Κ": "k"
            case "м", "М", "μ", "Μ": "m"
            case "о", "О", "ο", "Ο": "o"
            case "р", "Р", "ρ", "Ρ": "p"
            case "ѕ", "Ѕ": "s"
            case "т", "Т", "τ", "Τ": "t"
            case "у", "У", "υ", "Υ": "y"
            case "х", "Х", "χ", "Χ": "x"
            default: Character(scalar)
            }
            out.append(contentsOf: String(folded).lowercased())
        }
        return out
    }

    static func isSensitiveFieldLabel(_ label: String) -> Bool {
        let normalized = normalizedCredentialLabel(label)
        return sensitiveFieldPatterns.contains(where: { normalized.contains($0) })
    }

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let locked = dict["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
        return false
    }

    @MainActor
    static func deliver(
        proposal: ValidatedActionProposal,
        expectedPID: UInt32,
        startNS: UInt64,
        focusedPIDProvider: @MainActor () -> UInt32?,
        deliverOverride: ((_ proposal: ValidatedActionProposal, _ pid: UInt32) -> ComputahActionReceipt)? = nil
    ) async -> ComputahActionReceipt {
        func fail(_ code: String, _ message: String, partialDelivery: Bool = false, typedTextCommitted: String? = nil) -> ComputahActionReceipt {
            .refused(proposal, method: proposal.kind.rawValue, since: startNS, code: code, message: message,
                     partialDelivery: partialDelivery, typedTextCommitted: typedTextCommitted)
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
        if let deliverOverride { return deliverOverride(proposal, expectedPID) }
        if isScreenLocked() {
            return fail("screen_locked", "Screen is locked; refusing system overlay keyboard input.")
        }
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
                return fail(err.code, err.message, partialDelivery: err.partial)
            }
            if proposal.payload.submitAfterTyping {
                try? await Task.sleep(for: .milliseconds(25))
                if let guardErr = liveDeliveryGuard(expectedPID: expectedPID, focusedPIDProvider: focusedPIDProvider,
                                                    lostFocusMessage: "System search closed before Return could be sent.",
                                                    reverifyElement: true) {
                    return fail(guardErr.code, guardErr.message, partialDelivery: true, typedTextCommitted: text)
                }
                guard postKey(keycode: 36, flags: []) else {
                    return fail("permission_denied", "Could not create keyboard event for Return.",
                                partialDelivery: true, typedTextCommitted: text)
                }
            }
            return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                         method: "text", elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                                         typedTextCommitted: text)

        case .hotkey:
            for (i, key) in keys.enumerated() {
                if let guardErr = liveDeliveryGuard(expectedPID: expectedPID, focusedPIDProvider: focusedPIDProvider,
                                                    lostFocusMessage: "System search lost focus during key sequence.",
                                                    reverifyElement: i > 0) {
                    return fail(guardErr.code, guardErr.message, partialDelivery: i > 0)
                }
                guard postKey(keycode: key.keycode, flags: key.flags) else {
                    return fail("permission_denied", "Could not create keyboard event.", partialDelivery: i > 0)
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

    static func isBlockedProcess(pid: UInt32) -> Bool {
        guard let pidT = pid_t(exactly: pid), pidT > 0 else { return true }
        let app = NSRunningApplication(processIdentifier: pidT)
        let execPath = executablePath(for: pidT) ?? app?.executableURL?.path
        let outerBundleID = outerAppBundleIDs(from: execPath).first
        let bundleID = app?.bundleIdentifier ?? outerBundleID
        let processName = app?.localizedName
        if bundleID == nil && processName == nil && execPath == nil {
            // Unresolvable PID (exited, privileged daemon, or non-app security agent): fail closed.
            return true
        }
        return isBlockedIdentity(bundleID: bundleID, processName: processName, executablePath: execPath)
    }

    static func isBlockedIdentity(bundleID: String?, processName: String?, executablePath: String?) -> Bool {
        var candidates: [String] = []
        if let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !id.isEmpty {
            candidates.append(id)
        }
        if let name = processName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
            candidates.append(name)
        }
        if let path = executablePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let base = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            if !base.isEmpty { candidates.append(base) }
            for bundle in outerAppBundleIDs(from: path) {
                candidates.append(bundle.lowercased())
            }
        }
        guard !candidates.isEmpty else { return true }
        for candidate in candidates {
            if blockedExact.contains(candidate) { return true }
            if blockedPrefixes.contains(where: { candidate.hasPrefix($0) }) { return true }
            if blockedTokens.contains(where: { candidate.contains($0) }) { return true }
        }
        return false
    }

    private static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Collects bundle IDs of every enclosing `.app` bundle (innermost first) so nested helpers cannot hide behind a wrapper.
    private static func outerAppBundleIDs(from execPath: String?) -> [String] {
        guard let execPath, execPath.contains(".app/") else { return [] }
        var ids: [String] = []
        var searchStart = execPath.startIndex
        while let range = execPath.range(of: ".app/", range: searchStart..<execPath.endIndex) {
            let appPath = String(execPath[..<range.upperBound].dropLast())
            if let id = Bundle(path: appPath)?.bundleIdentifier, !id.isEmpty {
                ids.append(id)
            }
            searchStart = range.upperBound
        }
        return ids.reversed()
    }

    private static func verifyFocusedOverlayElement(expectedPID: UInt32) -> (code: String, message: String)? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.35)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return ("focus_unchanged", "System search no longer has keyboard focus.")
        }
        let el = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.35)
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, UInt32(pid) == expectedPID else {
            return ("focus_unchanged", "Keyboard focus moved away from system search.")
        }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String, !role.isEmpty else {
            return ("surface_identity_unproven", "Could not verify focused overlay control role.")
        }
        let lowerRole = role.lowercased()
        if lowerRole.contains("secure") || lowerRole.contains("password") {
            return ("password_field", "Refused to type into a password field.")
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let s = subroleRef as? String {
            let lower = s.lowercased()
            if lower.contains("secure") || lower.contains("password") {
                return ("password_field", "Refused to type into a password field.")
            }
        }
        let labelAttrs = [
            kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
            kAXPlaceholderValueAttribute, kAXIdentifierAttribute
        ]
        for attr in labelAttrs {
            var val: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
               let s = val as? String, !s.isEmpty, isSensitiveFieldLabel(s) {
                return ("password_field", "Refused to type into a sensitive credential field.")
            }
        }
        return nil
    }

    @MainActor
    private static func liveDeliveryGuard(
        expectedPID: UInt32,
        focusedPIDProvider: @MainActor () -> UInt32?,
        lostFocusMessage: String,
        reverifyElement: Bool = false
    ) -> (code: String, message: String)? {
        if Task.isCancelled { return ("cancelled", "Cancelled during system overlay input.") }
        if isScreenLocked() { return ("screen_locked", "Screen locked during system overlay input.") }
        if IsSecureEventInputEnabled() { return ("secure_input", "OS Secure Event Input became active.") }
        if focusedPIDProvider() != expectedPID { return ("focus_unchanged", lostFocusMessage) }
        if reverifyElement, let err = verifyFocusedOverlayElement(expectedPID: expectedPID) { return err }
        return nil
    }

    static func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
    }

    @MainActor
    private static func postUnicodeText(
        _ text: String,
        expectedPID: UInt32,
        focusedPIDProvider: @MainActor () -> UInt32?
    ) async -> (code: String, message: String, partial: Bool)? {
        var chunk: [UniChar] = []
        var deliveredAny = false
        var needsElementReverify = false
        func flushChunk() -> (code: String, message: String, partial: Bool)? {
            guard !chunk.isEmpty else { return nil }
            if let err = liveDeliveryGuard(expectedPID: expectedPID, focusedPIDProvider: focusedPIDProvider,
                                           lostFocusMessage: "System search closed while typing.",
                                           reverifyElement: needsElementReverify) {
                return (err.code, err.message, deliveredAny)
            }
            needsElementReverify = false
            guard postUnicodeChunk(chunk) else {
                return ("permission_denied", "Could not post text to system search.", deliveredAny)
            }
            deliveredAny = true
            chunk.removeAll(keepingCapacity: true)
            return nil
        }
        let normalized = normalizeLineEndings(text)
        for scalar in normalized.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                if let err = flushChunk() { return err }
                if let err = liveDeliveryGuard(expectedPID: expectedPID, focusedPIDProvider: focusedPIDProvider,
                                               lostFocusMessage: "System search closed while typing.",
                                               reverifyElement: needsElementReverify) {
                    return (err.code, err.message, deliveredAny)
                }
                let code: CGKeyCode = scalar == "\t" ? 48 : 36
                guard postKey(keycode: code, flags: []) else {
                    return ("permission_denied", "Could not post control key.", deliveredAny)
                }
                deliveredAny = true
                // Tab/Return may shift focus into a credential field within the same overlay PID.
                needsElementReverify = true
                try? await Task.sleep(for: .milliseconds(2))
                continue
            }
            let units = Array(scalar.utf16)
            if chunk.count + units.count > 20 {
                if let err = flushChunk() { return err }
                try? await Task.sleep(for: .milliseconds(2))
            }
            chunk.append(contentsOf: units)
        }
        return flushChunk()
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

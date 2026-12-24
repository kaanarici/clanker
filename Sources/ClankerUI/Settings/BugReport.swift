import AppKit
import Carbon.HIToolbox
import ClankerCore

/// What someone needs to find a bug, ready to paste. The log holds codes, counts and times, never anyone's words,
/// and nothing leaves the Mac until the person pastes it somewhere.
@MainActor
public enum BugReport {
    public static func text(for controller: LiveCompanionController, log: String? = nil) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "from source"
        let screens = NSScreen.screens.map { "\(Int($0.frame.width))×\(Int($0.frame.height)) at \($0.backingScaleFactor.formatted())x" }
        let keyboard = TISGetInputSourceProperty(TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue(), kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "unknown"
        let p = controller.preferences, allowed = controller.permissions
        func yes(_ on: Bool) -> String { on ? "on" : "off" }
        let lines = (log ?? newestLog()).split(separator: "\n").suffix(80).joined(separator: "\n")
        return """
        **What I asked for, and what happened instead:**


        Clanker \(version), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Model: \(p.model.provider.rawValue)/\(p.model.modelID). Voice: \(p.transcriptionBackend.rawValue)
        Accessibility \(yes(allowed.accessibilityGranted)), screen recording \(yes(allowed.screenRecordingGranted)), microphone \(yes(allowed.microphoneGranted)), take focus \(yes(p.preferForegroundControl)), guide only \(yes(p.guideOnly))
        Screens: \(screens.joined(separator: ", ")). Keyboard: \(keyboard.replacingOccurrences(of: "com.apple.keylayout.", with: ""))

        ```
        \(lines)
        ```
        """
    }

    private static func newestLog() -> String {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ComputahLive/live.log")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? "no log yet"
    }

    public static func copy(for controller: LiveCompanionController) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(for: controller), forType: .string)
    }
}

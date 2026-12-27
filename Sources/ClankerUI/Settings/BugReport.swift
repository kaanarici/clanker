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
        let source: TISInputSource? = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        let keyboard = source.flatMap { TISGetInputSourceProperty($0, kTISPropertyInputSourceID) }
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "unknown"
        let p = controller.preferences, allowed = controller.permissions
        func yes(_ on: Bool) -> String { on ? "on" : "off" }
        let rawLines = (log ?? newestLog()).split(separator: "\n").suffix(80).joined(separator: "\n")
        let lines = controller.scrubSecrets(rawLines)
        let safeModelID = controller.scrubSecrets(p.model.modelID)
        return """
        **What I asked for, and what happened instead:**


        Clanker \(version), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Model: \(p.model.provider.rawValue)/\(safeModelID). Voice: \(p.transcriptionBackend.rawValue)
        Accessibility \(yes(allowed.accessibilityGranted)), screen recording \(yes(allowed.screenRecordingGranted)), microphone \(yes(allowed.microphoneGranted)), take focus \(yes(p.preferForegroundControl)), guide only \(yes(p.guideOnly))
        Screens: \(screens.joined(separator: ", ")). Keyboard: \(keyboard.replacingOccurrences(of: "com.apple.keylayout.", with: ""))

        ```
        \(lines)
        ```
        """
    }

    private static func newestLog() -> String {
        let envPath = ProcessInfo.processInfo.environment["COMPUTAH_LIVE_LOG"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (envPath.map { !$0.isEmpty ? URL(fileURLWithPath: $0) : nil } ?? nil)
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ComputahLive/live.log")
        return readLogTail(from: url)
    }

    static func readLogTail(from url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size = try? handle.seekToEnd() else { return "no log yet" }
        defer { try? handle.close() }
        let maxTailBytes: UInt64 = 65_536
        let soughtMidFile = size > maxTailBytes
        if soughtMidFile {
            guard (try? handle.seek(toOffset: size - maxTailBytes)) != nil else { return "no log yet" }
        } else {
            guard (try? handle.seek(toOffset: 0)) != nil else { return "no log yet" }
        }
        guard var data = try? handle.readToEnd(), !data.isEmpty else { return "no log yet" }
        // Drop any partial leading line/UTF-8 sequence after a mid-file seek so SecretScrubber always sees intact prefixes.
        if soughtMidFile {
            if let nl = data.firstIndex(of: 0x0A) {
                data = data[(nl + 1)...]
            } else {
                return "no log yet"
            }
        }
        guard !data.isEmpty else { return "no log yet" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func copy(for controller: LiveCompanionController) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(for: controller), forType: .string)
    }
}

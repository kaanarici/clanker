import AppKit
import SwiftUI

/// Whether Computah's overlays, composer and pill appear in screen recordings and screenshots taken
/// by other apps. Off by default (hidden). Switching it applies to every panel immediately.
/// The model's own screen capture excludes Computah's windows regardless of this setting.
@MainActor
enum RecordingVisibility {
    static let defaultsKey = "ComputahLive.showInScreenRecordings"
    static let changed = Notification.Name("ComputahLive.recordingVisibilityChanged")

    static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set {
            guard newValue != isOn else { return }
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    static var sharingType: NSWindow.SharingType { sharingType(showInRecordings: isOn) }

    nonisolated static func sharingType(showInRecordings: Bool) -> NSWindow.SharingType {
        showInRecordings ? .readOnly : .none
    }

    static var binding: Binding<Bool> {
        Binding(get: { isOn }, set: { isOn = $0 })
    }

    static func observe(_ apply: @escaping @MainActor (NSWindow.SharingType) -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { apply(sharingType) }
        }
    }
}

/// A menu/settings toggle that stays in sync with the stored value.
struct ShowInRecordingsToggle: View {
    @AppStorage(RecordingVisibility.defaultsKey) private var stored = false

    var body: some View {
        Toggle("Show in Screen Recordings", isOn: Binding(
            get: { stored },
            set: { RecordingVisibility.isOn = $0 }
        ))
    }
}

/// The same setting as a switch, for the Settings popover.
struct ShowInRecordingsSwitch: View {
    @AppStorage(RecordingVisibility.defaultsKey) private var stored = false

    var body: some View {
        SettingsSwitch("Show in screen recordings", isOn: Binding(get: { stored }, set: { RecordingVisibility.isOn = $0 }))
    }
}

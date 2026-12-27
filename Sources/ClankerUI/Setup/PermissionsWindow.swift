import Combine
import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SwiftUI

/// Shared by onboarding and the standalone permissions menu.
@MainActor
public final class PermissionsWindowController: NSObject, NSWindowDelegate {
    package private(set) var window: NSWindow?
    public override init() { super.init() }

    public static let openRequest = Notification.Name("ComputahLive.openPermissions")

    public static var allGranted: Bool { allGranted(status: PermissionSource.status) }
    /// Desktop permissions required for seeing and acting on the screen (voice permissions are optional).
    public static var requiredGranted: Bool { requiredGranted(status: PermissionSource.status) }

    package static func allGranted(status: (PermissionKind) -> PermissionSource.Status) -> Bool {
        PermissionKind.allCases.allSatisfy { status($0) == .granted }
    }

    package static func requiredGranted(status: (PermissionKind) -> PermissionSource.Status) -> Bool {
        status(.screen) == .granted && status(.accessibility) == .granted
    }

    public func show() { show(hidden: false) }

    package func show(hidden: Bool) {
        let win = window ?? SetupWindow.make("Permissions", PermissionsView { [weak self] in self?.window?.close() })
        win.delegate = self
        window = win
        SetupWindow.present(win, hidden: hidden)
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// What macOS says about each permission. Design shots swap it, so every state can be drawn on any Mac.
package enum PermissionSource {
    package enum Status { case granted, unasked, off }

    package nonisolated(unsafe) static var status: (PermissionKind) -> Status = system

    package static let system: (PermissionKind) -> Status = { kind in
        switch kind {
        case .screen: CGPreflightScreenCaptureAccess() ? .granted : .off
        case .accessibility: AXIsProcessTrusted() ? .granted : .off
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .unasked
            default: .off
            }
        case .speech:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: .granted
            case .notDetermined: .unasked
            default: .off
            }
        }
    }
}

package enum PermissionKind: CaseIterable, Identifiable {
    case screen, accessibility, microphone, speech
    package var id: Self { self }

    var title: String {
        switch self {
        case .screen: "Screen Recording"
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .speech: "Speech Recognition"
        }
    }

    var why: String {
        switch self {
        case .screen: "Read the current screen"
        case .accessibility: "Click and type for you"
        case .microphone: "Listen to voice requests"
        case .speech: "Transcribe speech on this Mac"
        }
    }

    var isGranted: Bool { PermissionSource.status(self) == .granted }

    var symbol: String {
        switch self {
        case .screen: "rectangle.dashed"
        case .accessibility: "cursorarrow.click.2"
        case .microphone: "mic"
        case .speech: "waveform"
        }
    }

    package var usesGuide: Bool { self == .screen || self == .accessibility }

    enum Route: Equatable {
        case settings(String), microphone, speech
    }

    func route(undetermined: Bool) -> Route {
        switch self {
        case .screen: .settings("Privacy_ScreenCapture")
        case .accessibility: .settings("Privacy_Accessibility")
        case .microphone: undetermined ? .microphone : .settings("Privacy_Microphone")
        case .speech: undetermined ? .speech : .settings("Privacy_SpeechRecognition")
        }
    }

    var currentRoute: Route { route(undetermined: PermissionSource.status(self) == .unasked) }

    var actionTitle: String {
        if case .settings = currentRoute { return "Open Settings" }
        return "Allow"
    }

    @MainActor func request() {
        guard !isGranted else { return }
        PermissionGuide.shared.dismiss()
        switch currentRoute {
        case .settings(let pane):
            if open(pane), usesGuide { PermissionGuide.shared.show(for: self) }
        case .microphone: AVCaptureDevice.requestAccess(for: .audio) { _ in }
        case .speech: SFSpeechRecognizer.requestAuthorization { _ in }
        }
    }

    private func open(_ pane: String) -> Bool {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

/// One shared 0.5 s heartbeat for all visible permission views (`.common` RunLoop mode so
/// updates keep firing during drags/menus), querying each OS permission once per tick.
@MainActor
final class PermissionPoll: ObservableObject {
    static let shared = PermissionPoll()
    @Published private(set) var granted: Set<PermissionKind> = Set(PermissionKind.allCases.filter(\.isGranted))
    @Published private(set) var tick = Date()
    private var subscribers = 0
    private var timer: Timer?

    func refresh() {
        let current = Set(PermissionKind.allCases.filter(\.isGranted))
        if current != granted { granted = current }
        tick = Date()
    }

    func retain() {
        subscribers += 1
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func release() {
        subscribers = max(0, subscribers - 1)
        if subscribers == 0 {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// One row per permission: what it's for, and a button, waiting, or a checkmark. It keeps itself up to date.
package struct PermissionRows: View {
    let kinds: [PermissionKind]
    /// The first one still missing gets the solid button.
    var leads = false
    @ObservedObject private var poll = PermissionPoll.shared
    @State private var askedAt: [PermissionKind: Date]

    package init(kinds: [PermissionKind], leads: Bool = false, askedAt: [PermissionKind: Date] = [:]) {
        self.kinds = kinds
        self.leads = leads
        _askedAt = State(initialValue: askedAt)
    }

    package var body: some View {
        ForEach(kinds) { row($0) }
    }

    private func row(_ kind: PermissionKind) -> some View {
        let isOn = poll.granted.contains(kind)
        let asked = isOn ? nil : askedAt[kind]
        // Asked a while ago and still not on: likely switched on for an old copy of the app.
        let stuck = kind.usesGuide && asked.map { poll.tick.timeIntervalSince($0) > 12 } == true
        return HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 16))
                .foregroundStyle(.quiet)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13, weight: .semibold))
                (stuck ? Text("\(Text(Image(systemName: "exclamationmark.circle.fill")).foregroundStyle(.orange)) Already on? Remove Clanker with\u{00A0}−, then add it again with +.")
                       : Text(kind.why).foregroundStyle(.quiet))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if isOn {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .labelStyle(AllowedLabel())
            } else {
                if asked != nil, !stuck { Text("Waiting…").font(.system(size: 12)).foregroundStyle(.quiet) }
                Button(asked != nil && kind.usesGuide ? "Open again" : kind.actionTitle) {
                    askedAt[kind] = Date()
                    poll.refresh()
                    kind.request()
                }
                .buttonStyle(.setup(leads && asked == nil && kind == kinds.first { !poll.granted.contains($0) } ? .primary : .secondary, small: true))
                .accessibilityLabel("\(kind.actionTitle) for \(kind.title)")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 60)
        .animation(.easeOut(duration: 0.2), value: isOn)
    }

    private struct AllowedLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 5) {
                configuration.title.foregroundStyle(.quiet)
                configuration.icon.font(.system(size: 16)).foregroundStyle(.green)
            }
        }
    }
}

struct PermissionsView: View {
    let close: () -> Void
    @ObservedObject private var poll = PermissionPoll.shared
    @State private var screenWasMissing = !PermissionKind.screen.isGranted
    @State private var relaunchFailed = false

    var body: some View {
        SetupSheet(title: "Permissions", subtitle: status) {
            section("Desktop") { PermissionRows(kinds: [.screen, .accessibility], leads: true) }
            section("Voice (optional)") { PermissionRows(kinds: [.microphone, .speech]) }
        } actions: {
            if needsRelaunch {
                Button("Later", action: close).buttonStyle(.setup(.secondary))
                Button("Relaunch") { relaunchApp { relaunchFailed = true } }
                    .buttonStyle(.setup(.primary)).keyboardShortcut(.defaultAction)
            } else {
                Button("Done", action: close)
                    .buttonStyle(.setup(poll.granted.contains(.screen) && poll.granted.contains(.accessibility) ? .primary : .secondary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onExitCommand(perform: close)
        .onAppear { PermissionPoll.shared.retain() }
        .onDisappear {
            PermissionPoll.shared.release()
            PermissionGuide.shared.dismiss()
        }
    }

    private var needsRelaunch: Bool { screenWasMissing && poll.granted.contains(.screen) }

    private var status: String {
        if relaunchFailed { return "Couldn’t reopen the app. Quit it and open it again." }
        if needsRelaunch { return "Relaunch Clanker so it can see your screen." }
        if poll.granted.count == PermissionKind.allCases.count { return "Everything is allowed." }
        return "Choose what Clanker can use."
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.quiet).padding(.leading, 4)
            SetupGroup(content: rows)
        }
    }
}

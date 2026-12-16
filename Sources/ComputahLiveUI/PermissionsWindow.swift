import Combine
import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SwiftUI

/// Shared by onboarding and the standalone permissions menu.
@MainActor
public final class PermissionsWindowController {
    private var window: NSWindow?
    public init() {}

    public static let openRequest = Notification.Name("ComputahLive.openPermissions")

    public static var allGranted: Bool { PermissionKind.allCases.allSatisfy(\.isGranted) }

    public func show() {
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 408),
                               styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isMovableByWindowBackground = true
            win.isReleasedWhenClosed = false
            win.title = "Permissions"
            win.standardWindowButton(.miniaturizeButton)?.isHidden = true
            win.standardWindowButton(.zoomButton)?.isHidden = true
            let host = NSHostingView(rootView: PermissionsView())
            host.safeAreaRegions = []
            win.contentView = host
            win.setContentSize(host.fittingSize)
            window = win
        }
        if let window { AppDisplay.place(window) }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

enum PermissionKind: CaseIterable, Identifiable {
    case screen, accessibility, microphone, speech
    var id: Self { self }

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

    var isGranted: Bool {
        switch self {
        case .screen: CGPreflightScreenCaptureAccess()
        case .accessibility: AXIsProcessTrusted()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        }
    }

    /// Screen Recording only takes effect after the app relaunches.
    var needsRelaunch: Bool { self == .screen }

    var symbol: String {
        switch self {
        case .screen: "rectangle.dashed"
        case .accessibility: "cursorarrow.click.2"
        case .microphone: "mic"
        case .speech: "waveform"
        }
    }

    var usesGuide: Bool { self == .screen || self == .accessibility }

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

    var currentRoute: Route {
        switch self {
        case .microphone: route(undetermined: AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined)
        case .speech: route(undetermined: SFSpeechRecognizer.authorizationStatus() == .notDetermined)
        default: route(undetermined: false)
        }
    }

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

struct PermissionsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var granted: Set<PermissionKind>
    private let preview: Bool
    @State private var screenWasMissing = !PermissionKind.screen.isGranted
    @State private var requested: PermissionKind?
    @State private var relaunchFailed = false
    private let timer = Timer.publish(every: 0.7, on: .main, in: .common).autoconnect()

    init(previewGrants: Set<PermissionKind>? = nil) {
        preview = previewGrants != nil
        _granted = State(initialValue: previewGrants ?? Set(PermissionKind.allCases.filter(\.isGranted)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                LuminousVoiceOrbView(voiceLevel: 0.15, isListening: false, size: 58, animated: !reduceMotion, bare: true)
                    .frame(width: 58, height: 58).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Permissions").font(.title.bold())
                    Text(status).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            Form {
                Section("Desktop") {
                    row(.screen)
                    row(.accessibility)
                }
                Section("Voice (optional)") {
                    row(.microphone)
                    row(.speech)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 366)
            if screenWasMissing && granted.contains(.screen) {
                HStack {
                    Text(relaunchFailed ? "Quit and reopen the app." : "Restart to apply screen access.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch", action: relaunch).buttonStyle(.borderedProminent)
                }
                .padding([.horizontal, .bottom], 20)
            }
        }
        .padding(.top, 38)
        .frame(width: 456)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: granted)
        .onReceive(timer) { _ in
            guard !preview else { return }
            let current = Set(PermissionKind.allCases.filter(\.isGranted))
            if current != granted { granted = current }
            if let requested, current.contains(requested) { self.requested = nil }
        }
        .onDisappear { PermissionGuide.shared.dismiss() }
    }

    private var status: String {
        if granted.count == PermissionKind.allCases.count { return "All permissions granted" }
        if requested?.usesGuide == true { return "Drag the app into Settings if it’s missing." }
        return "Choose what Computah can access."
    }

    private func row(_ kind: PermissionKind) -> some View {
        LabeledContent {
            if granted.contains(kind) {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary)
            } else {
                Button(preview ? (kind.usesGuide ? "Open Settings" : "Allow") : kind.actionTitle) {
                    requested = kind
                    kind.request()
                }
                .accessibilityLabel("\(kind.actionTitle) for \(kind.title)")
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: kind.symbol)
                    .font(.title3)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.title).fontWeight(.medium)
                    Text(kind.why).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
        }
    }

    private func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = Array(CommandLine.arguments.dropFirst())
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, error in
            DispatchQueue.main.async {
                if app != nil && error == nil { NSApp.terminate(nil) }
                else { relaunchFailed = true }
            }
        }
    }
}

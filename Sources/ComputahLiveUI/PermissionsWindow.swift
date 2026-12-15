import Combine
import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SwiftUI

/// One place to grant everything Computah Live needs, each with a single Allow button.
@MainActor
public final class PermissionsWindowController {
    private var window: NSWindow?
    public init() {}

    public static let openRequest = Notification.Name("ComputahLive.openPermissions")

    public static var allGranted: Bool { PermissionKind.allCases.allSatisfy(\.isGranted) }

    public func show() {
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
                               styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isMovableByWindowBackground = true
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: PermissionsView())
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
        case .screen: "So it can see what's on your screen"
        case .accessibility: "So it can click and type for you"
        case .microphone: "So you can talk to it"
        case .speech: "Turn your voice into text on this Mac"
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

    func request() {
        switch self {
        case .screen:
            if !CGRequestScreenCaptureAccess() { open("Privacy_ScreenCapture") }
        case .accessibility:
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(opts) { open("Privacy_Accessibility") }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            } else { open("Privacy_Microphone") }
        case .speech:
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                SFSpeechRecognizer.requestAuthorization { _ in }
            } else { open("Privacy_SpeechRecognition") }
        }
    }

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

struct PermissionsView: View {
    @State private var tick = 0
    @State private var screenWasMissing = !PermissionKind.screen.isGranted
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set up Computah Live").font(.title2.weight(.semibold))
                Text("Allow each one once. Nothing leaves your Mac until you ask for something.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GlassEffectContainer {
                VStack(spacing: 10) {
                    ForEach(PermissionKind.allCases) { kind in row(kind) }
                }
            }
            if screenWasMissing && PermissionKind.screen.isGranted {
                Button("Relaunch to finish") { relaunch() }
                    .buttonStyle(.glassProminent)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(24)
        .frame(width: 440)
        .id(tick)
        .onReceive(timer) { _ in tick &+= 1 }
    }

    private func row(_ kind: PermissionKind) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.body.weight(.medium))
                Text(kind.why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if kind.isGranted {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green)
            } else {
                Button("Allow") {
                    kind.request()
                    if kind == .screen || kind == .accessibility { PermissionGuide.shared.show(for: kind) }
                }
                .buttonStyle(.glass)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    private func relaunch() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = Array(CommandLine.arguments.dropFirst())
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

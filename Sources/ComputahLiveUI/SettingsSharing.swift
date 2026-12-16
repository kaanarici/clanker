import AppKit
import Speech
import SwiftUI
import ComputahLiveCore

/// The app-only sharing scope in force for this launch and the one the next launch will use.
/// The current scope is fixed when the app starts; only the next launch can change.
/// Values are app names, or nil for the whole display.
struct SharingScope: Equatable {
    var current: String?
    var next: String?
    /// This launch was started with `--share-app`, which lasts one launch only.
    var startedWithFlag: Bool

    var isLocked: Bool { current != nil }
    var changesOnRelaunch: Bool { current != next }

    var now: String {
        guard let current else {
            return "Now: whole display. The model sees every window on the display you're using."
        }
        return "Now: only \(current). Locked until you quit."
            + (startedWithFlag ? " Set by --share-app for this launch only." : "")
    }

    var disclosure: String {
        guard let app = current ?? next else {
            return "Pick one app to send only its windows. Your voice and typed requests still go to the model."
        }
        return "Only \(app)'s windows are captured; other windows and the menu bar stay out of screenshots. "
            + "Your voice and typed requests still go to the model. While sharing one app, Computah Live guides only: "
            + "it draws, points and answers, but never clicks or types."
    }

    var pending: String? {
        guard changesOnRelaunch else { return nil }
        return "Next launch: \(next.map { "only \($0)" } ?? "whole display"). Quit and reopen Computah Live to switch."
    }
}

enum SharedAppChoices {
    /// Regular running apps (not this one) by bundle ID, sorted by name, keeping `keeping` listed.
    @MainActor
    static func running(keeping: [String?]) -> [(id: String, name: String)] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var apps: [(id: String, name: String)] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, app.processIdentifier != ownPID,
                  let id = app.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return (id, app.localizedName ?? id)
        }
        for case let id? in keeping where seen.insert(id).inserted {
            apps.append((id, displayName(id)))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @MainActor
    static func displayName(_ bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName {
            return running
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

/// Settings rows for app-only sharing.
struct SharingSettingsSection: View {
    @ObservedObject var controller: LiveCompanionController
    @State private var choices: [(id: String, name: String)] = []

    private var scope: SharingScope {
        SharingScope(current: controller.preferences.sharedApplicationID.map(SharedAppChoices.displayName),
                     next: controller.preferences.preferredSharedApplicationID.map(SharedAppChoices.displayName),
                     startedWithFlag: CommandLine.arguments.contains("--share-app"))
    }

    var body: some View {
        let scope = scope
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Share").lineLimit(1).fixedSize()
                Spacer(minLength: 12)
                Picker("Share", selection: $controller.preferences.preferredSharedApplicationID) {
                    Text("Whole display").tag(String?.none)
                    Divider()
                    ForEach(choices, id: \.id) { Text("Only \($0.name)").tag(Optional($0.id)) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Share on next launch")
                .accessibilityHint("Takes effect after you quit and reopen Computah Live")
            }
            caption(scope.now)
            caption(scope.disclosure)
            if let pending = scope.pending {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(pending)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Quit") { NSApp.terminate(nil) }
                        .controlSize(.small)
                        .accessibilityLabel("Quit Computah Live")
                }
            }
        }
        .onAppear {
            choices = SharedAppChoices.running(keeping: [controller.preferences.sharedApplicationID,
                                                         controller.preferences.preferredSharedApplicationID])
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

enum SpeechLanguages {
    /// Languages this Mac can recognize, by identifier and localized name, keeping `current` listed.
    static func choices(keeping current: String) -> [(id: String, name: String)] {
        var ids = Set(supported)
        ids.insert(current)
        return ids.map { ($0, name($0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func name(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    private static let supported: [String] = SFSpeechRecognizer.supportedLocales().map(\.identifier)
}

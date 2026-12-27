import AppKit
import Speech
import SwiftUI
import ClankerCore

/// An app by bundle ID, with the name shown for it.
struct SharedApp: Equatable, Hashable {
    var id: String
    var name: String
}

/// What screenshots contain for this launch (`current`, `excludedNow`) and what the next launch will use
/// (`next`, `excludedNext`). The current scope is fixed when the app starts. Apps are compared by bundle ID.
/// Sharing one app already leaves every other app out, so exclusions only matter for the whole display,
/// except when the shared app is itself excluded: that conflict must be resolved, never shared silently.
struct SharingScope: Equatable {
    var current: SharedApp?
    var next: SharedApp?
    var excludedNow: [SharedApp] = []
    var excludedNext: [SharedApp] = []
    /// This launch was started with `--share-app`, which lasts one launch only.
    var startedWithFlag: Bool

    var conflictNow: SharedApp? { current.flatMap { Self.blocks(excludedNow, $0.id) ? $0 : nil } }
    var conflictNext: SharedApp? { next.flatMap { Self.blocks(excludedNext, $0.id) ? $0 : nil } }
    var changesOnRelaunch: Bool {
        Self.effect(current, excludedNow) != Self.effect(next, excludedNext)
    }

    var now: String {
        if let app = conflictNow {
            return "Now: \(label(app)) is shared and also excluded, so nothing from it is sent. Locked until you quit."
        }
        guard let current else {
            return excludedNow.isEmpty
                ? "Now: whole display. The model sees every window on the display you’re using."
                : "Now: whole display except \(list(excludedNow)). Guide only until you quit."
        }
        return "Now: only \(label(current)). Locked until you quit."
            + (startedWithFlag ? " Set by --share-app for this launch only." : "")
    }

    /// Describes this launch only; a pending choice never changes it.
    var disclosure: String {
        guard let current, conflictNow == nil else {
            return (excludedNow.isEmpty ? "" : "Excluded apps’ windows and the menu bar are left out of screenshots; "
                    + "windows behind them show in full. ")
                + "Your voice and typed requests still go to the model."
        }
        return "Only \(label(current))'s windows are captured, including parts covered by other windows; "
            + "other apps and the menu bar stay out. Your voice and typed requests still go to the model. "
            + "While sharing one app, Clanker guides only: it draws, points and answers, but never clicks or types."
    }

    /// Nil when nothing changes, or when the next launch has a conflict to resolve first.
    var pending: String? {
        guard changesOnRelaunch, conflictNext == nil else { return nil }
        let what: String
        if let next {
            what = "only \(label(next))"
        } else {
            what = excludedNext.isEmpty ? "whole display" : "whole display except \(list(excludedNext)), guide only"
        }
        return "Next launch: \(what). Quit and reopen Clanker to switch."
    }

    var blockingParent: SharedApp? {
        guard let next else { return nil }
        return excludedNext.first { $0.id != next.id && ScreenCapturePipeline.exclusion($0.id, covers: next.id) }
    }

    var conflict: String? {
        if let parent = blockingParent {
            return "Excluding \(label(parent)) also excludes its helpers. Remove it from Exclude to share this app."
        }
        return conflictNext.map { "\(label($0)) is chosen to share and also excluded. Choose one before relaunching." }
    }

    /// The name, plus the bundle ID when another app here has the same name.
    func label(_ app: SharedApp) -> String {
        let all = [current, next].compactMap { $0 } + excludedNow + excludedNext
        return all.contains { $0.name == app.name && $0.id != app.id } ? "\(app.name) (\(app.id))" : app.name
    }

    private func list(_ apps: [SharedApp]) -> String {
        ListFormatter.localizedString(byJoining: apps.map(label))
    }

    private enum Effect: Equatable { case app(String), blocked(String), display(Set<String>) }

    private static func effect(_ shared: SharedApp?, _ excluded: [SharedApp]) -> Effect {
        guard let shared else { return .display(Set(excluded.map(\.id))) }
        return blocks(excluded, shared.id) ? .blocked(shared.id) : .app(shared.id)
    }

    /// Matches capture: excluding an app also excludes bundle IDs under it, such as its helpers.
    static func blocks(_ excluded: [SharedApp], _ id: String) -> Bool {
        excluded.contains { ScreenCapturePipeline.exclusion($0.id, covers: id) }
    }
}

enum SharedAppChoices {
    /// Regular running apps (not this one) by bundle ID, sorted by name, keeping `keeping` listed.
    @MainActor
    static func running(keeping: [String]) -> [SharedApp] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var apps: [SharedApp] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, app.processIdentifier != ownPID,
                  let id = app.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return SharedApp(id: id, name: app.localizedName ?? id)
        }
        for id in keeping where seen.insert(id).inserted {
            apps.append(SharedApp(id: id, name: displayName(id)))
        }
        return disambiguated(apps)
    }

    /// Sorted by name; apps that share a name also show their bundle ID.
    static func disambiguated(_ apps: [SharedApp]) -> [SharedApp] {
        let counts = Dictionary(apps.map { ($0.name, 1) }, uniquingKeysWith: +)
        return apps
            .map { counts[$0.name, default: 0] > 1 ? SharedApp(id: $0.id, name: "\($0.name) (\($0.id))") : $0 }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @MainActor
    static func app(_ bundleID: String) -> SharedApp { SharedApp(id: bundleID, name: displayName(bundleID)) }

    @MainActor
    static func displayName(_ bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName {
            return running
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        let raw = FileManager.default.displayName(atPath: url.path)
        return raw.lowercased().hasSuffix(".app") ? String(raw.dropLast(4)) : raw
    }
}

/// Settings rows for app-only sharing and excluded apps.
struct SharingSettingsRows: View {
    @ObservedObject var controller: LiveCompanionController
    @State private var choices: [SharedApp] = []
    @State private var nameCache: [String: String]

    @MainActor
    init(controller: LiveCompanionController) {
        self.controller = controller
        _nameCache = State(initialValue: Self.resolveNames(for: Self.bundleIDs(in: controller.preferences)))
    }

    private var prefs: CompanionPreferences { controller.preferences }

    private static func bundleIDs(in prefs: CompanionPreferences) -> [String] {
        [prefs.sharedApplicationID, prefs.preferredSharedApplicationID].compactMap { $0 }
            + prefs.excludedApplicationIDs + prefs.preferredExcludedApplicationIDs
    }

    @MainActor
    private static func resolveNames(for ids: [String]) -> [String: String] {
        var names: [String: String] = [:]
        for id in Set(ids) {
            names[id] = SharedAppChoices.displayName(id)
        }
        return names
    }

    private var trackedBundleIDs: [String] { Self.bundleIDs(in: prefs) }

    private var uniqueExcludedNext: [String] {
        var seen = Set<String>()
        return prefs.preferredExcludedApplicationIDs.filter { seen.insert($0).inserted }
    }

    private func cachedApp(_ bundleID: String) -> SharedApp {
        SharedApp(id: bundleID, name: nameCache[bundleID] ?? bundleID)
    }

    private func refreshChoices() {
        let kept = trackedBundleIDs
        choices = SharedAppChoices.running(keeping: kept)
        var names = nameCache
        for id in Set(kept) where names[id] == nil {
            names[id] = SharedAppChoices.displayName(id)
        }
        nameCache = names
    }

    private var scope: SharingScope {
        SharingScope(current: prefs.sharedApplicationID.map(cachedApp),
                     next: prefs.preferredSharedApplicationID.map(cachedApp),
                     excludedNow: prefs.excludedApplicationIDs.map(cachedApp),
                     excludedNext: uniqueExcludedNext.map(cachedApp),
                     startedWithFlag: CommandLine.arguments.contains("--share-app"))
    }

    var body: some View {
        let scope = scope
        SettingsRow("Share", note: scope.now + " " + scope.disclosure) {
            Picker("Share", selection: $controller.preferences.preferredSharedApplicationID) {
                Text("Whole display").tag(String?.none)
                Divider()
                ForEach(choices, id: \.id) { Text("Only \($0.name)").tag(Optional($0.id)) }
            }
            .labelsHidden()
            .frame(maxWidth: 200, alignment: .trailing)
            .accessibilityLabel("Share on next launch")
            .accessibilityHint("Takes effect after you quit and reopen Clanker")
        }
        .onAppear(perform: refreshChoices)
        .onChange(of: trackedBundleIDs) { _, _ in refreshChoices() }
        excluded
        if let conflict = scope.conflict, let app = scope.conflictNext {
            SettingsRow("Shared and excluded", note: conflict, warns: true) {
                Group {
                    if scope.blockingParent == nil {
                        Button("Share") { controller.preferences.preferredExcludedApplicationIDs.removeAll { $0 == app.id } }
                            .accessibilityLabel("Share \(scope.label(app))")
                    }
                    Button("Keep excluded") { controller.preferences.preferredSharedApplicationID = nil }
                }
                .buttonStyle(.setup(.secondary, small: true))
            }
        }
        if let pending = scope.pending {
            SettingsRow("Waiting for a restart", note: pending, warns: true) {
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.setup(.secondary, small: true))
                    .accessibilityLabel("Quit Clanker")
            }
        }
    }

    private var excluded: some View {
        VStack(spacing: 0) {
            SettingsRow("Exclude") {
                Menu("Add app") {
                    ForEach(choices.filter { !prefs.preferredExcludedApplicationIDs.contains($0.id) }, id: \.id) { app in
                        Button(app.name) { controller.preferences.preferredExcludedApplicationIDs.append(app.id) }
                    }
                }
                .fixedSize()
                .controlSize(.small)
                .accessibilityLabel("Exclude an app on next launch")
            }
            ForEach(uniqueExcludedNext, id: \.self) { id in
                let name = nameCache[id] ?? id
                HStack(spacing: 6) {
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    RemoveButton("Stop excluding \(name)") { controller.preferences.preferredExcludedApplicationIDs.removeAll { $0 == id } }
                }
                .font(.system(size: 12))
                .padding(.horizontal, SettingsRow<EmptyView>.inset)
                .padding(.bottom, 4)
            }
        }
    }
}

enum SpeechLanguages {
    /// Languages this Mac can recognize, by identifier and localized name, keeping `current` listed.
    /// `en_US` and `en-US` are the same language, so each language appears once; `current` wins.
    static func choices(keeping current: String, available: [String] = supported) -> [(id: String, name: String)] {
        var keys = Set<String>()
        var names = Set<String>()
        var out: [(id: String, name: String)] = []
        for id in [current] + available.sorted() {
            let shown = name(id)
            guard keys.insert(key(id)).inserted, names.insert(shown).inserted else { continue }
            out.append((id, shown))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func name(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    private static func key(_ id: String) -> String { id.replacingOccurrences(of: "_", with: "-").lowercased() }

    static let supported: [String] = SFSpeechRecognizer.supportedLocales().map(\.identifier)
}

import AppKit
import ClankerCore
import SwiftUI

// MARK: - Settings & Diagnostics Popover

/// Settings: a few plain rows. Debug details appear only when launched with --debug.
public struct SettingsPopover: View {
    @ObservedObject public var controller: LiveCompanionController
    @State private var wakeWordsText = ""
    @State private var showAppNotes = false
    @State private var showLearned = false
    @State private var newNoteApp = ""
    @State private var newNoteText = ""

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                modelSection
                Divider()
                voiceSection
                row("Guide only") {
                    Toggle("Guide only", isOn: $controller.preferences.guideOnly)
                        .disabled(controller.preferences.readOnlyGuidanceOnly)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                if controller.preferences.guideOnly {
                    Text(guideOnlyCaption)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                row("Take focus for actions") {
                    Toggle("Take focus for actions", isOn: $controller.preferences.preferForegroundControl)
                        .disabled(controller.preferences.guideOnly)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Text(foregroundCaption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SharingSettingsSection(controller: controller)
                Divider()
                row("Cursor speed") {
                    Picker("Cursor speed", selection: Binding(
                        get: { controller.preferences.cursorSpeed },
                        set: { CursorSpeedSetting.set($0, on: controller) }
                    )) {
                        ForEach(CursorSpeedPreset.allCases) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                }
                row("Show in screen recordings") {
                    ShowInRecordingsSwitch()
                }
                row("Parallel helpers") {
                    Toggle("Parallel helpers", isOn: $controller.preferences.enableHelpers)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                wakeWord
                appNotesSection
                learnedSection(expanded: showLearned)
                spendingLimit

                Divider()

                HStack(spacing: 8) {
                    Button("Permissions…") { NotificationCenter.default.post(name: PermissionsWindowController.openRequest, object: nil) }
                }
                .controlSize(.small)

                if controller.preferences.showLatencyHUD {
                    Divider()
                    Text("Epoch \(controller.coordinator.stateEpoch) · Steering \(controller.coordinator.steeringRevision) · Driver \(controller.driverHealth.ok ? "ok" : "unavailable")")
                        .font(.system(size: 10.5).monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13))
            .padding(16)
        }
        .frame(width: 376, alignment: .leading)
        .frame(maxHeight: 540)
    }

    private var modelSection: some View {
        let model = controller.preferences.model
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.provider.displayName).fontWeight(.medium)
                    Text(model.provider == .offlineRehearsal ? "Practice on this Mac" : model.modelID)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.modelID)
                }
                Spacer()
                Button("Change…") {
                    NotificationCenter.default.post(name: OnboardingWindowController.apiKeyRequest, object: nil)
                }
                .accessibilityLabel("Change model or API key")
                .controlSize(.small)
            }
            if model.provider != .offlineRehearsal {
                Text(model.isLocalEndpoint ? "On-device voice · Local server" : "Screenshots go to " + (URL(string: model.endpointURL)?.host ?? model.provider.shortName))
                    .font(.caption).foregroundStyle(.secondary)
                Button("Switch to offline practice") {
                    controller.setProviderConfiguration(.defaultConfiguration(for: .offlineRehearsal), apiKey: nil)
                }
                .buttonStyle(.link).font(.caption)
            }
        }
    }

    /// Why Guide only is on, and why the switch can't be turned off when it's locked for this launch.
    private var guideOnlyCaption: String {
        let what = "Points, draws and answers. Never clicks or types."
        if controller.preferences.sharedApplicationID != nil || !controller.preferences.excludedApplicationIDs.isEmpty {
            return what + " On while sharing is limited."
        }
        if controller.preferences.readOnlyGuidanceOnly {
            return what + " Set by --read-only for this launch."
        }
        return what
    }

    /// What the main task does when an action needs focus. Helpers wait for focus on their own either way.
    private var foregroundCaption: String {
        if controller.preferences.guideOnly { return "Off in Guide only." }
        return controller.preferences.preferForegroundControl
            ? "Brings a window to the front when a click or shortcut needs it, for that one action. "
                + "Esc stops it, and so does using your mouse or keyboard during it."
            : "Clicks and keys go to windows in the background. System shortcuts are off. Opening an app still brings it to the front."
    }

    private var voiceSection: some View {
        let needsOpenAIKey = controller.preferences.transcriptionBackend == .gptLiveTranscribe
            && (controller.effectiveOpenAIAPIKey ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            row("Voice") {
                Picker("Voice", selection: $controller.preferences.transcriptionBackend) {
                    Text("On this Mac").tag(TranscriptionBackendKind.appleOnDevice)
                    if !controller.preferences.model.isLocalEndpoint {
                        Text("GPT-Live-Transcribe").tag(TranscriptionBackendKind.gptLiveTranscribe)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if needsOpenAIKey {
                Text("GPT-Live-Transcribe needs an OpenAI API key. Switch to On this Mac or add an OpenAI key.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.preferences.transcriptionBackend == .appleOnDevice {
                row("Language") {
                    Picker("Language", selection: $controller.preferences.speechLocaleIdentifier) {
                        ForEach(SpeechLanguages.choices(keeping: controller.preferences.speechLocaleIdentifier), id: \.id) {
                            Text($0.name).tag($0.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 200, alignment: .trailing)
                    .accessibilityLabel("Language you speak")
                }
                Text("The language you speak. Some languages need a one-time download in System Settings > Keyboard > Dictation.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            row("Speak replies") {
                Toggle("Speak replies", isOn: $controller.preferences.speakReplies)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Text(controller.preferences.speakReplies
                 ? "Your Mac reads replies aloud. The text isn't sent anywhere to be spoken."
                 : "Replies appear on screen only.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appNotesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("App notes") {
                HStack(spacing: 8) {
                    Button(showAppNotes ? "Hide" : "Edit (\(controller.appNotes.values.reduce(0) { $0 + $1.count }))") {
                        showAppNotes.toggle()
                    }
                    .controlSize(.small)
                    Toggle("App notes", isOn: $controller.preferences.appNotesEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            if showAppNotes {
                Text("Sent only while that app is on screen. Confirmations still apply.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TextField("App (e.g. Mail)", text: $newNoteApp)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 108)
                    TextField("Preference note", text: $newNoteText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addAppNote)
                    Button("Add", action: addAppNote)
                        .disabled(newNoteApp.trimmingCharacters(in: .whitespaces).isEmpty
                                  || newNoteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .controlSize(.small)
                ForEach(controller.appNotes.keys.sorted(), id: \.self) { app in
                    ForEach(controller.appNotes[app] ?? [], id: \.self) { note in
                        HStack(alignment: .top, spacing: 6) {
                            Text(app)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(note)
                                .font(.system(size: 11.5))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button {
                                controller.appNotes = AppNotesStore.removeNote(note, forApp: app, in: controller.appNotes)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove note for \(app)")
                        }
                    }
                }
            }
        }
    }

    func learnedSection(expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Learn from tasks") {
                HStack(spacing: 8) {
                    if !controller.learnedRoutes.isEmpty {
                        Button(expanded ? "Hide" : "Show (\(controller.learnedRoutes.count))") { showLearned.toggle() }
                            .controlSize(.small)
                    }
                    Toggle("Learn from tasks", isOn: $controller.preferences.learnsFromTasks)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            if expanded || controller.learnedRoutes.isEmpty {
                Text("Remembers how a task was done so the next one like it goes faster. Kept on this Mac, without the text it typed.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if expanded, !controller.learnedRoutes.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(controller.learnedRoutes.sorted { $0.lastUsed > $1.lastUsed }) { learnedRow($0) }
                    }
                }
                .frame(maxHeight: 200)
                Button("Forget all") { controller.learnedRoutes = [] }
                    .controlSize(.small)
            }
        }
    }

    private func learnedRow(_ route: LearnedRoute) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(route.request)
                    .font(.system(size: 11.5, weight: .medium))
                Text("\(route.app): \(route.steps.joined(separator: " → "))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                controller.learnedRoutes.removeAll { $0.id == route.id }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Forget: \(route.request)")
        }
    }

    private func addAppNote() {
        let updated = AppNotesStore.addNote(newNoteText, forApp: newNoteApp, in: controller.appNotes)
        if updated != controller.appNotes {
            controller.appNotes = updated
            newNoteText = ""
        }
    }

    /// Say "computer" (or your own phrase) to summon the composer and start listening. Runs on this Mac only.
    private var wakeWord: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Wake word") {
                Toggle("Wake word", isOn: $controller.preferences.wakeWordEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            if controller.preferences.wakeWordEnabled {
                HStack(spacing: 8) {
                    TextField("computer", text: $wakeWordsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(commitWakeWords)
                        .accessibilityLabel("Wake words, separated by commas")
                    Picker("Sensitivity", selection: $controller.preferences.wakeWordSensitivity) {
                        ForEach(WakeWordSensitivity.allCases) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .controlSize(.small)
                Text(controller.wakeWordState.caption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { wakeWordsText = controller.preferences.wakeWords.joined(separator: ", ") }
        .onDisappear(perform: commitWakeWords)
        .onChange(of: controller.preferences.wakeWordEnabled) { _, on in
            if on { controller.wakeWordEngine.requestPermissionsIfNeeded() }
        }
    }

    private func commitWakeWords() {
        let parsed = WakeWordMatcher.parse(wakeWordsText)
        if parsed != controller.preferences.wakeWords { controller.preferences.wakeWords = parsed }
        wakeWordsText = parsed.joined(separator: ", ")
    }

    /// The spending limit and what's been spent against it.
    private var spendingLimit: some View {
        let cap = controller.preferences.spendCapUSD
        let spent = controller.spentUSD
        return VStack(alignment: .leading, spacing: 6) {
            row("Spending limit") {
                HStack(spacing: 4) {
                    Text("$").foregroundStyle(.secondary)
                    TextField("Limit", value: $controller.preferences.spendCapUSD, format: .number.precision(.fractionLength(0)))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .accessibilityLabel("Spending limit in dollars")
                    Stepper("Spending limit", value: $controller.preferences.spendCapUSD, in: 1...1000, step: 5)
                        .labelsHidden()
                }
                .controlSize(.small)
            }
            ProgressView(value: min(spent, cap), total: max(cap, 0.01))
                .tint(spent >= cap ? .orange : LiveVisualTokens.accent)
                .accessibilityLabel("Spent")
                .accessibilityValue(StatusLine.spend(spent, of: cap))
            Text(spent >= cap ? "\(StatusLine.spend(spent, of: cap)). Raise the limit to keep going." : StatusLine.spend(spent, of: cap))
                .font(.system(size: 11.5))
                .foregroundStyle(spent >= cap ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title).lineLimit(1).fixedSize()
            Spacer(minLength: 12)
            control()
        }
    }
}

/// Cursor speed is saved so it survives relaunches; the controller reads it on every move.
@MainActor
enum CursorSpeedSetting {
    static let defaultsKey = "ComputahLive.cursorSpeed"

    static func set(_ preset: CursorSpeedPreset, on controller: LiveCompanionController) {
        UserDefaults.standard.set(preset.rawValue, forKey: defaultsKey)
        guard controller.preferences.cursorSpeed != preset else { return }
        controller.preferences.cursorSpeed = preset
    }

    static func restore(into controller: LiveCompanionController) {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = CursorSpeedPreset(rawValue: raw),
              controller.preferences.cursorSpeed != preset else { return }
        controller.preferences.cursorSpeed = preset
    }
}

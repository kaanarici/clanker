import AppKit
import ClankerCore
import SwiftUI

/// Settings, hanging from the composer: a few short groups. A line of explanation only where a switch needs one.
public struct SettingsPopover: View {
    @ObservedObject private var controller: LiveCompanionController
    private let maxHeight: CGFloat
    @State private var wakeWordsText = ""
    @State private var showAppNotes = false
    @State private var newNoteApp = ""
    @State private var newNoteText = ""

    public init(controller: LiveCompanionController, maxHeight: CGFloat = 540) {
        self.controller = controller
        self.maxHeight = maxHeight
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SetupGroup { model }
                section("Voice") { voice }
                section("Control") { control }
                section("Privacy") {
                    SharingSettingsRows(controller: controller)
                    SettingsRow("Show in screen recordings") { ShowInRecordingsSwitch() }
                }
                section("Memory and spending") { appNotes; spendingLimit }
                HStack(spacing: 8) {
                    Button("Permissions…") { NotificationCenter.default.post(name: PermissionsWindowController.openRequest, object: nil) }
                    if controller.preferences.model.provider != .offlineRehearsal {
                        Button("Practice offline") { controller.setProviderConfiguration(.defaultConfiguration(for: .offlineRehearsal), apiKey: nil) }
                            .help("Try Clanker with a scripted model that sends nothing anywhere")
                    }
                }
                .buttonStyle(.setup(.secondary, small: true))
            }
            .font(.system(size: 13))
            .padding(16)
        }
        .frame(width: 376, alignment: .leading)
        .frame(maxHeight: maxHeight)
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.quiet).padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            SetupGroup(content: rows)
        }
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>, note: String? = nil) -> some View {
        SettingsRow(title, note: note) { SettingsSwitch(title, isOn: isOn) }
    }

    // MARK: Model

    private var model: some View {
        let model = controller.preferences.model
        let practice = model.provider == .offlineRehearsal
        return SettingsRow(model.provider.displayName, note: practice ? "Practice on this Mac"
                           : model.isLocalEndpoint ? "\(model.modelID) on your own server. Your voice stays on this Mac."
                           : "\(model.modelID). Screenshots go to \(URL(string: model.endpointURL)?.host ?? model.provider.shortName).") {
            Button("Change…") { NotificationCenter.default.post(name: OnboardingWindowController.apiKeyRequest, object: nil) }
                .buttonStyle(.setup(.secondary, small: true))
                .accessibilityLabel("Change model or API key")
        }
    }

    // MARK: Voice

    @ViewBuilder private var voice: some View {
        let needsOpenAIKey = controller.preferences.transcriptionBackend == .gptLiveTranscribe
            && (controller.effectiveOpenAIAPIKey ?? "").isEmpty
        SettingsRow("Hears you with", note: needsOpenAIKey ? "GPT-Live-Transcribe needs an OpenAI key. Add one, or choose this Mac." : nil, warns: true) {
            Picker("Hears you with", selection: $controller.preferences.transcriptionBackend) {
                Text("This Mac").tag(TranscriptionBackendKind.appleOnDevice)
                if !controller.preferences.model.isLocalEndpoint {
                    Text("GPT-Live-Transcribe").tag(TranscriptionBackendKind.gptLiveTranscribe)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        if controller.preferences.transcriptionBackend == .appleOnDevice {
            SettingsRow("Language") {
                Picker("Language", selection: $controller.preferences.speechLocaleIdentifier) {
                    ForEach(SpeechLanguages.choices(keeping: controller.preferences.speechLocaleIdentifier), id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 200, alignment: .trailing)
                .help("Some languages need a one-time download in System Settings > Keyboard > Dictation")
                .accessibilityLabel("Language you speak")
            }
        }
        toggle("Speak replies", $controller.preferences.speakReplies)
            .help("Your Mac reads replies aloud. The text isn’t sent anywhere to be spoken.")
        wakeWord
    }

    /// Say "computer" (or your own phrase) to summon the composer and start listening. Runs on this Mac only.
    private var wakeWord: some View {
        let isOn = controller.preferences.wakeWordEnabled
        return VStack(spacing: 0) {
            toggle("Wake word", $controller.preferences.wakeWordEnabled, note: isOn ? controller.wakeWordState.caption : nil)
            if isOn {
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
                .padding([.horizontal, .bottom], SettingsRow<EmptyView>.inset)
            }
        }
        .onAppear { wakeWordsText = controller.preferences.wakeWords.joined(separator: ", ") }
        .onDisappear(perform: commitWakeWords)
        .onChange(of: isOn) { _, on in
            if on { controller.wakeWordEngine.requestPermissionsIfNeeded() }
        }
    }

    private func commitWakeWords() {
        let parsed = WakeWordMatcher.parse(wakeWordsText)
        if parsed != controller.preferences.wakeWords { controller.preferences.wakeWords = parsed }
        wakeWordsText = parsed.joined(separator: ", ")
    }

    // MARK: Control

    @ViewBuilder private var control: some View {
        let prefs = controller.preferences
        toggle("Guide only", $controller.preferences.guideOnly, note: prefs.guideOnly ? guideOnlyNote : nil)
            .disabled(prefs.readOnlyGuidanceOnly)
        // Helpers wait for focus on their own either way.
        toggle("Take focus for actions", $controller.preferences.preferForegroundControl, note: prefs.guideOnly ? nil
               : prefs.preferForegroundControl ? "Brings a window forward when a click or shortcut needs it. Esc, or using your mouse or keyboard, stops it."
               : "Clicks and keys go to windows in the background. System shortcuts are off.")
            .disabled(prefs.guideOnly)
        SettingsRow("Cursor speed") {
            Picker("Cursor speed", selection: $controller.preferences.cursorSpeed) {
                ForEach(CursorSpeedPreset.allCases) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        toggle("Parallel helpers", $controller.preferences.enableHelpers)
    }

    /// Why Guide only is on, and why the switch can’t be turned off when it’s locked for this launch.
    private var guideOnlyNote: String {
        let what = "Points, draws and answers. Never clicks or types."
        if controller.preferences.sharedApplicationID != nil || !controller.preferences.excludedApplicationIDs.isEmpty {
            return what + " On while sharing is limited."
        }
        return controller.preferences.readOnlyGuidanceOnly ? what + " Set by --read-only for this launch." : what
    }

    // MARK: Memory and spending

    private var appNotes: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow("App notes", note: showAppNotes ? "Sent only while that app is on screen. Approvals still apply." : nil) {
                Button(showAppNotes ? "Hide" : "Edit (\(controller.appNotes.values.reduce(0) { $0 + $1.count }))") { showAppNotes.toggle() }
                    .buttonStyle(.setup(.secondary, small: true))
                    .accessibilityLabel(showAppNotes ? "Hide app notes" : "Edit app notes")
                SettingsSwitch("App notes", isOn: $controller.preferences.appNotesEnabled)
            }
            if showAppNotes {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        TextField("App", text: $newNoteApp).frame(width: 84)
                        TextField("What to remember", text: $newNoteText).onSubmit(addAppNote)
                        Button("Add", action: addAppNote)
                            .buttonStyle(.setup(.secondary, small: true))
                            .disabled([newNoteApp, newNoteText].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty })
                    }
                    .textFieldStyle(.roundedBorder)
                    ForEach(controller.appNotes.keys.sorted(), id: \.self) { app in
                        ForEach(controller.appNotes[app] ?? [], id: \.self) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(Text(app).fontWeight(.semibold))  \(note)").fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                RemoveButton("Remove note for \(app)") {
                                    controller.appNotes = AppNotesStore.removeNote(note, forApp: app, in: controller.appNotes)
                                }
                            }
                            .font(.system(size: 12))
                        }
                    }
                }
                .padding([.horizontal, .bottom], SettingsRow<EmptyView>.inset)
            }
        }
    }

    private func addAppNote() {
        let updated = AppNotesStore.addNote(newNoteText, forApp: newNoteApp, in: controller.appNotes)
        if updated != controller.appNotes {
            controller.appNotes = updated
            newNoteText = ""
        }
    }

    /// The spending limit and what’s been spent against it.
    private var spendingLimit: some View {
        let cap = controller.preferences.spendCapUSD, spent = controller.spentUSD, reached = spent >= cap
        return VStack(spacing: 0) {
            SettingsRow("Spending limit", note: StatusLine.spend(spent, of: cap) + (reached ? ". Raise the limit to keep going." : ""), warns: reached) {
                HStack(spacing: 4) {
                    Text("$").foregroundStyle(.quiet)
                    TextField("Limit", value: $controller.preferences.spendCapUSD, format: .number.precision(.fractionLength(0)))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .accessibilityLabel("Spending limit in dollars")
                    Stepper("Spending limit", value: $controller.preferences.spendCapUSD, in: 1...1000, step: 5).labelsHidden()
                }
                .controlSize(.small)
            }
            if spent > 0 {
                ProgressView(value: min(spent, cap), total: max(cap, 0.01))
                    .tint(reached ? .orange : LiveVisualTokens.accent)
                    .padding([.horizontal, .bottom], SettingsRow<EmptyView>.inset)
                    .accessibilityHidden(true)   // the line above says it
            }
        }
    }
}

// MARK: - Rows

/// What a setting is called, its control on the right, and a line under both when it needs one.
struct SettingsRow<Control: View>: View {
    private let title: String
    private let note: String?
    private let warns: Bool
    private let control: Control

    static var inset: CGFloat { 12 }

    init(_ title: String, note: String? = nil, warns: Bool = false, @ViewBuilder control: () -> Control) {
        self.title = title
        self.note = note
        self.warns = warns
        self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1).fixedSize()
                Spacer(minLength: 12)
                control
            }
            .frame(minHeight: 24)
            if let note {
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.quiet))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 7)
    }
}

struct SettingsSwitch: View {
    private let title: String
    @Binding private var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
    }
}

/// The × at the end of a line in a list.
struct RemoveButton: View {
    private let label: String
    private let action: () -> Void

    init(_ label: String, action: @escaping () -> Void) {
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.quiet).frame(width: 20, height: 20).contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// One-time migration from the legacy `UserDefaults` cursor-speed key into `PreferencesStore`.
/// Never overwrites an existing `preferences.json` value or launch override.
@MainActor
enum CursorSpeedSetting {
    static let defaultsKey = "ComputahLive.cursorSpeed"

    static func migrateLegacyIfNeeded(into controller: LiveCompanionController) {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = CursorSpeedPreset(rawValue: raw) else { return }
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        if let file = controller.preferencesFile, FileManager.default.fileExists(atPath: file.path) { return }
        guard controller.preferences.cursorSpeed == CompanionPreferences().cursorSpeed,
              controller.preferences.cursorSpeed != preset else { return }
        controller.preferences.cursorSpeed = preset
    }
}

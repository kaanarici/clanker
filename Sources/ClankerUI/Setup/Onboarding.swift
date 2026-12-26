import Combine
import AppKit
import ClankerCore
import SwiftUI

/// First-run setup: welcome, permissions, shortcut, voice, a few live practice tasks, done.
/// One window with only a close button. Every step has the same shape: something live on the sky, a line
/// about it, and the buttons in a bar that never moves.
@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    public static let openRequest = Notification.Name("ComputahLive.openOnboarding")
    public static let apiKeyRequest = Notification.Name("ComputahLive.openAPIKey")
    static let completedKey = "ComputahLive.onboardingCompleted"
    public static var isCompleted: Bool {
        get { UserDefaults.standard.bool(forKey: completedKey) }
        set { UserDefaults.standard.set(newValue, forKey: completedKey) }
    }

    private let controller: LiveCompanionController
    private let shortcut: GlobalShortcut?
    private let loadKey: KeySetup.KeyLoader
    private let onFinish: () -> Void
    private var window: NSWindow?
    /// The real window, for design shots.
    package var shownWindow: NSWindow? { window }

    public init(controller: LiveCompanionController, shortcut: GlobalShortcut?, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.shortcut = shortcut
        self.loadKey = { APIKeyStore.load(for: $0) }
        self.onFinish = onFinish
        super.init()
    }

    package init(controller: LiveCompanionController, shortcut: GlobalShortcut?, loadKey: @escaping KeySetup.KeyLoader, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.shortcut = shortcut
        self.loadKey = loadKey
        self.onFinish = onFinish
        super.init()
    }

    /// `hidden` (design shots) builds the real window under the desktop picture without taking focus.
    public func show(hidden: Bool = false) {
        if let window {
            AppDisplay.place(window, fromTop: 110)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: OnboardingView.size),
                           styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        // No title bar or traffic lights: the hero runs to the top edge. Our own close sits in the hero.
        win.standardWindowButton(.closeButton)?.isHidden = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.delegate = self
        let host = NSHostingView(rootView: OnboardingView(
            controller: controller,
            shortcut: shortcut,
            setup: KeySetup(controller: controller, loadKey: loadKey),
            finish: { [weak self] in self?.finish() },
            dismiss: { [weak self] in self?.window?.close() }
        ))
        // Otherwise the hidden title bar still adds its height below the buttons.
        host.safeAreaRegions = []
        win.contentView = host
        // On the composer's display, just below it, so its arrows point up at it.
        AppDisplay.place(win, fromTop: 110)
        window = win
        win.sharingType = .readOnly
        if hidden {
            win.level = AppDisplay.hiddenLevel
            win.orderFrontRegardless()
            return
        }
        win.makeKeyAndOrderFront(nil)
        // The practice tasks live in this window, so the agent must be able to see and act on it.
        PracticeSurfaces.add(win.windowNumber)
        NSApp.activate()
    }

    private func finish() {
        Self.isCompleted = true
        window?.close()
    }

    public func windowWillClose(_ notification: Notification) {
        if let number = window?.windowNumber { PracticeSurfaces.remove(number) }
        shortcut?.register(LiveShortcut.saved)
        window = nil
        onFinish()
    }
}

// MARK: - Steps

package enum OnboardingStep: Int, CaseIterable {
    case welcome, apiKey, permissions, shortcut, voice, practice, finish

    var previous: OnboardingStep? { OnboardingStep(rawValue: rawValue - 1) }
}

struct PracticeTask: Identifiable {
    let id: Int
    let say: String
    let why: String
    let check: @MainActor (LiveCompanionController, PracticeBaseline) -> Bool
}

struct PracticeBaseline {
    var strokes = 0
    var labels = 0
}

@MainActor private let practiceTasks: [PracticeTask] = [
    PracticeTask(id: 0, say: "Circle the Export button",
                 why: "It can point things out on your screen.",
                 check: { c, b in c.renderSnapshot.strokes.count > b.strokes }),
    PracticeTask(id: 1, say: "Label the 2 PM meeting “moved to Friday”",
                 why: "It can label things on your screen.",
                 check: { c, b in c.renderSnapshot.labels.count > b.labels }),
    PracticeTask(id: 2, say: "Save the draft",
                 why: "It finds the button and clicks it.",
                 check: { c, _ in c.practiceLastButtonClicked == "Save Draft" }),
    PracticeTask(id: 3, say: "Add “Ship it Friday” to the notes",
                 why: "It can type into the app you’re using.",
                 check: { c, _ in c.practiceDocumentText.localizedCaseInsensitiveContains("ship it friday") })
]

package struct OnboardingView: View {
    package static let size = CGSize(width: 680, height: 496)

    @ObservedObject var controller: LiveCompanionController
    let shortcut: GlobalShortcut?
    let finish: () -> Void
    var dismiss: () -> Void = {}

    @State private var step: OnboardingStep
    @StateObject private var setup: KeySetup
    @State private var taskIndex = 0
    @State private var taskDone = false
    @State private var baseline = PracticeBaseline()
    @State private var allGranted: Bool
    @State private var relaunchFailed = false
    @State private var screenWasMissing = !PermissionKind.screen.isGranted
    @State private var recording: Bool
    @State private var candidate: LiveShortcut?
    @State private var heldModifiers: NSEvent.ModifierFlags = []
    @State private var tries = 0
    @State private var keyMonitor: Any?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let poll = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    package init(controller: LiveCompanionController, shortcut: GlobalShortcut?, startAt: OnboardingStep = .welcome,
         setup: KeySetup? = nil, recording: Bool = false, finish: @escaping () -> Void, dismiss: @escaping () -> Void = {}) {
        self.controller = controller
        self.shortcut = shortcut
        self.finish = finish
        self.dismiss = dismiss
        _step = State(initialValue: startAt)
        _recording = State(initialValue: recording)
        _setup = StateObject(wrappedValue: setup ?? KeySetup(controller: controller))
        _allGranted = State(initialValue: Self.required.allSatisfy(\.isGranted))
    }

    package var body: some View {
        VStack(spacing: 0) {
            hero
                .frame(height: 300)
                .clipped()
                .overlay(alignment: .topLeading) { closeButton }
            words
            actionBar
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // The window has no title bar; let the hero reach the very top edge.
        .ignoresSafeArea()
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.85), value: step)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8), value: taskDone)
        .onReceive(poll) { _ in onPoll() }
        .onReceive(NotificationCenter.default.publisher(for: GlobalShortcut.pressed)) { _ in
            if step == .shortcut { tries += 1 }
        }
        .onChange(of: step) { _, new in enter(new) }
        .onDisappear { stopRecording() }
    }

    // MARK: Hero

    private var sky: some View {
        LinearGradient(
            colors: LiveVisualTokens.heroSky,
            startPoint: .top, endPoint: .bottom
        )
    }

    @ViewBuilder
    private var hero: some View {
        ZStack {
            sky
            switch step {
            case .welcome:
                VStack(spacing: 18) {
                    LuminousVoiceOrbView(voiceLevel: 0.3, isListening: true, size: 110, animated: true)
                    WelcomeComposerMock()
                }
            case .permissions:
                SetupGroup(raised: true) { PermissionRows(kinds: Self.required, leads: true) }
                    .frame(width: 480)
                    .environment(\.colorScheme, scheme)
            case .apiKey:
                KeyPanel(setup: setup, ready: setup.ready, raised: true)
                    .frame(width: 440)
                    .environment(\.colorScheme, scheme)
            case .shortcut:
                VStack(spacing: 18) {
                    HStack(spacing: 10) {
                        ForEach(Array((candidate ?? LiveShortcut.saved).keycaps.enumerated()), id: \.offset) { _, cap in
                            Keycap(label: cap, lit: isLit(cap))
                        }
                    }
                    // Faded while it waits for new keys, so the old shortcut doesn't read as the answer.
                    .opacity(recording && candidate == nil && heldModifiers.isEmpty ? 0.45 : 1)
                    if tries > 0, !recording {
                        Label(tries == 1 ? "Composer opened" : "Shortcut works", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
            case .voice:
                VStack(spacing: 14) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                        .offset(y: -16)
                    LuminousVoiceOrbView(voiceLevel: max(controller.voiceLevel, 0.15),
                                         isListening: controller.voiceState == .listening, size: 96, animated: true)
                }
            case .practice:
                PracticeFixture(controller: controller, task: practiceTasks[taskIndex].id)
                    .padding(.horizontal, 40)
                    .padding(.top, 52)
                    .padding(.bottom, 20)
            case .finish:
                VStack(spacing: 14) {
                    LuminousVoiceOrbView(voiceLevel: 0.2, isListening: false, size: 96, animated: true)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white)
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    /// The three permissions Clanker needs, each with what it's for and its live state.
    static let required: [PermissionKind] = [.screen, .accessibility, .microphone]

    private func isLit(_ cap: String) -> Bool {
        switch cap {
        case "⌃": return heldModifiers.contains(.control)
        case "⌥": return heldModifiers.contains(.option)
        case "⇧": return heldModifiers.contains(.shift)
        case "⌘": return heldModifiers.contains(.command)
        default: return false
        }
    }

    /// The only window control: a small glass close in the hero's corner (Esc works too).
    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .liveGlass(Circle(), interactive: true)
        // While a key is being replaced, Esc takes that back instead.
        .keyboardShortcut(step == .apiKey && setup.canKeepKey ? nil : .cancelAction)
        .help("Close")
        .accessibilityLabel("Close")
        .padding(14)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Words and buttons

    private var words: some View {
        VStack(spacing: 7) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 14))
                .lineSpacing(2)
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)
            if step == .practice, !taskDone {
                ShimmerText("\(taskIndex + 1) of \(practiceTasks.count) · Waiting for you to ask…", active: !controller.effectiveReduceMotion)
                    .font(.system(size: 13, weight: .medium))
                    .opacity(0.7)
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .id("\(step)-\(taskIndex)")
        .transition(.opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 8)
    }

    /// Back on the left, where you are in the middle, what's next on the right: the same spot on every step.
    private var actionBar: some View {
        ZStack {
            progressDots
            HStack(spacing: 8) {
                if let previous = step.previous, step != .finish {
                    Button("Back") { step = previous }.buttonStyle(.setup(.quiet)).disabled(setup.check.checking || recording)
                }
                Spacer()
                actions
            }
            .padding(.leading, 14)
            .padding(.trailing, 20)
        }
        .frame(height: 72)
    }

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.self) { s in
                Capsule()
                    .fill(Color.primary.opacity(s == step ? 0.7 : 0.18))
                    .frame(width: s == step ? 16 : 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
    }

    private var title: String {
        switch step {
        case .welcome: return "Welcome to Clanker"
        case .permissions: return allGranted ? "All set" : "Permissions"
        case .apiKey: return setup.ready ? "Connected" : setup.replacing ? "Replace your key" : "Connect a model"
        case .shortcut: return recording ? "Press your new shortcut" : "Keyboard shortcut"
        case .voice: return "Voice"
        case .practice: return taskDone ? "Done" : "Say “\(practiceTasks[taskIndex].say)”"
        case .finish: return "You’re set"
        }
    }

    private var subtitle: String {
        let keys = LiveShortcut.saved.keycaps.joined(separator: " ")
        switch step {
        case .welcome:
            return "Ask by voice or text. Clanker sees your screen and can point, click and type for you. Press Esc to stop it."
        case .permissions:
            if relaunchFailed { return "Couldn’t reopen the app. Quit it and open it again." }
            if allGranted {
                return screenWasMissing ? "Screen Recording takes effect when the app reopens." : "Everything Clanker needs is on."
            }
            return "Clanker needs these to see your screen, act for you and hear you."
        case .apiKey:
            return setup.destination
        case .shortcut:
            if let candidate, let app = candidate.systemConflict { return "\(app) already uses this shortcut. Try another." }
            if !recording, shortcut?.registrationFailed == true { return "Another app already uses \(keys). Try another." }
            if let candidate, !candidate.isUsable { return "Include ⌘, ⌥ or ⌃ so typing doesn’t trigger it." }
            return recording ? "Hold the modifiers, then press a key." : "Press \(keys) anywhere to open Clanker."
        case .voice:
            return controller.voiceState == .listening
                ? "Listening. Say what you want done."
                : "Speak your request instead of typing it."
        case .practice:
            return taskDone ? "Clanker did it." : practiceTasks[taskIndex].why
        case .finish:
            return "Press \(keys) to open Clanker, and Esc to stop a task."
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch step {
        case .welcome:
            primary("Get started") { step = .apiKey }
        case .apiKey:
            if setup.ready {
                primary("Continue") { step = .permissions }
            } else {
                if setup.canKeepKey {
                    Button("Cancel", action: setup.keepKey).buttonStyle(.setup(.quiet)).keyboardShortcut(.cancelAction)
                } else {
                    quiet("Later") { setup.cancelCheck(); step = .permissions }
                }
                Button(setup.actionTitle, action: setup.submit)
                    .buttonStyle(.setup(.primary, busy: setup.check.checking))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!setup.canCheck)
            }
        case .permissions:
            if allGranted, screenWasMissing {
                primary("Relaunch") { relaunchApp { relaunchFailed = true } }
            } else {
                if !allGranted { quiet("Later") { step = .shortcut } }
                primary("Continue") { step = .shortcut }.disabled(!allGranted)
            }
        case .shortcut:
            if recording {
                Button("Cancel") { candidate = nil; stopRecording() }.buttonStyle(.setup(.secondary))
            } else {
                Button("Change") { startRecording() }.buttonStyle(.setup(.secondary)).accessibilityLabel("Change shortcut")
                primary("Continue") { step = .voice }
            }
        case .voice:
            if controller.voiceState == .listening {
                primary("Continue") { step = .practice }
            } else {
                quiet("Skip") { step = .practice }
                primary("Use voice") { controller.toggleVoice() }
            }
        case .practice:
            if taskDone {
                primary(taskIndex + 1 < practiceTasks.count ? "Next" : "Finish") { nextTask() }
            } else {
                Button("Skip") { nextTask() }.buttonStyle(.setup(.secondary))
            }
        case .finish:
            primary("Done") { finish() }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.setup(.primary)).keyboardShortcut(.defaultAction)
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.setup(.quiet))
    }

    // MARK: Behaviour

    private func enter(_ new: OnboardingStep) {
        if new != .permissions { PermissionGuide.shared.dismiss() }
        if new == .practice { startTask(0) }
        if new != .shortcut { stopRecording() }
    }

    private func onPoll() {
        let granted = Self.required.allSatisfy(\.isGranted)
        if granted != allGranted {
            allGranted = granted
            // Moves on by itself the moment the last permission is granted (unless a relaunch is needed).
            if step == .permissions, granted, !screenWasMissing {
                PermissionGuide.shared.dismiss()
                step = .shortcut
            }
        }
        if step == .practice, !taskDone, practiceTasks[taskIndex].check(controller, baseline) {
            taskDone = true
        }
    }

    private func startTask(_ index: Int) {
        taskIndex = index
        taskDone = false
        baseline = PracticeBaseline(strokes: controller.renderSnapshot.strokes.count, labels: controller.renderSnapshot.labels.count)
        controller.practiceLastButtonClicked = ""
    }

    private func nextTask() {
        if taskIndex + 1 < practiceTasks.count { startTask(taskIndex + 1) } else { step = .finish }
    }

    private func startRecording() {
        recording = true
        candidate = nil
        shortcut?.suspend()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.type == .flagsChanged {
                heldModifiers = mods
                return event
            }
            if event.keyCode == 53 && mods.isEmpty { candidate = nil; stopRecording(); return nil }   // Esc cancels
            let picked = LiveShortcut(keyCode: UInt32(event.keyCode), modifiers: mods.rawValue)
            candidate = picked
            if picked.isUsable, picked.systemConflict == nil {
                LiveShortcut.saved = picked
                tries = 0
                stopRecording()
            }
            return nil
        }
    }

    private func stopRecording() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recording = false
        heldModifiers = []
        shortcut?.register(LiveShortcut.saved)
    }
}

import Combine
import AppKit
import ComputahLiveCore
import SwiftUI

/// First-run setup: welcome, permissions, shortcut, voice, a few live practice tasks, done.
/// One window with only a close button; a live hero on top, a light card with the step below.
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
    private let onFinish: () -> Void
    private let startAt: OnboardingStep
    private let singleStep: Bool
    private var window: NSWindow?
    /// The real window, for design shots.
    var shownWindow: NSWindow? { window }

    /// `singleStep` shows just `startAt` (e.g. "API Key…") without the rest of the setup.
    init(controller: LiveCompanionController, shortcut: GlobalShortcut?, startAt: OnboardingStep = .welcome,
         singleStep: Bool = false, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.shortcut = shortcut
        self.onFinish = onFinish
        self.startAt = startAt
        self.singleStep = singleStep
        super.init()
    }

    public convenience init(controller: LiveCompanionController, shortcut: GlobalShortcut?, onFinish: @escaping () -> Void) {
        self.init(controller: controller, shortcut: shortcut, startAt: .welcome, singleStep: false, onFinish: onFinish)
    }

    public func show() {
        if let window {
            AppDisplay.place(window, fromTop: 110)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let size = CGSize(width: 700, height: 560)
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size),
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
        win.contentView = NSHostingView(rootView: OnboardingView(
            controller: controller,
            shortcut: shortcut,
            startAt: startAt,
            singleStep: singleStep,
            finish: { [weak self] in self?.finish() },
            dismiss: { [weak self] in self?.window?.close() }
        ))
        // On the composer's display, just below it, so its arrows point up at it.
        AppDisplay.place(win, fromTop: 110)
        window = win
        win.sharingType = .readOnly
        win.makeKeyAndOrderFront(nil)
        // The practice tasks live in this window, so the agent must be able to see and act on it.
        PracticeSurfaces.add(win.windowNumber)
        NSApp.activate()
    }

    private func finish() {
        if !singleStep { Self.isCompleted = true }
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

enum OnboardingStep: Int, CaseIterable {
    case welcome, apiKey, permissions, shortcut, voice, practice, finish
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
                 why: "Computah can point things out right on your screen.",
                 check: { c, b in c.renderSnapshot.strokes.count > b.strokes }),
    PracticeTask(id: 1, say: "Label the 2 PM meeting “moved to Friday”",
                 why: "It can leave notes next to what it's talking about.",
                 check: { c, b in c.renderSnapshot.labels.count > b.labels }),
    PracticeTask(id: 2, say: "Save the draft",
                 why: "It finds the right button and clicks it for you.",
                 check: { c, _ in c.practiceLastButtonClicked == "Save Draft" }),
    PracticeTask(id: 3, say: "Add “Ship it Friday” to the notes",
                 why: "It can type into the app you're using.",
                 check: { c, _ in c.practiceDocumentText.localizedCaseInsensitiveContains("ship it friday") })
]

struct OnboardingView: View {
    @ObservedObject var controller: LiveCompanionController
    let shortcut: GlobalShortcut?
    let finish: () -> Void
    var dismiss: () -> Void = {}

    @State private var step: OnboardingStep
    @State private var selectedProvider: ModelProviderKind
    @State private var editingProvider = false
    @State private var taskIndex = 0
    @State private var taskDone = false
    @State private var baseline = PracticeBaseline()
    @State private var tick = 0
    @State private var screenWasMissing = !PermissionKind.screen.isGranted
    @State private var recording = false
    @State private var candidate: LiveShortcut?
    @State private var heldModifiers: NSEvent.ModifierFlags = []
    @State private var tries = 0
    @State private var keyMonitor: Any?
    /// When each permission was asked for, to spot a switch that's on but not taking (a stale entry).
    @State private var askedAt: [PermissionKind: Date] = [:]

    private let poll = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    let singleStep: Bool

    init(controller: LiveCompanionController, shortcut: GlobalShortcut?, startAt: OnboardingStep = .welcome,
         singleStep: Bool = false, finish: @escaping () -> Void, dismiss: @escaping () -> Void = {}) {
        self.controller = controller
        self.shortcut = shortcut
        self.finish = finish
        self.dismiss = dismiss
        self.singleStep = singleStep
        self._step = State(initialValue: startAt)
        let current = controller.preferences.model.provider
        self._selectedProvider = State(initialValue: current == .offlineRehearsal ? .openAIResponses : current)
    }

    var body: some View {
        VStack(spacing: 0) {
            hero
                .frame(height: step == .practice ? 300 : step == .permissions ? 180 : step == .apiKey ? 150 : 280)
                .clipped()
                .overlay(alignment: .topLeading) { closeButton }
            card
        }
        .frame(width: 700, height: 560)
        // The window has no title bar; let the hero reach the very top edge.
        .ignoresSafeArea()
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: step)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: taskDone)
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
                HStack(spacing: 14) {
                    permissionChip(.screen, symbol: "rectangle.dashed")
                    permissionChip(.accessibility, symbol: "cursorarrow.click.2")
                    permissionChip(.microphone, symbol: "mic")
                }
            case .apiKey:
                VStack(spacing: 12) {
                    Image(systemName: isProviderReady ? "checkmark.circle" : selectedProvider == .customCompatible ? "desktopcomputer" : "key.horizontal")
                        .font(.system(size: 32, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                        .accessibilityHidden(true)
                    Text(isProviderReady ? controller.preferences.model.modelID : selectedProvider.shortName)
                        .font(.headline)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 400)
                }
                .foregroundStyle(.white)
            case .shortcut:
                VStack(spacing: 18) {
                    HStack(spacing: 10) {
                        ForEach(Array((candidate ?? LiveShortcut.saved).keycaps.enumerated()), id: \.offset) { _, cap in
                            Keycap(label: cap, lit: isLit(cap))
                        }
                    }
                    if tries > 0 {
                        Label(tries == 1 ? "Composer opened" : "Works every time", systemImage: "checkmark.circle.fill")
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
                        .offset(y: -36)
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

    private func permissionChip(_ kind: PermissionKind, symbol: String) -> some View {
        let granted = kind.isGranted
        return VStack(spacing: 10) {
            Image(systemName: granted ? "checkmark" : symbol)
                .font(.system(size: 26, weight: .regular))
                .contentTransition(.symbolEffect(.replace))
            Text(kind.title).font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(.white)
        .frame(width: 140, height: 112)
        .liveGlass(RoundedRectangle(cornerRadius: 26, style: .continuous),
                   tint: granted ? Color.green.opacity(0.35) : nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kind.title): \(granted ? "allowed" : "not allowed yet")")
        .id(tick)
    }

    /// The three permissions Computah needs, each with what it's for and its live state.
    static let required: [PermissionKind] = [.screen, .accessibility, .microphone]

    private var allGranted: Bool { Self.required.allSatisfy(\.isGranted) }

    private var permissionList: some View {
        VStack(spacing: 8) {
            ForEach(Self.required) { kind in
                PermissionRow(kind: kind, granted: kind.isGranted, asked: askedAt[kind], tick: tick) {
                    askedAt[kind] = Date()
                    kind.request()
                }
            }
        }
        .frame(width: 470)
    }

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
        .buttonStyle(.plain)
        .liveGlass(Circle(), interactive: true)
        .keyboardShortcut(.cancelAction)
        .help("Close")
        .padding(14)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Card

    private var card: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 24, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
                Text(subtitle)
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .foregroundStyle(.primary.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 430)
            }
            .padding(.top, 28)
            .id("\(step)-\(taskIndex)")
            .transition(.opacity.combined(with: .offset(y: 6)))

            Spacer(minLength: 12)
            VStack(spacing: 12) {
                primary
                // Every step's quiet way out sits in the same place, in the same style.
                Group {
                    if let secondary = secondaryTitle {
                        Button(secondary, action: secondaryAction)
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.6))
                    } else {
                        Text(" ").font(.system(size: 13))
                    }
                }
            }
            Spacer(minLength: 12)

            if !singleStep { progressDots.padding(.bottom, 18) } else { Color.clear.frame(height: 24) }
        }
        .frame(maxWidth: .infinity)
    }

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.self) { s in
                Capsule()
                    .fill(s == step ? Color.primary.opacity(0.7) : Color.primary.opacity(0.18))
                    .frame(width: s == step ? 16 : 6, height: 6)
            }
        }
    }

    private var title: String {
        switch step {
        case .welcome: return "Your Mac, one sentence away"
        case .permissions: return allGranted ? "All set" : "Three quick permissions"
        case .apiKey: return isProviderReady ? "Model selected" : "Connect a model"
        case .shortcut: return recording ? "Press your new shortcut" : "Call it from anywhere"
        case .voice: return "Talk instead of type"
        case .practice: return taskDone ? "Nice." : "Say “\(practiceTasks[taskIndex].say)”"
        case .finish: return "You're set"
        }
    }

    private var subtitle: String {
        let keys = LiveShortcut.saved.keycaps.joined(separator: " ")
        switch step {
        case .welcome:
            return "Ask out loud or type. Computah sees your screen and clicks for you. Move your mouse to take over."
        case .permissions:
            if allGranted {
                return screenWasMissing ? "macOS applies Screen Recording after a relaunch. It takes a second." : "Computah can see, act and hear."
            }
            return "Open Settings for screen access and Accessibility. Allow the microphone here."
        case .apiKey:
            if isProviderReady { return "You can change your model anytime in Settings." }
            if selectedProvider == .customCompatible {
                return "Start your local server, then find a vision model."
            }
            return "Use your \(selectedProvider.shortName) account or choose another provider."
        case .shortcut:
            if let candidate, let app = candidate.systemConflict { return "That one is already used for \(app). Try another." }
            if !recording, shortcut?.registrationFailed == true { return "Another app already uses \(keys). Pick a different shortcut." }
            if let candidate, !candidate.isUsable { return "Include ⌘, ⌥ or ⌃ so normal typing never triggers it." }
            return recording ? "Hold the modifiers, then press a key." : "Press \(keys) anywhere to open Computah."
        case .voice:
            return controller.voiceState == .listening
                ? "Listening. Speak naturally. It follows along as you talk."
                : "Computah works best when you just say what you want."
        case .practice:
            return taskDone ? "That's the idea." : practiceTasks[taskIndex].why
        case .finish:
            return "Press \(keys) whenever you need it. Move your mouse or press Esc to take over."
        }
    }

    @ViewBuilder
    private var primary: some View {
        switch step {
        case .welcome:
            prominent("Get started") { step = .apiKey }
        case .permissions:
            VStack(spacing: 14) {
                permissionList
                if allGranted {
                    if screenWasMissing {
                        prominent("Relaunch") { relaunch() }
                    } else {
                        prominent("Continue") { step = .shortcut }
                    }
                }
            }
        case .apiKey:
            VStack(spacing: 10) {
                APIKeyPanel(
                    initialProvider: selectedProvider,
                    initialModelID: controller.preferences.model.provider == selectedProvider ? controller.preferences.model.modelID : nil,
                    initialEndpointURL: controller.preferences.model.provider == selectedProvider ? controller.preferences.model.endpointURL : nil,
                    onProviderChanged: { next in selectedProvider = next; editingProvider = true },
                    onConnected: { editingProvider = false; tick &+= 1 }
                )
                // What happens with your data and money, said plainly before anything is sent.
                Label(providerDisclosure, systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 440)
                    .fixedSize(horizontal: false, vertical: true)
                if isProviderReady {
                    if singleStep {
                        prominent("Done") { finish() }
                    } else {
                        prominent("Continue") { step = .permissions }
                    }
                }
            }
        case .shortcut:
            HStack(spacing: 10) {
                if recording {
                    plain("Cancel") { candidate = nil; stopRecording() }
                } else {
                    plain("Change shortcut") { startRecording() }
                    prominent("Continue") { step = .voice }
                }
            }
        case .voice:
            if controller.voiceState == .listening {
                prominent("Continue") { step = .practice }
            } else {
                prominent("Use voice", symbol: "mic.fill") { controller.toggleVoice() }
            }
        case .practice:
            if taskDone {
                prominent(taskIndex + 1 < practiceTasks.count ? "Next" : "Finish") { nextTask() }
            } else {
                ShimmerText("Waiting for you to ask…", active: !controller.effectiveReduceMotion)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        case .finish:
            prominent("Done") { finish() }
        }
    }

    private func prominent(_ title: String, symbol: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 22)
            .frame(height: 38)
        }
        .buttonStyle(OnboardingPrimaryStyle())
        .keyboardShortcut(.defaultAction)
    }

    private func plain(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13.5, weight: .medium)).padding(.horizontal, 16).frame(height: 34)
        }
        .buttonStyle(OnboardingSecondaryStyle())
    }

    private var isProviderReady: Bool {
        let active = controller.preferences.model
        return !editingProvider && active.provider == selectedProvider && active.allowNetworkTransmission
            && !active.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var providerDisclosure: String {
        guard selectedProvider == .offlineRehearsal else {
            return networkDisclosure + " To send only one app, choose it under Share in Settings."
        }
        return networkDisclosure
    }

    private var networkDisclosure: String {
        switch selectedProvider {
        case .openAIResponses:
            return "OpenAI processes screenshots and, by default, voice. Set a spending limit in Settings."
        case .customCompatible:
            return "Screenshots go to the server you choose. Use a model that supports images and tools. A local server can forward requests to the cloud."
        case .anthropic, .gemini, .openRouter:
            return "Your screenshots go to \(selectedProvider.shortName) to run the model. Voice stays on this Mac by default."
        case .offlineRehearsal:
            return "Offline practice runs locally with zero network requests."
        }
    }

    private var secondaryTitle: String? {
        switch step {
        case .welcome, .finish: return nil
        case .permissions: return nil
        case .apiKey: return singleStep || isProviderReady ? nil : "Later"
        case .shortcut: return nil
        case .voice: return controller.voiceState == .listening ? nil : "Continue without voice"
        case .practice: return taskDone ? nil : "Skip"
        }
    }

    private func secondaryAction() {
        switch step {
        case .apiKey: step = .permissions
        case .voice: step = .practice
        case .practice: nextTask()
        default: break
        }
    }

    // MARK: Behaviour

    private func enter(_ new: OnboardingStep) {
        if new != .permissions { PermissionGuide.shared.dismiss() }
        if new == .practice { startTask(0) }
        if new != .shortcut { stopRecording() }
    }

    private func onPoll() {
        tick &+= 1
        // Moves on by itself the moment the last permission is granted (unless a relaunch is needed).
        if step == .permissions, allGranted, !screenWasMissing {
            PermissionGuide.shared.dismiss()
            step = .shortcut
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

    private func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = Array(CommandLine.arguments.dropFirst())
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

// MARK: - Pieces

/// One permission: what it's for, and Allow, waiting, or a checkmark. If it's been asked for and
/// still isn't taking, it explains the stale-entry fix.
private struct PermissionRow: View {
    let kind: PermissionKind
    let granted: Bool
    let asked: Date?
    let tick: Int
    let allow: () -> Void

    /// Asked a while ago and still not granted: likely switched on for an old copy of the app.
    private var looksStuck: Bool {
        guard !granted, kind != .microphone, let asked else { return false }
        return Date().timeIntervalSince(asked) > 12
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13.5, weight: .semibold))
                Text(looksStuck ? "Already on? Remove Computah Live with −, then add it again with +." : kind.why)
                    .font(.system(size: 12))
                    .foregroundStyle(looksStuck ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Allowed")
            } else if asked != nil && !looksStuck {
                Text("Waiting…").font(.system(size: 12.5)).foregroundStyle(.secondary)
                Button("Open", action: allow).controlSize(.small)
            } else {
                Button(kind.actionTitle, action: allow).controlSize(.regular)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(kind.title). \(kind.why). \(granted ? "Allowed" : "Not allowed yet")")
    }
}

private struct Keycap: View {
    let label: String
    let lit: Bool

    var body: some View {
        Text(label)
            .font(.system(size: label.count > 1 ? 17 : 24, weight: .medium))
            .foregroundStyle(.white)
            .frame(minWidth: 64, minHeight: 64)
            .padding(.horizontal, label.count > 1 ? 18 : 0)
            .liveGlass(RoundedRectangle(cornerRadius: 16, style: .continuous),
                       tint: lit ? LiveVisualTokens.accent.opacity(0.55) : nil)
            .scaleEffect(lit ? 0.94 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: lit)
    }
}

/// A non-interactive composer capsule for the welcome hero.
private struct WelcomeComposerMock: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("Find the cheapest flight to Lisbon").foregroundStyle(.primary)
            Spacer()
            Image(systemName: "mic").font(.system(size: 16, weight: .light))
        }
        .font(.system(size: 15))
        .padding(.horizontal, 20)
        .frame(width: 360, height: 48)
        .liveGlass(Capsule())
    }
}

/// Small, calm practice apps the model works on during onboarding.
private struct PracticeFixture: View {
    @ObservedObject var controller: LiveCompanionController
    let task: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Weekly plan").font(.system(size: 13, weight: .semibold))
                Spacer()
                fixtureButton("Save Draft")
                fixtureButton("Export")
                fixtureButton("Share")
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 8) {
                    meeting("10:00", "Design review")
                    meeting("2 PM", "Launch sync")
                }
                .frame(width: 170)
                TextEditor(text: $controller.practiceDocumentText)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .environment(\.colorScheme, .light)
    }

    private func fixtureButton(_ title: String) -> some View {
        Button(title) { controller.practiceLastButtonClicked = title }
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func meeting(_ time: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
            Text(name).font(.system(size: 13, weight: .medium))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.blue.opacity(0.1)))
    }
}

/// Solid, high-contrast pill that inverts with appearance (white on dark, black on light).
struct OnboardingPrimaryStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            .background(Capsule().fill(scheme == .dark ? Color.white : Color.black))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Quiet glass pill for secondary choices.
private struct OnboardingSecondaryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .liveGlass(Capsule(), interactive: true)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

@MainActor
extension Shots {
    /// Onboarding, the key window and permissions in every state, light and dark. No saved key is read, nothing
    /// reaches the network, and permissions are made up. Each set of windows waits once, together.
    static func setup(in dir: URL) async throws {
        defer {
            PermissionSource.status = PermissionSource.system
        }
        let fakeKey = "sk-preview-00000000000000ab12"

        func app(_ provider: ModelProviderKind? = nil, refused: Bool = false) -> LiveCompanionController {
            let ctrl = controller()
            if let provider {
                ctrl.preferences.model = .defaultConfiguration(for: provider)
                ctrl.preferences.model.allowNetworkTransmission = true
            }
            // The same signal a provider sends when it turns a key down.
            if refused {
                let adapter = OpenAIResponsesWebSocketAdapter()
                ctrl.setModelAdapter(adapter)
                adapter.onAuthRejected?()
            }
            return ctrl
        }
        typealias Outcome = APIKeyValidator.ProviderCheckResult
        /// `answer` nil leaves the check running. It never succeeds, so nothing is saved.
        func setup(_ ctrl: LiveCompanionController, saved: Bool, answer: Outcome? = nil, _ change: (KeySetup) -> Void = { _ in }) -> KeySetup {
            let setup = KeySetup(controller: ctrl, loadKey: { _ in saved ? fakeKey : nil }) { _, _, _, _ in
                if let answer { return answer }
                try? await Task.sleep(for: .seconds(60))
                return Outcome(result: .unreachable(""))
            }
            change(setup)
            return setup
        }
        func noKeySetup(_ ctrl: LiveCompanionController) -> KeySetup { KeySetup(controller: ctrl, loadKey: { _ in nil }) }
        func typeAndSubmit(_ s: KeySetup) { s.entry = fakeKey; s.submit() }

        func shoot(_ named: [(name: String, window: NSWindow)]) async throws {
            let (chosen, rest) = (named.filter { wanted($0.name) }, named.filter { !wanted($0.name) })
            rest.forEach { $0.window.orderOut(nil) }
            guard !chosen.isEmpty else { return }
            try await Task.sleep(for: .milliseconds(1500))
            try await grab(chosen, in: dir)
        }
        func show(_ window: NSWindow, light: Bool) -> NSWindow {
            window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            SetupWindow.present(window, hidden: true)
            return window
        }
        func plain(_ view: some View, _ size: CGSize) -> NSWindow {
            let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: view)
            return win
        }
        func grant(_ kinds: Set<PermissionKind>) {
            PermissionSource.status = { kinds.contains($0) ? .granted : $0.usesGuide ? .off : .unasked }
        }

        let local = Outcome(result: .connected, discoveredModels: ["qwen2.5vl:7b", "llama3.2-vision"])
        let states: [(String, () -> (LiveCompanionController, KeySetup))] = [
            ("empty", { let c = app(); return (c, setup(c, saved: false)) }),
            ("saved", { let c = app(); return (c, setup(c, saved: true)) }),
            ("checking", { let c = app(); return (c, setup(c, saved: false, typeAndSubmit)) }),
            ("error", { let c = app(); return (c, setup(c, saved: false, answer: Outcome(result: .rejected), typeAndSubmit)) }),
            ("connected", { let c = app(.openAIResponses); return (c, setup(c, saved: true)) }),
            ("replace", { let c = app(.openAIResponses); return (c, setup(c, saved: true) { $0.startReplacing() }) }),
            ("refused", { let c = app(.openAIResponses, refused: true); return (c, setup(c, saved: true)) }),
            ("anthropic", { let c = app(); return (c, setup(c, saved: false) { $0.choose(.anthropic) }) }),
            ("nomodel", { let c = app(); return (c, setup(c, saved: false, answer: Outcome(result: .noModelAccess), typeAndSubmit)) }),
            ("local", { let c = app(); return (c, setup(c, saved: false) { $0.choose(.customCompatible) }) }),
            ("localfound", { let c = app(); return (c, setup(c, saved: false, answer: local) { $0.choose(.customCompatible); $0.submit() }) }),
        ]
        for light in [false, true] {
            let look = light ? "light" : "dark"
            // The step and the small window for each key state.
            grant([])
            var windows: [(String, NSWindow)] = [], keep: [KeyWindowController] = []
            for (name, make) in states {
                let (c, s) = make()
                windows.append(("onboarding_key_\(name)_\(look)", show(plain(
                    OnboardingView(controller: c, shortcut: nil, startAt: .apiKey, setup: s, finish: {}), OnboardingView.size), light: light)))
                let (c2, s2) = make()
                let key = KeyWindowController(controller: c2, setup: s2) {}
                key.show(hidden: true)
                keep.append(key)
                if let win = key.window { windows.append(("key_\(name)_\(look)", show(win, light: light))) }
            }
            for step in OnboardingStep.allCases where step != .apiKey {
                let c = app()
                windows.append(("onboarding_\(step.rawValue)_\(step)_\(look)", show(plain(
                    OnboardingView(controller: c, shortcut: nil, startAt: step, setup: noKeySetup(c), finish: {}), OnboardingView.size), light: light)))
            }
            // The app's own window, with its hidden title bar.
            let real = OnboardingWindowController(controller: app(), shortcut: nil, loadKey: { _ in nil }) {}
            real.show(hidden: true)
            if let win = real.shownWindow { windows.append(("onboarding_window_\(look)", show(win, light: light))) }
            // Moments inside a step.
            let listening = app(), practised = app()
            listening.voiceState = .listening
            practised.overlayEngine.upsertStroke(id: "ring", kind: .circle, pointsCG: [.zero, CGPoint(x: 9, y: 9)],
                                                 style: InkStyle(colorHex: "#FFD60A", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            practised.stepRenderClock()
            for (name, ctrl, step) in [("recording", app(), .shortcut), ("listening", listening, .voice),
                                       ("practised", practised, .practice)] as [(String, LiveCompanionController, OnboardingStep)] {
                windows.append(("onboarding_\(name)_\(look)", show(plain(
                    OnboardingView(controller: ctrl, shortcut: nil, startAt: step, setup: noKeySetup(ctrl), recording: name == "recording", finish: {}),
                    OnboardingView.size), light: light)))
            }
            try await shoot(windows)
            keep.removeAll()

            // Permissions: none, some, all.
            for (name, kinds) in [("none", []), ("some", [.screen]), ("all", Set(PermissionKind.allCases)),
                                  ("relaunch", Set(PermissionKind.allCases))] as [(String, Set<PermissionKind>)] {
                // Screen access that arrives while the window is open needs a relaunch.
                grant(name == "relaunch" ? [] : kinds)
                let standalone = PermissionsWindowController()
                standalone.show(hidden: true)
                let permCtrl = app()
                var windows = [("onboarding_permissions_\(name)_\(look)", show(plain(
                    OnboardingView(controller: permCtrl, shortcut: nil, startAt: .permissions, setup: noKeySetup(permCtrl), finish: {}), OnboardingView.size), light: light))]
                if let win = standalone.window { windows.append(("permissions_\(name)_\(look)", show(win, light: light))) }
                if name == "relaunch" {
                    try await Task.sleep(for: .milliseconds(100))
                    grant(kinds)
                }
                if name == "none" {
                    let asked: [PermissionKind: Date] = [.screen: Date(timeIntervalSinceNow: -60), .accessibility: Date(), .microphone: Date()]
                    windows.append(("permissions_asked_\(look)", show(plain(
                        SetupGroup { PermissionRows(kinds: [.screen, .accessibility, .microphone], leads: true, askedAt: asked) }
                            .padding(20).frame(width: 440, height: 240).background(Color(nsColor: .windowBackgroundColor)),
                        CGSize(width: 440, height: 240)), light: light)))
                }
                try await shoot(windows)
            }
            // The guide beside System Settings, on each side of it.
            grant([])
            let bundle = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLANKER_SHOT_APP"] ?? "/Applications/Clanker.app")
            let guide = VStack(spacing: 24) {
                ForEach([PermissionGuide.Side.right, .left, .below], id: \.self) { side in
                    PermissionGuideView(kind: .accessibility, side: side, app: bundle)
                }
            }
            .padding(30)
            .background(backdrop(light: light))
            try await shoot([("guide_\(look)", show(plain(guide, CGSize(width: 356, height: 582)), light: light))])
        }
    }
}

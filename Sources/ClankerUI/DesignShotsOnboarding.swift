import AppKit
import ClankerCore
import SwiftUI

@MainActor
extension LiveDesignShots {
    /// Onboarding, the key window and permissions in every state, light and dark. No saved key is read, nothing
    /// reaches the network, and permissions are made up. Each set of windows waits once, together.
    public static func generateOnboardingShots(in dir: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            KeySource.load = { APIKeyStore.load(for: $0) }
            PermissionSource.status = PermissionSource.system
        }
        let fakeKey = "sk-preview-00000000000000ab12"
        var urls: [URL] = []

        func controller(_ provider: ModelProviderKind? = nil, refused: Bool = false) -> LiveCompanionController {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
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
            KeySource.load = { _ in saved ? fakeKey : nil }
            let setup = KeySetup(controller: ctrl) { _, _, _, _ in
                if let answer { return answer }
                try? await Task.sleep(for: .seconds(60))
                return Outcome(result: .unreachable(""))
            }
            change(setup)
            return setup
        }
        func typeAndSubmit(_ s: KeySetup) { s.entry = fakeKey; s.submit() }

        func shoot(_ named: [(String, NSWindow)]) async throws {
            try await Task.sleep(for: .milliseconds(1500))
            defer { named.forEach { $0.1.orderOut(nil) } }
            var left = named.map { (dir.appendingPathComponent($0.0 + ".png"), $0.1) }
            for (url, window) in left {
                try? FileManager.default.removeItem(at: url)
                urls.append(url)
                for child in window.childWindows ?? [] { window.removeChildWindow(child); child.orderOut(nil) }
            }
            // A capture sometimes comes back empty; go again for those, and never report a shot that isn't there.
            for _ in 0..<3 where !left.isEmpty {
                for start in stride(from: 0, to: left.count, by: 4) {
                    let running = try left[start..<min(start + 4, left.count)].map { url, window in
                        try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"),
                                        arguments: ["-x", "-o", "-l\(window.windowNumber)", url.path])
                    }
                    running.forEach { $0.waitUntilExit() }
                }
                left.removeAll { FileManager.default.fileExists(atPath: $0.0.path) }
            }
            if let missing = left.first {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: missing.0.path])
            }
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
            ("empty", { let c = controller(); return (c, setup(c, saved: false)) }),
            ("saved", { let c = controller(); return (c, setup(c, saved: true)) }),
            ("checking", { let c = controller(); return (c, setup(c, saved: false, typeAndSubmit)) }),
            ("error", { let c = controller(); return (c, setup(c, saved: false, answer: Outcome(result: .rejected), typeAndSubmit)) }),
            ("connected", { let c = controller(.openAIResponses); return (c, setup(c, saved: true)) }),
            ("replace", { let c = controller(.openAIResponses); return (c, setup(c, saved: true) { $0.startReplacing() }) }),
            ("refused", { let c = controller(.openAIResponses, refused: true); return (c, setup(c, saved: true)) }),
            ("anthropic", { let c = controller(); return (c, setup(c, saved: false) { $0.choose(.anthropic) }) }),
            ("nomodel", { let c = controller(); return (c, setup(c, saved: false, answer: Outcome(result: .noModelAccess), typeAndSubmit)) }),
            ("local", { let c = controller(); return (c, setup(c, saved: false) { $0.choose(.customCompatible) }) }),
            ("localfound", { let c = controller(); return (c, setup(c, saved: false, answer: local) { $0.choose(.customCompatible); $0.submit() }) }),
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
                KeySource.load = { _ in nil }
                windows.append(("onboarding_\(step.rawValue)_\(step)_\(look)", show(plain(
                    OnboardingView(controller: controller(), shortcut: nil, startAt: step, finish: {}), OnboardingView.size), light: light)))
            }
            // The app's own window, with its hidden title bar.
            let real = OnboardingWindowController(controller: controller(), shortcut: nil) {}
            real.show(hidden: true)
            if let win = real.shownWindow { windows.append(("onboarding_window_\(look)", show(win, light: light))) }
            // Moments inside a step.
            let listening = controller(), practised = controller()
            listening.voiceState = .listening
            practised.overlayEngine.upsertStroke(id: "ring", kind: .circle, pointsCG: [.zero, CGPoint(x: 9, y: 9)],
                                                 style: InkStyle(colorHex: "#FFD60A", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            practised.stepRenderClock()
            for (name, ctrl, step) in [("recording", controller(), .shortcut), ("listening", listening, .voice),
                                       ("practised", practised, .practice)] as [(String, LiveCompanionController, OnboardingStep)] {
                windows.append(("onboarding_\(name)_\(look)", show(plain(
                    OnboardingView(controller: ctrl, shortcut: nil, startAt: step, recording: name == "recording", finish: {}),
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
                var windows = [("onboarding_permissions_\(name)_\(look)", show(plain(
                    OnboardingView(controller: controller(), shortcut: nil, startAt: .permissions, finish: {}), OnboardingView.size), light: light))]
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
            let app = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLANKER_SHOT_APP"] ?? "/Applications/Clanker.app")
            let guide = VStack(spacing: 24) {
                ForEach([PermissionGuide.Side.right, .left, .below], id: \.self) { side in
                    PermissionGuideView(kind: .accessibility, side: side, app: app)
                }
            }
            .padding(30)
            .background(light ? lightWallpaper : wallpaper)
            try await shoot([("guide_\(look)", show(plain(guide, CGSize(width: 356, height: 582)), light: light))])
        }
        return urls
    }
}

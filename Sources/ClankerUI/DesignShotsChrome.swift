import AppKit
import ClankerCore
import SwiftUI

@MainActor
extension LiveDesignShots {
    static func generateChromeShots(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        // The real onboarding window (title bar hidden, hero to the top edge).
        do {
            KeySource.load = { nil }
            let onboarding = OnboardingWindowController(controller: LiveCompanionController(deltaIntervalMS: 0), shortcut: nil) {}
            onboarding.show(hidden: true)
            try await Task.sleep(for: .milliseconds(1200))
            if let win = onboarding.shownWindow {
                let url = dir.appendingPathComponent("onboarding_window.png")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-l\(win.windowNumber)", url.path]
                try p.run(); p.waitUntilExit()
                urls.append(url)
                win.delegate = nil
                win.orderOut(nil)
            }
            KeySource.load = { APIKeyStore.load() }
        }
        // Confirmation prompt over a post button: waiting (30%, 75%), approved, cancelled.
        do {
            let cases: [(String, Double, Bool?, String)] = [("waiting", 0.9, nil, "Post"), ("almost", 2.25, nil, "Send email"),
                                                           ("long summary", 0.9, nil, "Click Share & Send to send the report externally?"),
                                                           ("approved (Tab)", 1.2, true, "Tab to post")]
            var frames: [(String, OverlayRenderSnapshot)] = []
            for c in cases {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                ctrl.overlayEngine.presentConfirm(id: "post", anchorCG: CGPoint(x: 150, y: 110), text: c.3,
                                                  durationMS: 3000, nowSec: t0)
                if let approve = c.2 { ctrl.overlayEngine.resolveConfirm(approved: approve, nowSec: t0 + c.1 - 0.26) }
                ctrl.stepRenderClock(nowSec: t0 + c.1)
                frames.append((c.0, ctrl.renderSnapshot))
            }
            let row = HStack(spacing: 0) {
                ForEach(Array(frames.enumerated()), id: \.offset) { _, f in
                    ZStack(alignment: .topLeading) {
                        Color(white: 0.96)
                        Text("Post").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 64, height: 30).background(Capsule().fill(Color(red: 0.11, green: 0.56, blue: 0.95)))
                            .position(x: 150, y: 110)
                        OverlayCanvasView(snapshot: f.1)
                        Text(f.0).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).padding(6)
                    }
                    .frame(width: 300, height: 160).clipped()
                }
            }
            let url = dir.appendingPathComponent("confirm.png")
            try LiveSnapshotRenderer.renderPNG(row, size: CGSize(width: 1200, height: 160), to: url)
            urls.append(url)
        }
        // Hover close on the open capsule and on the docked pill.
        do {
            let open = LiveCompanionController(deltaIntervalMS: 0)
            let docked = LiveCompanionController(deltaIntervalMS: 0)
            docked.isSessionRunning = true
            docked.taskLabel = "Opening the export sheet"
            let hovered = ComposerFlight()
            hovered.hovering = true
            let row = HStack(spacing: 0) {
                ZStack(alignment: .top) { wallpaper; ComposerDockView(controller: open, flight: hovered, onHide: {}).padding(.top, 20) }
                    .frame(width: 460, height: 150)
                ZStack(alignment: .top) { wallpaper; ComposerDockView(controller: docked, flight: hovered, onHide: {}).padding(.top, 20) }
                    .frame(width: 460, height: 150)
            }
            let url = dir.appendingPathComponent("hover_close.png")
            try await capture(row, size: CGSize(width: 920, height: 150), to: url)
            urls.append(url)
        }
        // Settings popover content, dark and light.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            // Show the wake word options without opening the microphone.
            ctrl.wakeWordEngine.permissionProblem = { "Needs Mic & Speech permission" }
            ctrl.preferences.wakeWordEnabled = true
            let pair = HStack(spacing: 20) {
                SettingsPopover(controller: ctrl).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .environment(\.colorScheme, .dark)
                SettingsPopover(controller: ctrl).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .environment(\.colorScheme, .light)
            }
            .padding(20)
            .background(wallpaper)
            let url = dir.appendingPathComponent("settings.png")
            try await capture(pair, size: CGSize(width: 780, height: 400), to: url)
            urls.append(url)

            ctrl.learnedRoutes = [
                LearnedRoute(app: "TextEdit", request: "Change the text to all capital letters", steps: ["key cmd+a", "click “Edit”", "click “Make Upper Case”"], replies: 3),
                LearnedRoute(app: "Finder", request: "Rename the file to …", steps: ["click", "key return", "type … with submit"], replies: 4),
            ]
            let learned = HStack(alignment: .top, spacing: 20) {
                ForEach([ColorScheme.dark, .light], id: \.self) { scheme in
                    SettingsPopover(controller: ctrl).learnedSection(expanded: true).font(.system(size: 13)).padding(16).frame(width: 340)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .environment(\.colorScheme, scheme)
                }
            }
            .padding(20)
            .background(wallpaper)
            let learnedURL = dir.appendingPathComponent("settings_learned.png")
            try await capture(learned, size: CGSize(width: 780, height: 260), to: learnedURL)
            urls.append(learnedURL)
        }
        // The cursor leaving the orb (it rests there as the orb's mark between tasks).
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.taskLabel = "Opening the export sheet"
            CursorHome.shared.isHome = true
            let frames = try await captureTransition(scene(ctrl, editing: false, top: 20), size: CGSize(width: 420, height: 170),
                                                     delays: [0.0, 0.05, 0.1, 0.16, 0.24, 0.5], to: dir, name: "mark_leave") {
                CursorHome.shared.isHome = false
            }
            urls.append(contentsOf: frames)
            CursorHome.shared.isHome = true
        }
        // App icon: a light glass tile holding the orb with the cursor resting inside (1024 px, transparent corners).
        do {
            CursorHome.shared.isHome = true
            let url = dir.appendingPathComponent("app_icon_1024.png")
            try await captureTransparent(AppIconArt(), size: CGSize(width: 512, height: 512), to: url)
            urls.append(url)
            // Layers for the Icon Composer icon (Resources/AppIcon.icon): the orb and the pointer, 1024 px each.
            try await captureTransparent(LuminousVoiceOrbView(voiceLevel: 0.3, isListening: false, phase: 0.8, size: 500,
                                                              animated: false, bare: true).frame(width: 512, height: 512),
                                         size: CGSize(width: 512, height: 512), to: dir.appendingPathComponent("icon_layer_orb.png"))
            try await captureTransparent(Canvas { ctx, size in
                let k: CGFloat = 13
                let off = AgentCursorRenderer.bodyCentreOffset
                ctx.translateBy(x: size.width / 2 - off.width * k, y: size.height / 2 - off.height * k)
                ctx.scaleBy(x: k, y: k)
                AgentCursorRenderer.draw(in: &ctx, at: .zero, state: CursorState(positionCG: .zero, visible: true), time: 0.6)
            }.frame(width: 512, height: 512), size: CGSize(width: 512, height: 512), to: dir.appendingPathComponent("icon_layer_pointer.png"))
            for (name, running) in [("app_icon_out_1024.png", false), ("app_icon_stop_1024.png", true)] {
                let url = dir.appendingPathComponent(name)
                try await captureTransparent(EmptyDockIconArt(running: running), size: CGSize(width: 512, height: 512), to: url)
                urls.append(url)
            }
        }
        for light in [false, true] {
            try await shot(into: &urls, dir, light ? "listening_light.png" : "listening.png", size: CGSize(width: 316, height: 208), top: 24, light: light) { c in
                c.isCompactVoiceMode = true
                c.voiceState = .listening
                c.voiceLevel = 0.5
            }
        }
        return urls
    }
}

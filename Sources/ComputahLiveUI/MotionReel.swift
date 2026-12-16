import AppKit
import ComputahLiveCore
import SwiftUI

/// Design tool: plays a scripted moment through a real composer window and records it as a movie, so
/// motion can be judged instead of guessed from stills.
@MainActor
public enum MotionReel {
    public static let names = ["pill", "typing", "expand"]

    /// Where recordings play: the Dell, else any external display, never the laptop's own screen unless
    /// it's the only one, so a recording never takes over the screen someone is working on.
    static var stage: NSScreen {
        NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains("DELL") }
            ?? NSScreen.screens.first { !$0.localizedName.localizedCaseInsensitiveContains("Built-in") }
            ?? NSScreen.screens[0]
    }

    public static func record(_ name: String, light: Bool, to url: URL) async throws {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let expand = name == "expand", typing = name == "typing" || expand
        let screen = stage.visibleFrame
        // The composer opens up into the editor in place, so that reel needs room below the bar.
        let size = expand ? CGSize(width: 760, height: 560) : CGSize(width: 480, height: typing ? 260 : 190)
        let script = expand ? expandScript(ctrl) : typing ? typingScript(ctrl) : pillScript(ctrl)
        let duration = (script.last?.0 ?? 0) + 1.2
        for (at, step) in script where at < 0 { step() }

        let view = ZStack(alignment: .top) {
            if light { LiveDesignShots.lightWallpaper } else { LiveDesignShots.wallpaper }
            ComposerDockView(controller: ctrl, initialEditing: typing).padding(.top, 34)
        }
        .environment(\.colorScheme, light ? .light : .dark)
        .frame(width: size.width, height: size.height)

        // Recording is by screen region, so the window floats above everything, somewhere other
        // capture runs (design shots, other recorders) are unlikely to be.
        let origin = expand ? CGPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 30)
            : CGPoint(x: .random(in: screen.minX + 20...screen.maxX - size.width - 20),
                      y: .random(in: screen.minY + 20...screen.maxY - size.height - 20))
        let window = NSWindow(contentRect: CGRect(origin: origin, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .screenSaver
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1200))

        let screenH = NSScreen.screens[0].frame.height
        let f = window.frame
        let rect = "\(Int(f.minX)),\(Int(screenH - f.maxY)),\(Int(f.width)),\(Int(f.height))"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let rec = Process()
        rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        rec.arguments = ["-x", "-v", "-V", String(Int(duration.rounded(.up)) + 1), "-R", rect, url.path]
        try rec.run()
        try await Task.sleep(for: .milliseconds(700))

        let voice = Task { @MainActor in
            // A believable mic: syllable-rate energy while speaking, a low hum otherwise.
            var t = 0.0
            while !Task.isCancelled {
                t += 1.0 / 30
                let talking = ctrl.isUserSpeaking
                let syllable = max(0, sin(t * 2 * .pi * 3.4)) * (0.6 + 0.4 * sin(t * 1.7))
                ctrl.voiceLevel = Float(talking ? 0.25 + 0.6 * syllable : 0.06 + 0.03 * sin(t * 2))
                ctrl.voiceBands = (0..<8).map { i in
                    Float(talking ? max(0, syllable * (0.5 + 0.5 * sin(t * 5 + Double(i) * 1.3))) : 0.04)
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        let start = Date()
        for (at, step) in script where at >= 0 {
            let wait = at - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
            step()
        }
        rec.waitUntilExit()
        voice.cancel()
        window.orderOut(nil)
    }

    /// A long request pasted into the bar: the bar grows into the expanded editor, then collapses back.
    static func expandScript(_ c: LiveCompanionController) -> [(Double, () -> Void)] {
        let pasted = """
        # Launch plan for Friday
        Pull the **final numbers** from the Q4 deck in Keynote and turn them into a short summary.
        - Check the totals in Numbers
        - Draft the note in Notes and link the release brief
        - Send it to the team before noon
        """
        return [
            (0.6, { c.promptText = "Plan Friday's launch" }),
            (1.6, { c.promptText = "Plan Friday's launch\n" + pasted }),
            (4.8, { NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: false) }),
            (6.4, {}),
        ]
    }

    /// Typing a request at a steady pace: a couple of words in, the field widens; a longer one wraps.
    static func typingScript(_ c: LiveCompanionController) -> [(Double, () -> Void)] {
        let request = "Rename the Q4 deck and email it to Sarah with a short note about the final totals"
        var s: [(Double, () -> Void)] = []
        for i in 1...request.count {
            let text = String(request.prefix(i))
            s.append((0.8 + Double(i) * 0.075, { c.promptText = text }))
        }
        s.append((0.8 + Double(request.count) * 0.075 + 1.2, { c.promptText = "" }))
        s.append((s.last!.0 + 1.4, {}))
        return s
    }

    /// Listening; a sentence arriving the way recognition really delivers it (uneven bursts of one to
    /// three words, one revision); the hand-off to a task; three steps; muting mid-task to talk to
    /// someone; unmuting; done; back to listening.
    static func pillScript(_ c: LiveCompanionController) -> [(Double, () -> Void)] {
        var s: [(Double, () -> Void)] = [
            (-1, { c.isCompactVoiceMode = true; c.voiceState = .listening }),
            (1.4, { c.isUserSpeaking = true }),
        ]
        let bursts: [(Double, String)] = [
            (1.7, "hey"), (1.95, "hey can you"), (2.5, "hey can you open"), (2.7, "hey can you open Safari"),
            (3.3, "hey can you open Safari and check the"), (3.55, "hey can you open Safari and check the Figma"),
            (4.3, "hey can you open Safari and check the Figma file then"),
            (4.6, "hey can you open Safari and check the Figma file then put a summary"),
            (5.2, "hey can you open Safari and check the Figma file then put a summary in Notes"),
        ]
        for (t, p) in bursts { s.append((t, { c.liveTranscript = p })) }
        s += [
            (5.8, { c.isUserSpeaking = false }),
            (6.3, { c.liveTranscript = ""; c.isSessionRunning = true; c.taskLabel = "Ready" }),
            (7.2, { c.taskLabel = "Project progress" }),
            (8.6, { c.toggleMicMute() }),
            (10.0, { c.taskLabel = "Opening Linear" }),
            (11.2, { c.toggleMicMute() }),
            (12.4, { c.taskLabel = "Reading the board" }),
            (13.8, { c.isSessionRunning = false; c.taskLabel = "Done" }),
            (16.4, {}),
        ]
        return s
    }
}

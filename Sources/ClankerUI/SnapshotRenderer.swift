import AppKit
import ClankerCore
import SwiftUI

extension EnvironmentValues {
    @Entry var renderingSnapshotPNG = false
}

/// Renders native SwiftUI/AppKit views at 2x Retina scale to PNG files on disk
/// so visual quality, glass materials, orb lighting, ink tapering, cursor hotspot,
/// and Action review cards can be inspected visually.
@MainActor
public enum LiveSnapshotRenderer {
    @discardableResult
    public static func renderPNG<V: View>(
        _ view: V,
        size: CGSize,
        scale: CGFloat = 2.0,
        to url: URL
    ) throws -> URL {
        let renderer = ImageRenderer(content: view
            .environment(\.renderingSnapshotPNG, true)
            .frame(width: size.width, height: size.height))
        renderer.scale = scale
        guard let cgImage = renderer.cgImage else {
            throw NSError(domain: "LiveSnapshotRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to rasterize SwiftUI view"])
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "LiveSnapshotRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pngData.write(to: url, options: .atomic)
        return url
    }
}

// MARK: - Real Liquid Glass captures

/// `ImageRenderer` cannot draw system Liquid Glass, so these shots host each composer state
/// in a real on-screen window and capture it with `screencapture -l`.
@MainActor
public enum LiveDesignShots {
    /// A deep teal wallpaper so the glass has something to refract.
    public static let wallpaper = LinearGradient(
        stops: [
            .init(color: Color(red: 0.02, green: 0.09, blue: 0.11), location: 0),
            .init(color: Color(red: 0.04, green: 0.20, blue: 0.22), location: 0.4),
            .init(color: Color(red: 0.10, green: 0.34, blue: 0.34), location: 0.7),
            .init(color: Color(red: 0.55, green: 0.76, blue: 0.68), location: 1)
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    /// On a display (capture needs that) but under the desktop picture, so shots never show on the person's screen.
    static let hiddenOrigin = CGPoint(x: 120, y: 160)
    static let hiddenLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)

    /// Only shots whose name contains this, when set (CLANKER_SHOT_ONLY=voice_), so one state is checked in seconds.
    private static let only = ProcessInfo.processInfo.environment["CLANKER_SHOT_ONLY"]
    private static func wanted(_ name: String) -> Bool { only.map(name.contains) ?? true }

    public static func capture<V: View>(_ view: V, size: CGSize, to url: URL) async throws {
        guard wanted(url.lastPathComponent) else { return }
        let window = NSWindow(
            contentRect: CGRect(origin: hiddenOrigin, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.hasShadow = false
        window.level = hiddenLevel
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1200))
        // The system's input-source bubble beside a caret rides along as a child window; it is not ours to shoot.
        for child in window.childWindows ?? [] {
            window.removeChildWindow(child)
            child.orderOut(nil)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path]
        try process.run()
        process.waitUntilExit()
        window.orderOut(nil)
    }

    /// A bright daylight wallpaper to check that glass content flips to dark text.
    public static let lightWallpaper = LinearGradient(
        colors: [Color(red: 0.62, green: 0.85, blue: 0.98), Color(red: 0.98, green: 0.80, blue: 0.40)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// Captures a real window at several moments after `change` runs, to see a transition in motion.
    public static func captureTransition<V: View>(_ view: V, size: CGSize, delays: [Double], to dir: URL, name: String,
                                                  change: @escaping () -> Void) async throws -> [URL] {
        guard wanted(name) else { return [] }
        let window = NSWindow(contentRect: CGRect(origin: hiddenOrigin, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = hiddenLevel
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1200))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let start = Date()
        change()
        var urls: [URL] = []
        var processes: [Process] = []
        for (i, d) in delays.enumerated() {
            let wait = d - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
            let url = dir.appendingPathComponent("\(name)_\(i).png")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path]
            try p.run()
            processes.append(p)
            urls.append(url)
        }
        for p in processes { p.waitUntilExit() }
        window.orderOut(nil)
        return urls
    }

    /// Like `capture`, but the window is transparent so the PNG keeps its alpha (for icons).
    public static func captureTransparent<V: View>(_ view: V, size: CGSize, to url: URL) async throws {
        let window = NSWindow(contentRect: CGRect(origin: hiddenOrigin, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = hiddenLevel
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1500))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path]
        try process.run()
        process.waitUntilExit()
        window.orderOut(nil)
    }

    /// A real wallpaper to judge glass against (CLANKER_SHOT_BACKDROP=/path/to/image), instead of the flat gradients.
    static let backdrop = ProcessInfo.processInfo.environment["CLANKER_SHOT_BACKDROP"].flatMap(NSImage.init(contentsOfFile:))

    static func scene(_ ctrl: LiveCompanionController, editing: Bool, top: CGFloat, light: Bool = false) -> some View {
        ZStack(alignment: .top) {
            if let backdrop { Image(nsImage: backdrop).resizable().scaledToFill() } else if light { lightWallpaper } else { wallpaper }
            ComposerDockView(controller: ctrl, initialEditing: editing).padding(.top, top)
        }
        .environment(\.colorScheme, light ? .light : .dark)
    }

    static func shot(into urls: inout [URL], _ dir: URL, _ name: String, size: CGSize, top: CGFloat, editing: Bool = false,
                     light: Bool = false, _ configure: (LiveCompanionController) -> Void) async throws {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        configure(ctrl)
        let url = dir.appendingPathComponent(name)
        try await capture(scene(ctrl, editing: editing, top: top, light: light), size: size, to: url)
        urls.append(url)
    }

    public static func generate(in dir: URL) async throws -> [URL] {
        var urls = try await generateComposerShots(in: dir)
        urls += try await generateLabelShots(in: dir)
        urls += try await generateCursorShots(in: dir)
        KeySource.load = { _ in nil }
        defer { KeySource.load = { APIKeyStore.load(for: $0) } }
        urls += try await generateOnboardingShots(in: dir)
        urls += try await generateSetupShots(in: dir)
        urls += try await generateChromeShots(in: dir)
        urls += try await generatePillStates(in: dir)
        urls += try await generateExpandedComposer(in: dir)
        return urls
    }

    /// The expanded editor empty, holding long Markdown with apps named with and without `@`, and with the
    /// app list open, on dark and light.
    public static func generateExpandedComposer(in dir: URL) async throws -> [URL] {
        let long = """
        # Launch plan for Friday

        Pull the **final numbers** from the Q4 deck in Keynote and turn them into a *short* summary in Safari.

        ## Steps
        - Open @Keynote and export slides 3–7 as PNGs
        - Check the totals with `=SUM(B2:B40)` in @Numbers
        - Draft the note in @Notes, link the [release brief](https://example.com/brief)
        1. Send it to the team before *noon*
        2. Then block an hour for questions
        """
        let states: [(String, String)] = [("empty", ""), ("markdown", long), ("mention", "Grab the chart from @Numbers, check it in Safari, then drop it into @Ke")]
        let size = CGSize(width: 760, height: 540)
        var urls: [URL] = []
        for light in [false, true] {
            for (name, text) in states {
                let view = ZStack {
                    if light { lightWallpaper } else { wallpaper }
                    ExpandedComposerView(text: .constant(text), onSend: {}, onCollapse: {})
                }
                .environment(\.colorScheme, light ? .light : .dark)
                let url = dir.appendingPathComponent("editor_\(name)_\(light ? "light" : "dark").png")
                try await capture(view, size: size, to: url)
                urls.append(url)
            }
        }
        return urls
    }

    /// The voice pill in each state it moves through, on dark and light.
    public static func generatePillStates(in dir: URL) async throws -> [URL] {
        let states: [(String, (LiveCompanionController) -> Void)] = [
            ("listening", { c in c.voiceLevel = 0.12 }),
            ("speaking", { c in
                c.isUserSpeaking = true
                c.voiceLevel = 0.6
                c.voiceBands = [0.3, 0.6, 0.9, 0.7, 0.5, 0.8, 0.4, 0.2]
                c.liveTranscript = "can you open Safari and check the Figma file"
            }),
            ("thinking", { c in c.isSessionRunning = true }),
            ("working", { c in c.isSessionRunning = true; c.taskLabel = "Project progress" }),
            ("longtitle", { c in c.isSessionRunning = true; c.taskLabel = "Comparing flight prices across three airline websites for next Tuesday" }),
        ]
        var urls: [URL] = []
        for light in [false, true] {
            for (name, configure) in states {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                ctrl.isCompactVoiceMode = true
                ctrl.voiceState = .listening
                configure(ctrl)
                let url = dir.appendingPathComponent("pill_\(name)_\(light ? "light" : "dark").png")
                try await capture(scene(ctrl, editing: false, top: 24, light: light), size: CGSize(width: 360, height: 150), to: url)
                urls.append(url)
            }
        }
        return urls
    }
}

/// The app icon artwork at 512 pt (rendered at 2x): Apple's icon grid keeps a 50 pt margin, so the
/// tile is 412 pt with continuous corners.
struct AppIconArt: View {
    var body: some View {
        let orb = EmptyDockIconArt.orbDiameter
        ZStack {
            AppIconTile()
            LuminousVoiceOrbView(voiceLevel: 0.3, isListening: false, phase: 0.8, size: orb, animated: false, bare: true)
                .shadow(color: Color(red: 0.02, green: 0.18, blue: 0.55).opacity(0.40), radius: 20, y: 14)
                .offset(y: -8)
            // The pointer resting on the orb, the same mark as in the app, sized up for the icon.
            Canvas { ctx, size in
                let k = orb / 58 * 0.82
                let off = AgentCursorRenderer.bodyCentreOffset
                ctx.translateBy(x: size.width / 2 - off.width * k, y: size.height / 2 - 8 - off.height * k)
                ctx.scaleBy(x: k, y: k)
                AgentCursorRenderer.draw(in: &ctx, at: .zero, state: CursorState(positionCG: .zero, visible: true), time: 0.6)
            }
            .frame(width: 512, height: 512)
        }
        .frame(width: 512, height: 512)
        .environment(\.colorScheme, .light)
    }
}

/// The cursor engine's real state partway through a 900 pt flight, optionally moved to `place`.
func cursorFlightState(at fraction: Double, place: CGPoint?) -> CursorState {
    let engine = CursorMotionEngine(initialPositionCG: .zero)
    let t0 = 100.0
    let duration = engine.moveTo(CGPoint(x: 900, y: 0), preset: .balanced, nowSec: t0)
    var t = t0
    var state = engine.tick(nowSec: t).cursor
    while t < t0 + duration * fraction { t += 1.0 / 120; state = engine.tick(nowSec: t).cursor }
    guard let place else { return state }
    let d = CGPoint(x: place.x - state.positionCG.x, y: place.y - state.positionCG.y)
    state.trail = state.trail.map { CGPoint(x: $0.x + d.x, y: $0.y + d.y) }
    state.positionCG = place
    return state
}

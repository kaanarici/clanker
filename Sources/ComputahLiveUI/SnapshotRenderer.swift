import AppKit
import ComputahLiveCore
import SwiftUI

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
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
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

    /// Generates the full visual qualification gallery (4 high-DPI PNG scenes).
    public static func generateVisualQualificationGallery(in outputDir: URL) async throws -> [URL] {
        var outputs: [URL] = []
        let backdrop = LinearGradient(
            colors: [
                Color(red: 0.02, green: 0.10, blue: 0.12),
                Color(red: 0.06, green: 0.26, blue: 0.27),
                Color(red: 0.55, green: 0.76, blue: 0.68)
            ],
            startPoint: .top,
            endPoint: .bottom
        )

        // 1. Expanded Glass Composer + Focus Ring + Task Status Sub-Pill
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.isCompactVoiceMode = false
            ctrl.promptText = "Computah Live"
            ctrl.taskLabel = "Circling Export PDF"
            let scene = ZStack {
                backdrop
                ComposerDockView(controller: ctrl, initialEditing: true, isStaticSnapshot: true)
                    .padding(.top, 56)
            }
            let url = outputDir.appendingPathComponent("01_composer_expanded.png")
            try renderPNG(scene, size: CGSize(width: 680, height: 280), to: url)
            outputs.append(url)
        }

        // 2. Collapsed Luminous Sky Orb + Compact Task & Stop Pill
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.isCompactVoiceMode = true
            ctrl.voiceState = .listening
            ctrl.voiceLevel = 0.48
            ctrl.taskLabel = "Steering to Save Draft"
            let scene = ZStack {
                backdrop
                ComposerDockView(controller: ctrl, initialEditing: false, isStaticSnapshot: true)
                    .padding(.top, 44)
            }
            let url = outputDir.appendingPathComponent("02_composer_compact_orb.png")
            try renderPNG(scene, size: CGSize(width: 680, height: 260), to: url)
            outputs.append(url)
        }

        // 3. Full Practice Studio — Mid-Stroke Steering Proof (Export cancelled mid-stroke, Save Draft circled cleanly)
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.promptText = "Actually, the other one"
            // Match exact GeometryReader canvas height inside 960x760 studio with docked composer header
            ctrl.targetWindowBoundsCG = CGRect(x: 0, y: 0, width: 960, height: 530)
            let obs1 = ctrl.publishFreshFixtureObservation(signature: "qual-steer-1")

            // Begin partial Export PDF circle (50% of stroke)
            let exportPts = Array(PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, padding: 0.015, segments: 28).prefix(13))
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "circle-export",
                    op: .begin,
                    kind: .circle,
                    sourceFrameID: obs1.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: exportPts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#3B82F6", strokeWidth: 4.2),
                        targetLabel: "Export PDF"
                    )
                )
            )
            // Advance render clock so Export circle is visibly half-drawn
            for step in 0..<18 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }

            // Now steer mid-stroke: "Actually, the other one" -> halts Export immediately, draws Save Draft
            let steer = ctrl.coordinator.steer(instruction: "Actually, the other one")
            ctrl.overlayEngine.cancelActiveInProgress(immediateRemove: false)
            ctrl.taskLabel = "Steered → Save Draft"
            ctrl.isSessionRunning = true
            let obs2 = ctrl.publishFreshFixtureObservation(signature: "qual-steer-2")
            let savePts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.saveDraftButton, padding: 0.016, segments: 32)
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 2,
                    commandID: "circle-save-draft",
                    op: .begin,
                    kind: .circle,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: savePts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#10B981", strokeWidth: 4.5),
                        targetLabel: "Save Draft"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 3,
                    commandID: "circle-save-draft",
                    op: .ready,
                    kind: .circle,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [],
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#10B981", strokeWidth: 4.5),
                        targetLabel: "Save Draft"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 4,
                    commandID: "label-save-draft",
                    op: .ready,
                    kind: .label,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [CGPoint(x: PracticeFixtureTargets.saveDraftButton.midX, y: PracticeFixtureTargets.saveDraftButton.maxY + 0.06)],
                        normalizedCoordinates: true,
                        inkKind: .label,
                        labelText: "Save Draft"
                    )
                )
            )
            // Advance clock so Save Draft circle + label complete while cancelled Export stroke dissolves cleanly
            for step in 18..<62 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }
            let saveCenterCG = obs2.transform.normalizedToCGDesktop(
                CGPoint(x: PracticeFixtureTargets.saveDraftButton.maxX - 0.02, y: PracticeFixtureTargets.saveDraftButton.midY)
            )
            _ = ctrl.overlayEngine.cursorEngine.moveTo(saveCenterCG, preset: .fast, nowSec: 1.0)
            ctrl.overlayEngine.cursorEngine.emitClickRipple(at: saveCenterCG, nowSec: 1.0)
            ctrl.stepRenderClock(nowSec: 1.12)

            let studio = PracticeStudioView(controller: ctrl, embedComposerOverlay: true, isStaticSnapshot: true)
            let url = outputDir.appendingPathComponent("03_practice_steered_ink_and_cursor.png")
            try renderPNG(studio, size: CGSize(width: 960, height: 740), to: url)
            outputs.append(url)
        }

        // 4. Action Review Card + Amber Circle over Share & Send
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.promptText = "Send report externally"
            ctrl.targetWindowBoundsCG = CGRect(x: 0, y: 0, width: 960, height: 430)
            let obs = ctrl.publishFreshFixtureObservation(signature: "qual-review")
            let sendPts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.shareSendButton, padding: 0.015, segments: 28)
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "circle-send",
                    op: .ready,
                    kind: .circle,
                    sourceFrameID: obs.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: sendPts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#F59E0B", strokeWidth: 4.2),
                        targetLabel: "Share & Send"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 2,
                    commandID: "confirm-send",
                    op: .ready,
                    kind: .click,
                    sourceFrameID: obs.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [CGPoint(x: PracticeFixtureTargets.shareSendButton.midX, y: PracticeFixtureTargets.shareSendButton.midY)],
                        normalizedCoordinates: true,
                        elementToken: "btn-share-send",
                        targetLabel: "Send Report",
                        requiresReview: true,
                        reviewSummary: "Click \"Share & Send\" to send Q4 Launch Brief.rtf externally?"
                    )
                )
            )
            for step in 0..<50 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }
            ctrl.isSessionRunning = true
            let studio = PracticeStudioView(controller: ctrl, embedComposerOverlay: true, isStaticSnapshot: true)
            let url = outputDir.appendingPathComponent("04_action_review_gate.png")
            try renderPNG(studio, size: CGSize(width: 960, height: 740), to: url)
            outputs.append(url)
        }

        return outputs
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

    public static func capture<V: View>(_ view: V, size: CGSize, to url: URL) async throws {
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: 120, y: 160), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.hasShadow = false
        window.level = .floating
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
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 120, y: 160), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .floating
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
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 120, y: 160), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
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

    private static func scene(_ ctrl: LiveCompanionController, editing: Bool, top: CGFloat, light: Bool = false) -> some View {
        ZStack(alignment: .top) {
            if light { lightWallpaper } else { wallpaper }
            ComposerDockView(controller: ctrl, initialEditing: editing).padding(.top, top)
        }
        .environment(\.colorScheme, light ? .light : .dark)
    }

    public static func generate(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        func shot(_ name: String, size: CGSize, top: CGFloat, editing: Bool = false, light: Bool = false,
                  _ configure: (LiveCompanionController) -> Void) async throws {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            configure(ctrl)
            let url = dir.appendingPathComponent(name)
            try await capture(scene(ctrl, editing: editing, top: top, light: light), size: size, to: url)
            urls.append(url)
        }
        try await shot("idle.png", size: CGSize(width: 420, height: 276), top: 76) { _ in }
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.taskLabel = "Solving puzzle"
            ctrl.voiceState = .listening
            ctrl.voiceLevel = 0.6
            ctrl.voiceBands = [0.2, 0.5, 0.9, 0.7, 0.4, 0.8, 0.3, 0.1]
            let url = dir.appendingPathComponent("light_working.png")
            try await capture(scene(ctrl, editing: true, top: 40, light: true), size: CGSize(width: 420, height: 200), to: url)
            urls.append(url)
        }
        try await shot("typing.png", size: CGSize(width: 414, height: 273), top: 76, editing: true) { c in
            c.promptText = "Rename the Q4 deck"
        }
        try await shot("working.png", size: CGSize(width: 420, height: 276), top: 76, editing: true) { c in
            c.isSessionRunning = true
            c.taskLabel = "Renaming the Q4 deck"
        }
        try await shot("docked.png", size: CGSize(width: 600, height: 395), top: 6) { c in
            c.isSessionRunning = true
            c.taskLabel = "Opening the export sheet"
        }
        // Flight: the composer at five points between the Dock tile and fully open.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let steps: [CGFloat] = [0.12, 0.35, 0.6, 0.85, 1.0]
            let row = HStack(spacing: 0) {
                ForEach(steps, id: \.self) { p in
                    let f = ComposerFlight()
                    let _ = { f.progress = p; f.velocity = p < 1 ? 4 * (1 - p) : 0 }()
                    ZStack(alignment: .top) {
                        wallpaper
                        ComposerDockView(controller: ctrl, flight: f).padding(.top, 40).frame(width: 360)
                    }
                    .frame(width: 360, height: 180)
                    .clipped()
                }
            }
            let url = dir.appendingPathComponent("flight.png")
            try await capture(row, size: CGSize(width: 1800, height: 180), to: url)
            urls.append(url)
        }
        // Flight path: the orb lifting out of its Dock tile, onion-skinned along its bent path, landing
        // at the top with the pill sliding out from under it. The tile is left empty behind it.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.taskLabel = "Ready"
            let canvas = CGSize(width: 900, height: 560)
            let tile: CGFloat = 64
            let start = CGPoint(x: 690, y: canvas.height - 14 - tile / 2)
            let end = CGPoint(x: canvas.width / 2, y: 40 + 18 + 29)
            let control = DockGeometry.control(from: start, to: end, edge: .bottom)
            let s0 = tile * EmptyDockIconArt.orbFraction / 58
            let ghosts: [CGFloat] = [ComposerPanelController.popOut, 0.2, 0.34, 0.5, 0.64, 0.76, 0.86]
            let view = ZStack(alignment: .topLeading) {
                wallpaper
                // The Dock: a glass shelf of tiles, ours empty now that the orb is out.
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.white.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .frame(width: 5 * (tile + 10) + 14, height: tile + 16)
                    .offset(x: start.x - 4 * (tile + 10) - tile / 2 - 12, y: start.y - tile / 2 - 8)
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.28 + 0.08 * Double(i % 2)))
                        .frame(width: tile, height: tile)
                        .offset(x: start.x - CGFloat(4 - i) * (tile + 10) - tile / 2, y: start.y - tile / 2)
                }
                EmptyDockIconArt().scaleEffect(tile / 512).frame(width: tile, height: tile)
                    .offset(x: start.x - tile / 2, y: start.y - tile / 2)
                ForEach(ghosts, id: \.self) { p in
                    let u = 1 - p
                    let c = CGPoint(x: u * u * start.x + 2 * u * p * control.x + p * p * end.x,
                                    y: u * u * start.y + 2 * u * p * control.y + p * p * end.y)
                    let d = 58 * ComposerDockView.orbScale(progress: p, startScale: s0)
                    LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: d, animated: false, bare: true)
                        .liveGlass(Circle())
                        .frame(width: d, height: d)
                        .opacity(0.25 + 0.6 * Double(p))
                        .offset(x: c.x - d / 2, y: c.y - d / 2)
                }
                ComposerDockView(controller: ctrl, flight: ComposerFlight())
                    .padding(.top, 40).frame(width: 452)
                    .offset(x: canvas.width / 2 - 226)
            }
            .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
            .clipped()
            let url = dir.appendingPathComponent("flight_path.png")
            try await capture(view, size: canvas, to: url)
            urls.append(url)
        }
        // Annotations: pen circle, a bare label, a glass platter with text, and the acting cursor.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let engine = ctrl.overlayEngine
            let ring = (0...40).map { i -> CGPoint in
                let a = Double(i) / 40 * 2 * .pi - 0.4
                return CGPoint(x: 210 + 92 * cos(a) + 3 * sin(a * 3), y: 170 + 44 * sin(a))
            }
            let shaft = (0...24).map { i -> CGPoint in
                let t = CGFloat(i) / 24
                return CGPoint(x: 330 + 90 * t, y: 280 - 70 * t + 14 * sin(t * .pi))
            }
            engine.upsertStroke(id: "arrow", kind: .arrow, pointsCG: shaft,
                                style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            engine.upsertStroke(id: "ring", kind: .circle, pointsCG: ring,
                                style: InkStyle(colorHex: "#FFD60A", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            engine.upsertLabel(id: "hint", anchorCG: CGPoint(x: 210, y: 252), text: "Save it here",
                               colorHex: "#FFD60A", fontSize: 17, reduceMotion: true)
            engine.upsertLabel(id: "note", anchorCG: CGPoint(x: 560, y: 160), text: "Then export as PDF",
                               fontSize: 15, emphasized: true,
                               platterRect: CGRect(x: 450, y: 136, width: 220, height: 48), reduceMotion: true)
            _ = engine.cursorEngine.moveTo(CGPoint(x: 290, y: 190), preset: .fast, reduceMotion: true)
            engine.cursorEngine.emitClickRipple(at: CGPoint(x: 290, y: 190), nowSec: LiveClock.monotonicSeconds())
            ctrl.stepRenderClock()
            let scene = ZStack {
                wallpaper
                OverlayCanvasView(snapshot: ctrl.renderSnapshot)
            }
            let url = dir.appendingPathComponent("annotations.png")
            try await capture(scene, size: CGSize(width: 760, height: 330), to: url)
            urls.append(url)
            // Hovering the ring: its × at its top-left corner, as a label shows its own.
            let hovered = dir.appendingPathComponent("annotations_close.png")
            try await capture(ZStack { wallpaper; OverlayCanvasView(snapshot: ctrl.renderSnapshot, closeMarkFor: "ring") },
                              size: CGSize(width: 760, height: 330), to: hovered)
            urls.append(hovered)
        }
        // Label writing: the pen lands, writes the step into a growing pill, then lifts off.
        do {
            let times: [Double] = [0.04, 0.12, 0.2, 0.34, 0.5, 0.75, 1.05, 1.12, 1.2, 1.45]
            var frames: [OverlayRenderSnapshot] = []
            for t in times {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                ctrl.overlayEngine.upsertLabel(id: "step", anchorCG: CGPoint(x: 230, y: 40),
                                               text: "1. Use Quick Selection (W) to select the branch", fontSize: 17, nowSec: t0)
                ctrl.stepRenderClock(nowSec: t0 + t)
                frames.append(ctrl.renderSnapshot)
            }
            let strip = VStack(spacing: 0) {
                ForEach(Array(frames.enumerated()), id: \.offset) { i, snap in
                    ZStack {
                        if i % 2 == 0 { lightWallpaper } else { wallpaper }
                        OverlayCanvasView(snapshot: snap)
                    }
                    .frame(width: 460, height: 80)
                }
            }
            let url = dir.appendingPathComponent("label_writing.png")
            try LiveSnapshotRenderer.renderPNG(strip, size: CGSize(width: 460, height: 800), to: url)
            urls.append(url)
        }
        // Label edge cases, each frozen at a telling moment.
        do {
            let long = "Open the Layers panel, then drag the sky layer below the branch so the mask only hides the background"
            struct Case { let title: String; let build: (OverlayStageEngine, Double) -> Void; let at: Double }
            let cases: [Case] = [
                Case(title: "wrapping, mid-write", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: long, nowSec: t) }, at: 1.1),
                Case(title: "wrapping, done", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: long, nowSec: t) }, at: 3),
                Case(title: "clamped at right edge", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 590, y: 30), text: "Export as PDF from here", nowSec: t) }, at: 2),
                Case(title: "overlong word", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Rename ComputahLiveOverlayStageRenderingPipelineConfigurationFile.swift", nowSec: t) }, at: 3),
                Case(title: "explicit newline", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Step 1\nClick Share, then Export", nowSec: t) }, at: 2),
                Case(title: "pen flying to next label", build: { e, t in
                    let first = "1. Select the branch"
                    e.upsertLabel(id: "a", anchorCG: CGPoint(x: 200, y: 24), text: first, nowSec: t)
                    let finish = t + OverlayStageEngine.labelPenLandingSec + Double(first.count) / OverlayStageEngine.labelCharactersPerSec
                    e.upsertLabel(id: "b", anchorCG: CGPoint(x: 200, y: 76), text: "2. Add a layer mask", nowSec: finish + 0.02)
                }, at: 0.25 + 20.0 / 60 + 0.07),
                Case(title: "reduce motion", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Shown at once, no pen", reduceMotion: true, nowSec: t) }, at: 0.05),
                Case(title: "custom ink colour", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Blue text label", colorHex: "#0A64D8", emphasized: true, nowSec: t) }, at: 2)
            ]
            var frames: [(String, OverlayRenderSnapshot)] = []
            for c in cases {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                c.build(ctrl.overlayEngine, t0)
                ctrl.stepRenderClock(nowSec: t0 + c.at)
                frames.append((c.title, ctrl.renderSnapshot))
            }
            let board = VStack(spacing: 0) {
                ForEach(Array(frames.enumerated()), id: \.offset) { i, item in
                    ZStack(alignment: .topLeading) {
                        if i % 2 == 0 { lightWallpaper } else { wallpaper }
                        OverlayCanvasView(snapshot: item.1)
                        Text(item.0).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                            .padding(4).background(.black.opacity(0.35)).padding(4)
                    }
                    .frame(width: 600, height: i < 2 ? 150 : 110)
                    .clipped()
                }
            }
            let url = dir.appendingPathComponent("label_cases.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 600, height: 960), to: url)
            urls.append(url)
        }
        // Every issue the banner can show, on light and dark backgrounds.
        do {
            let kinds: [LiveIssue.Kind] = [.offline, .slowConnection, .reconnecting(secondsLeft: 7), .connectionFailed, .serviceUnavailable,
                                           .keyMissing, .keyRejected, .limitReached, .microphoneOff, .screenRecordingOff,
                                           .accessibilityOff, .captureFailed, .displayChanged, .requestTooLong, .driverRestarting]
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack {
                        if light { lightWallpaper } else { wallpaper }
                        VStack(spacing: 10) {
                            ForEach(Array(kinds.enumerated()), id: \.offset) { _, k in
                                IssueBanner(issue: LiveIssue(k), perform: { _ in }, dismiss: {})
                            }
                        }
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                    .frame(width: 420, height: 1060)
                }
            }
            let url = dir.appendingPathComponent("issues.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 840, height: 1060), to: url)
            urls.append(url)
        }
        // Label styles (light pill, dark pill, bare text) in a few colours, on light and dark backgrounds.
        do {
            let colors: [(String, String)] = [("#FFFFFF", "Yes, I can hear you"), ("#E5173F", "Write that in red"), ("#2F7BFF", "Score: 2048")]
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let t0 = LiveClock.monotonicSeconds()
            for (row, style) in [LabelStyle.light, .dark, .plain].enumerated() {
                for (col, c) in colors.enumerated() {
                    ctrl.overlayEngine.upsertLabel(id: "\(row)-\(col)", anchorCG: CGPoint(x: 110 + CGFloat(col) * 210, y: 40 + CGFloat(row) * 60),
                                                   text: c.1, colorHex: c.0, style: style, reduceMotion: true, nowSec: t0)
                }
            }
            ctrl.stepRenderClock(nowSec: t0 + 0.1)
            let snap = ctrl.renderSnapshot
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack { if light { lightWallpaper } else { wallpaper }; OverlayCanvasView(snapshot: snap) }
                        .frame(width: 660, height: 210).clipped()
                }
            }
            let url = dir.appendingPathComponent("label_styles.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 1320, height: 210), to: url)
            urls.append(url)
        }
        // Restyling a label in place: "write that in red" (it folds into the pen and is rewritten) and
        // "make it way bigger" (it grows inside a dotted selection box that then fades).
        do {
            func frames(_ change: (OverlayStageEngine, Double) -> Void, at offsets: [Double]) -> [OverlayRenderSnapshot] {
                offsets.map { off in
                    let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                    let t0 = LiveClock.monotonicSeconds()
                    ctrl.overlayEngine.upsertLabel(id: "a", anchorCG: CGPoint(x: 170, y: 60), text: "Yes, I can hear you", style: .dark, nowSec: t0)
                    var t = t0
                    while t < t0 + 1.2 { t += 1.0 / 60; ctrl.stepRenderClock(nowSec: t) }
                    change(ctrl.overlayEngine, t)
                    let end = t + off
                    while t < end { t += 1.0 / 60; ctrl.stepRenderClock(nowSec: t) }
                    return ctrl.renderSnapshot
                }
            }
            let recolour = frames({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 170, y: 60), text: "Yes, I can hear you", colorHex: "#E5173F", nowSec: t) },
                                  at: [0.04, 0.1, 0.2, 0.32, 0.5, 0.9])
            let resize = frames({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 170, y: 60), text: "Yes, I can hear you", colorHex: "#E5173F", fontSize: 28, moveTo: CGPoint(x: 170, y: 70), nowSec: t) },
                                at: [0.04, 0.12, 0.24, 0.4, 0.62, 0.85])
            let board = VStack(spacing: 0) {
                ForEach(Array([recolour, resize].enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, snap in
                            ZStack { lightWallpaper; OverlayCanvasView(snapshot: snap) }.frame(width: 340, height: 130).clipped()
                        }
                    }
                }
            }
            let url = dir.appendingPathComponent("label_restyle.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 2040, height: 260), to: url)
            urls.append(url)
        }
        // Transition: composer folds into the orb and the pill emerges.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let frames = try await captureTransition(scene(ctrl, editing: false, top: 30), size: CGSize(width: 420, height: 200),
                                                     delays: [0.0, 0.04, 0.08, 0.12, 0.16, 0.22, 0.3, 0.5], to: dir, name: "fold") {
                ctrl.isCompactVoiceMode = true
            }
            urls.append(contentsOf: frames)
            let back = LiveCompanionController(deltaIntervalMS: 0)
            back.isCompactVoiceMode = true
            let unfold = try await captureTransition(scene(back, editing: false, top: 30), size: CGSize(width: 420, height: 200),
                                                     delays: [0.0, 0.04, 0.08, 0.12, 0.16, 0.22, 0.3, 0.5], to: dir, name: "unfold") {
                back.isCompactVoiceMode = false
            }
            urls.append(contentsOf: unfold)
        }
        // A real 900 pt flight at actual size, sampled through it: it speeds up, stretches with a
        // short trail at its fastest, then settles onto the target.
        do {
            let fractions: [Double] = [0.08, 0.2, 0.35, 0.5, 0.7, 0.95]
            let strip = VStack(spacing: 0) {
                ForEach(fractions, id: \.self) { f in
                    ZStack(alignment: .topLeading) {
                        wallpaper
                        Canvas { ctx, _ in
                            let st = cursorFlightState(at: f, place: nil)
                            AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: st.positionCG.x + 60, y: 30), state: st, time: 0)
                        }
                        Text(String(format: "%.0f%%", f * 100)).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.7)).padding(6)
                    }
                    .frame(width: 1040, height: 70).clipped()
                }
            }
            let url = dir.appendingPathComponent("cursor_motion.png")
            try LiveSnapshotRenderer.renderPNG(strip, size: CGSize(width: 1040, height: 420), to: url)
            urls.append(url)
        }
        // Cursor filmstrips from the real engine at real size: consecutive actions, a cross-display
        // hop, scrolling, typing, and the end of a task.
        do {
            typealias Frame = (label: String, state: CursorState, time: Double)
            func run(_ script: (CursorMotionEngine) -> [Double], displays: [CGRect]) -> (CursorMotionEngine, [Double]) {
                let stage = OverlayStageEngine()
                stage.displayBoundsCG = displays
                return (stage.cursorEngine, script(stage.cursorEngine))
            }
            func sample(_ engine: CursorMotionEngine, at times: [Double], from t0: Double) -> [Frame] {
                var t = t0, out: [Frame] = []
                for target in times {
                    while t < target { t += 1.0 / 120; _ = engine.tick(nowSec: t) }
                    out.append((String(format: "%.2fs", target - t0), engine.tick(nowSec: t).cursor, t))
                }
                return out
            }
            func strip(_ name: String, _ frames: [Frame], size: CGSize, orb: CGPoint? = nil, screens: [CGRect] = []) async throws {
                let row = VStack(spacing: 0) {
                    ForEach(Array(frames.enumerated()), id: \.offset) { _, f in
                        ZStack(alignment: .topLeading) {
                            wallpaper
                            Canvas { ctx, _ in
                                for r in screens { ctx.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [4, 4])) }
                                if let orb {
                                    ctx.fill(Path(ellipseIn: CGRect(x: orb.x - 22, y: orb.y - 22, width: 44, height: 44)),
                                             with: .color(Color(red: 0.4, green: 0.6, blue: 1).opacity(0.55)))
                                    ctx.stroke(Path(ellipseIn: CGRect(x: orb.x - 22, y: orb.y - 22, width: 44, height: 44)), with: .color(.white.opacity(0.7)), lineWidth: 1)
                                }
                                AgentCursorRenderer.draw(in: &ctx, at: f.state.positionCG, state: f.state, time: f.time)
                            }
                            Text(f.label).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.75)).padding(6)
                        }
                        .frame(width: size.width, height: size.height).clipped()
                    }
                }
                let url = dir.appendingPathComponent("cursor_\(name).png")
                try LiveSnapshotRenderer.renderPNG(row, size: CGSize(width: size.width, height: size.height * CGFloat(frames.count)), to: url)
                urls.append(url)
            }
            let wide = CGRect(x: 0, y: 0, width: 900, height: 150)
            // 1. Three actions in a row on one display: it goes straight from target to target and rests
            //    there; the orb (top left) is never visited.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 120, y: 60), preset: .balanced, nowSec: 0)
                var f = sample(e, at: [0.5], from: 0).map { (label: "action 1", state: $0.state, time: $0.time) }
                _ = e.moveTo(CGPoint(x: 500, y: 100), preset: .balanced, nowSec: 0.6)
                f += sample(e, at: [0.75, 0.9, 1.3], from: 0.6).map { (label: "→ action 2  " + $0.label, state: $0.state, time: $0.time) }
                _ = e.moveTo(CGPoint(x: 800, y: 50), preset: .balanced, nowSec: 1.4)
                f += sample(e, at: [1.55, 2.2, 5.0], from: 1.4).map { (label: "→ action 3  " + $0.label, state: $0.state, time: $0.time) }
                try await strip("consecutive", f, size: wide.size, orb: CGPoint(x: 40, y: 30))
            }
            // 2. Across displays: it fades and shrinks out on one screen and grows in on the other.
            do {
                let left = CGRect(x: 10, y: 10, width: 430, height: 130), right = CGRect(x: 460, y: 10, width: 430, height: 130)
                let (e, _) = run({ _ in [] }, displays: [left, right])
                _ = e.moveTo(CGPoint(x: 200, y: 70), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                _ = e.moveTo(CGPoint(x: 700, y: 70), preset: .balanced, nowSec: 1)
                let f = sample(e, at: [1.0, 1.04, 1.08, 1.11, 1.14, 1.18, 1.24], from: 1.0)
                try await strip("hop", f, size: wide.size, screens: [left, right])
            }
            // 3. Scrolling down, then up: the pointer stays put; chevrons drift the way the page moves.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 300, y: 50), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                e.emitGesture(.scroll(dx: 0, dy: 1), durationSec: 0.7, nowSec: 1)
                var f = sample(e, at: [1.1, 1.3, 1.6], from: 1.0).map { (label: "scroll down " + $0.label, state: $0.state, time: $0.time) }
                e.emitGesture(.scroll(dx: 0, dy: -1), durationSec: 0.7, nowSec: 2)
                f += sample(e, at: [2.1, 2.3, 2.6], from: 2.0).map { (label: "scroll up " + $0.label, state: $0.state, time: $0.time) }
                try await strip("scroll", f, size: CGSize(width: 900, height: 120))
            }
            // 4. Typing: the pointer stays at the field while a caret breathes beside it.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 300, y: 50), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                e.emitGesture(.typing, durationSec: 1.6, nowSec: 1)
                let f = sample(e, at: [1.1, 1.4, 1.75, 2.1, 2.5, 2.7], from: 1.0)
                try await strip("typing", f, size: CGSize(width: 900, height: 120))
            }
            // 5. The end of a task: it rests where it finished, then after the beat flies into the orb.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 620, y: 90), preset: .balanced, nowSec: 0)
                var f = sample(e, at: [1.0, 2.5, 4.0], from: 0).map { (label: "done, resting " + $0.label, state: $0.state, time: $0.time) }
                let off = AgentCursorRenderer.bodyCentreOffset
                let d = e.moveTo(CGPoint(x: 40 - off.width, y: 30 - off.height), preset: .balanced, nowSec: 4.0)
                f += sample(e, at: [4.0 + d * 0.3, 4.0 + d * 0.65, 4.0 + d + 0.05], from: 4.0).map { (label: "home " + $0.label, state: $0.state, time: $0.time) }
                try await strip("task_end", f, size: wide.size, orb: CGPoint(x: 40, y: 30))
            }
        }
        // Agent cursor close-up: rest, moving, pressed with its click pulse, on light and dark.
        do {
            let states: [(String, CursorState, Double?)] = [
                ("rest", CursorState(positionCG: CGPoint(x: 40, y: 30), visible: true), nil),
                ("moving fast", cursorFlightState(at: 0.32, place: CGPoint(x: 60, y: 40)), nil),
                ("click", { var c = CursorState(positionCG: CGPoint(x: 40, y: 30), visible: true); c.pressedAtSec = -0.05; return c }(), 0.35)
            ]
            let board = VStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    HStack(spacing: 0) {
                        ForEach(Array(states.enumerated()), id: \.offset) { _, item in
                            ZStack {
                                if light { lightWallpaper } else { wallpaper }
                                Canvas { ctx, _ in
                                    if let p = item.2 {
                                        AgentCursorRenderer.drawClickPulse(in: &ctx, at: item.1.positionCG, progress: p)
                                    }
                                    AgentCursorRenderer.draw(in: &ctx, at: item.1.positionCG, state: item.1, time: 0)
                                }
                                .frame(width: 100, height: 80)
                                .scaleEffect(3)
                                .frame(width: 300, height: 240)
                                .overlay(alignment: .bottomTrailing) {
                                    // Actual size, as it appears on screen.
                                    Canvas { ctx, _ in AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: 10, y: 8), state: item.1, time: 0) }
                                        .frame(width: 40, height: 36).padding(10)
                                }
                                Text(item.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                                    .padding(4).background(.black.opacity(0.4)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(6)
                            }
                            .frame(width: 300, height: 240)
                            .clipped()
                        }
                    }
                }
            }
            let url = dir.appendingPathComponent("cursor.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 900, height: 480), to: url)
            urls.append(url)
        }
        // Onboarding, one real window per step (with a fake key source; the real key is never read).
        KeySource.load = { nil }
        defer { KeySource.load = { APIKeyStore.load() } }
        for step in OnboardingStep.allCases {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let url = dir.appendingPathComponent("onboarding_\(step.rawValue).png")
            try await capture(OnboardingView(controller: ctrl, shortcut: nil, startAt: step, finish: {}),
                              size: CGSize(width: 700, height: 560), to: url)
            urls.append(url)
        }
        // The permission and key steps in light appearance too.
        do {
            let saved = NSApp.appearance
            NSApp.appearance = NSAppearance(named: .aqua)
            defer { NSApp.appearance = saved }
            for step in [OnboardingStep.permissions, .apiKey] {
                let url = dir.appendingPathComponent("onboarding_\(step.rawValue)_light.png")
                try await capture(OnboardingView(controller: LiveCompanionController(deltaIntervalMS: 0), shortcut: nil, startAt: step, finish: {}),
                                  size: CGSize(width: 700, height: 560), to: url)
                urls.append(url)
            }
        }
        do {
            KeySource.load = { "sk-preview-00000000000000ab12" }
            let url = dir.appendingPathComponent("onboarding_apikey_connected.png")
            try await capture(OnboardingView(controller: LiveCompanionController(deltaIntervalMS: 0), shortcut: nil,
                                             startAt: .apiKey, singleStep: true, finish: {}),
                              size: CGSize(width: 700, height: 560), to: url)
            urls.append(url)
            KeySource.load = { APIKeyStore.load() }
        }
        do {
            let guide = HStack(spacing: 30) {
                PermissionGuideView(kind: .accessibility)
                PermissionGuideView(kind: .screen).environment(\.colorScheme, .light)
            }
            .padding(30)
            .background(lightWallpaper)
            let url = dir.appendingPathComponent("permission_guide.png")
            try await capture(guide, size: CGSize(width: 640, height: 210), to: url)
            urls.append(url)
            // The guide's real window, padded for its shadow exactly as the app builds it, both sides,
            // light and dark (transparent, to check the corners), plus the old unpadded window.
            for (name, side, dark) in [("right_light", PermissionGuide.Side.right, false), ("left_dark", .left, true)] {
                let u = dir.appendingPathComponent("guide_window_\(name).png")
                try await captureTransparent(PermissionGuideView(kind: .accessibility, side: side).padding(ShadowSafe.margin)
                    .environment(\.colorScheme, dark ? .dark : .light),
                                             size: ShadowSafe.windowSize(for: PermissionGuide.cardSize), to: u)
                urls.append(u)
            }
            let old = dir.appendingPathComponent("guide_window_unpadded.png")
            try await captureTransparent(PermissionGuideView(kind: .accessibility), size: PermissionGuide.cardSize, to: old)
            urls.append(old)
        }
        // Orb at real sizes (menu bar, Dock flight at 64 and 128 pt tiles, composer), idle then
        // listening, and one large listening orb to judge the core inside the glass, on dark and light.
        do {
            let sizes: [CGFloat] = [22, 35, 58, 70]
            let board = VStack(spacing: 0) {
                ForEach([false, true], id: \.self) { light in
                    HStack(spacing: 26) {
                        ForEach(sizes, id: \.self) { size in
                            LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: size, animated: false)
                        }
                        ForEach(sizes, id: \.self) { size in
                            LuminousVoiceOrbView(voiceLevel: 0.6, isListening: true, phase: 0.8, size: size, animated: false)
                        }
                        LuminousVoiceOrbView(voiceLevel: 0.3, isListening: true, phase: 0.8, size: 170, animated: false)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(light ? AnyView(lightWallpaper) : AnyView(LinearGradient(colors: LiveVisualTokens.heroSky, startPoint: .top, endPoint: .bottom)))
                    .environment(\.colorScheme, light ? .light : .dark)
                }
            }
            let url = dir.appendingPathComponent("orb_board.png")
            try await capture(board, size: CGSize(width: 900, height: 440), to: url)
            urls.append(url)
        }
        // Solid shapes and heavy strokes: a grey panel, a solid red dot, thick bars, a filled square.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let e = ctrl.overlayEngine
            e.upsertStroke(id: "panel", kind: .rect, pointsCG: [CGPoint(x: 30, y: 30), CGPoint(x: 250, y: 170)],
                           style: InkStyle(colorHex: "#3A3A3C", strokeWidth: 2), isFinalized: true, fillHex: "#3A3A3CE6", reduceMotion: true)
            e.upsertLabel(id: "pl", anchorCG: CGPoint(x: 140, y: 100), text: "Score 2048", colorHex: "#FFFFFF", fontSize: 22, emphasized: true, style: .plain, reduceMotion: true)
            e.upsertStroke(id: "dot", kind: .circle, pointsCG: [CGPoint(x: 290, y: 70), CGPoint(x: 350, y: 130)],
                           style: InkStyle(colorHex: "#FF3B30", strokeWidth: 3), isFinalized: true, fillHex: "#FF3B30", reduceMotion: true)
            for (i, h) in [CGFloat(60), 110, 85, 140].enumerated() {
                let x = 400 + CGFloat(i) * 36
                e.upsertStroke(id: "bar\(i)", kind: .polyline, pointsCG: [CGPoint(x: x, y: 175), CGPoint(x: x, y: 175 - h)],
                               style: InkStyle(colorHex: "#0A84FF", strokeWidth: 20), isFinalized: true, reduceMotion: true)
            }
            e.upsertStroke(id: "sq", kind: .fill, pointsCG: [CGPoint(x: 560, y: 60), CGPoint(x: 640, y: 60), CGPoint(x: 640, y: 140), CGPoint(x: 560, y: 140)],
                           style: InkStyle(colorHex: "#34C759", strokeWidth: 2), isFinalized: true, fillHex: "#34C759", reduceMotion: true)
            ctrl.stepRenderClock(nowSec: LiveClock.monotonicSeconds() + 0.5)
            let snap = ctrl.renderSnapshot
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack { if light { lightWallpaper } else { wallpaper }; OverlayCanvasView(snapshot: snap) }
                        .frame(width: 680, height: 200).clipped()
                }
            }
            let url = dir.appendingPathComponent("shapes_solid.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 1360, height: 200), to: url)
            urls.append(url)
        }
        // Drawing kit: highlighter, filled shapes, platter radius, label sizes, a custom font, erasing.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let e = ctrl.overlayEngine
            func line(_ a: CGPoint, _ b: CGPoint) -> [CGPoint] { (0...20).map { i in
                let t = CGFloat(i) / 20; return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) } }
            let wobble = line(CGPoint(x: 68, y: 52), CGPoint(x: 270, y: 47)).enumerated().map { i, p in
                CGPoint(x: p.x, y: p.y + CGFloat(sin(Double(i) * 1.7)) * 4) }
            e.upsertStroke(id: "hl", kind: .polyline, pointsCG: wobble,
                           style: InkStyle(colorHex: "#FFD60A", strokeWidth: 5), isFinalized: true, highlighter: true, reduceMotion: true)
            e.upsertStroke(id: "box", kind: .rect, pointsCG: [CGPoint(x: 330, y: 24), CGPoint(x: 470, y: 84)],
                           style: InkStyle(colorHex: "#0A84FF", strokeWidth: 3), isFinalized: true, fillHex: "#0A84FF33", reduceMotion: true)
            e.upsertStroke(id: "dot", kind: .circle, pointsCG: [CGPoint(x: 510, y: 24), CGPoint(x: 570, y: 84)],
                           style: InkStyle(colorHex: "#FF453A", strokeWidth: 3), isFinalized: true, fillHex: "#FF453A55", reduceMotion: true)
            e.upsertLabel(id: "cap", anchorCG: CGPoint(x: 90, y: 140), text: "Caption", fontSize: LabelTextStyle.caption.fontSize, reduceMotion: true)
            e.upsertLabel(id: "title", anchorCG: CGPoint(x: 240, y: 140), text: "Title", fontSize: LabelTextStyle.title.fontSize,
                          emphasized: LabelTextStyle.title.emphasized, reduceMotion: true)
            e.upsertLabel(id: "big", anchorCG: CGPoint(x: 420, y: 140), text: "Big", fontSize: LabelTextStyle.largeTitle.fontSize,
                          emphasized: true, reduceMotion: true)
            e.upsertLabel(id: "serif", anchorCG: CGPoint(x: 150, y: 220), text: "Set in Georgia", fontSize: 18, fontName: "Georgia", reduceMotion: true)
            e.upsertLabel(id: "plat", anchorCG: CGPoint(x: 420, y: 220), text: "Open the Layers panel and drag the sky layer below the branch", fontSize: 15, emphasized: true,
                          platterRect: CGRect(x: 330, y: 196, width: 180, height: 48), platterCornerRadius: 8, reduceMotion: true)
            e.upsertStroke(id: "erased", kind: .polyline, pointsCG: line(CGPoint(x: 40, y: 290), CGPoint(x: 560, y: 290)),
                           style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            e.erase(alongCG: [CGPoint(x: 300, y: 290)], radius: 40)
            ctrl.stepRenderClock(nowSec: LiveClock.monotonicSeconds() + 0.5)
            // Plain app text under the overlay, for the highlighter to mark.
            let scene = ZStack(alignment: .topLeading) {
                lightWallpaper
                Text("Quarterly totals are final").font(.system(size: 17, weight: .medium)).foregroundStyle(.black.opacity(0.85))
                    .position(x: 170, y: 50)
                OverlayCanvasView(snapshot: ctrl.renderSnapshot)
            }
            let url = dir.appendingPathComponent("drawing_kit.png")
            try await capture(scene, size: CGSize(width: 600, height: 320), to: url)
            urls.append(url)
        }
        // The real onboarding window (title bar hidden, hero to the top edge).
        do {
            KeySource.load = { nil }
            let onboarding = OnboardingWindowController(controller: LiveCompanionController(deltaIntervalMS: 0), shortcut: nil) {}
            onboarding.show()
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
            try await shot(light ? "listening_light.png" : "listening.png", size: CGSize(width: 316, height: 208), top: 24, light: light) { c in
                c.isCompactVoiceMode = true
                c.voiceState = .listening
                c.voiceLevel = 0.5
            }
        }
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

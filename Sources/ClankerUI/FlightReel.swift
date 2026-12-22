import AppKit
import ClankerCore
import ScreenCaptureKit
import SwiftUI

/// Design tool: the real composer over a stand-in Dock tile, stepped frame by frame with the flight's own
/// curve and placement, under the desktop picture. The stand-in can be as late to redraw as a busy Dock.
@MainActor
public enum FlightReel {
    /// One composer, one tile and the cover, placed as `ComposerPanelController` places its windows.
    @MainActor
    private final class Stage: NSView {
        let flight = ComposerFlight()
        let tile: CGRect
        private let open: CGPoint
        private let composer: NSView
        private let dock = CALayer(), under = NSView(), over = NSView()
        private let covers = (CALayer(), CALayer())
        private let scale: CGFloat = 2
        private var icon: CGRect { DockGeometry.iconRect(inTile: tile) }

        /// `tile` is in this view's coordinates (y up), as the Dock's accessibility frame would be.
        init(size: CGSize, tile: CGRect, still: Bool = false, _ controller: LiveCompanionController) {
            self.tile = tile
            let panel = ComposerPanelController.panelSize
            open = CGPoint(x: ((size.width - panel.width) / 2).rounded(), y: size.height - panel.height - 20)
            flight.inPlace = still
            composer = NSHostingView(rootView: ComposerDockView(controller: controller, flight: flight))
            super.init(frame: CGRect(origin: .zero, size: size))
            wantsLayer = true
            layer?.addSublayer(dock)
            dock.frame = DockGeometry.iconRect(inTile: tile)
            for (view, cover) in [(under, covers.0), (over, covers.1)] {
                view.frame = bounds
                view.wantsLayer = true
                view.layer?.addSublayer(cover)
                cover.masksToBounds = true
                view.isHidden = true
            }
            composer.frame = CGRect(origin: open, size: panel)
            [under, composer, over].forEach(addSubview)
            flight.icon = DockIcon.orb(side: icon.width, scale: scale)
            flight.startScale = DockGeometry.orbStartScale(forTile: tile, orbSize: ComposerPanelController.orbSize)
        }
        required init?(coder: NSCoder) { nil }

        func showDock(_ state: DockIcon.State) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dock.contents = DockIcon.art(state, side: icon.width, scale: scale)?.image
            CATransaction.commit()
        }

        func cover(_ state: DockIcon.State?, above: Bool = false) {
            under.isHidden = state == nil || above
            over.isHidden = state == nil || !above
            guard let state else { return }
            let layer = above ? covers.1 : covers.0
            layer.contents = DockIcon.art(state, side: icon.width, scale: scale)?.image
            DockCover.place(layer, over: icon, scale: scale)
        }

        /// The composer at a point of the flight, or put away.
        func fly(_ p: CGFloat?) {
            composer.isHidden = p == nil
            guard let p else { return }
            flight.progress = p
            if flight.inPlace || p == 1 {
                composer.setFrameOrigin(open)
                flight.nudge = .zero
            } else {
                let size = composer.frame.size
                let end = CGPoint(x: open.x + size.width / 2, y: open.y + size.height - ComposerPanelController.orbCenterFromTop)
                let at = DockGeometry.point(at: p, from: DockGeometry.orbCenter(inTile: tile), to: end, edge: .bottom)
                let spot = DockGeometry.snapped(CGPoint(x: at.x - size.width / 2, y: at.y - size.height + ComposerPanelController.orbCenterFromTop))
                composer.setFrameOrigin(spot.origin)
                flight.nudge = spot.rest
            }
            composer.layoutSubtreeIfNeeded()
        }
    }

    private static func window(_ content: NSView) -> NSWindow {
        let w = NSWindow(contentRect: CGRect(origin: LiveDesignShots.hiddenOrigin, size: content.frame.size),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        w.hasShadow = false
        w.level = LiveDesignShots.hiddenLevel
        w.contentView = content
        w.orderFrontRegardless()
        return w
    }

    private static func filter(_ window: NSWindow) async throws -> SCContentFilter {
        for _ in 0..<40 {   // the window server learns of a new window a moment later
            let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let w = all.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) { return SCContentFilter(desktopIndependentWindow: w) }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CocoaError(.fileNoSuchFile)
    }

    private static func shoot(_ filter: SCContentFilter, _ size: CGSize, to url: URL) async throws {
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(24))
        let config = SCStreamConfiguration()
        config.width = Int(size.width * 2)
        config.height = Int(size.height * 2)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.colorSpaceName = CGColorSpace.sRGB
        // The system refuses a capture now and then; the stage is holding still, so ask again.
        var shot: CGImage?
        for attempt in 1...8 where shot == nil {
            do { shot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
            catch { if attempt == 8 { throw error }; try await Task.sleep(for: .milliseconds(150 * attempt)) }
        }
        guard let image = shot else { return }
        writes.append(Task.detached(priority: .userInitiated) {
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        })
        if writes.count > 24 { try await writes.removeFirst().value }
    }

    /// Encoding takes longer than drawing, so it happens alongside.
    private static var writes: [Task<Void, Error>] = []
    private static func finishWriting() async throws {
        for write in writes { try await write.value }
        writes = []
    }

    private static func backdrop(light: Bool, size: CGSize) -> NSView {
        let view = NSHostingView(rootView: Group {
            if let image = LiveDesignShots.backdrop { Image(nsImage: image).resizable().scaledToFill() }
            else if light { LiveDesignShots.lightWallpaper } else { LiveDesignShots.wallpaper }
        }.frame(width: size.width, height: size.height).clipped())
        view.frame = CGRect(origin: .zero, size: size)
        return view
    }

    private static func controller(voice: Bool, still: Bool = false) -> LiveCompanionController {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        c.preferences.reduceMotionOverride = still
        if voice { c.voiceState = .listening; c.isCompactVoiceMode = true; c.voiceLevel = 0.3 }
        return c
    }

    private static func useRepositoryIcons() {
        DockIcon.folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/DockStates")
    }

    /// Every frame of a flight there and back, as <name>/0001.png…: 1/120 s each.
    public static func record(in dir: URL) async throws -> [URL] {
        useRepositoryIcons()
        CursorHome.shared.orbVisible = true
        let size = CGSize(width: 740, height: 660)
        let only = ProcessInfo.processInfo.environment["CLANKER_SHOT_ONLY"]
        let kinds: [(String, voice: Bool, light: Bool, still: Bool, reverse: Bool)] = [
            ("typed_light", false, true, false, false), ("typed_dark", false, false, false, false),
            ("voice_light", true, true, false, false), ("voice_dark", true, false, false, false),
            ("typed_reversal", false, true, false, true), ("typed_still", false, true, true, false),
        ].filter { k in only.map { k.0.contains($0) } ?? true }
        var urls: [URL] = []
        for kind in kinds {
            DockIcon.forcedStyle = kind.light ? "Default" : "Dark"
            let root = NSView(frame: CGRect(origin: .zero, size: size))
            root.appearance = NSAppearance(named: kind.light ? .aqua : .darkAqua)
            let stage = Stage(size: size, tile: CGRect(x: 520.13, y: 5, width: 84.48, height: 100.48), still: kind.still, controller(voice: kind.voice, still: kind.still))
            [backdrop(light: kind.light, size: size), stage].forEach(root.addSubview)
            stage.showDock(.home)
            stage.fly(nil)
            let window = window(root), filter = try await filter(window)
            let out = dir.appendingPathComponent(kind.0)
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var n = 0
            func frame() async throws {
                n += 1
                let url = out.appendingPathComponent(String(format: "%04d.png", n))
                try await shoot(filter, size, to: url)
                urls.append(url)
            }
            /// The Dock redraws this many frames after it is told.
            let late = 5
            func leg(_ motion: DockFlight, until: Double = .infinity, _ each: (Int) -> Void = { _ in }) async throws -> (progress: CGFloat, velocity: CGFloat) {
                var i = 0
                while true {
                    let s = motion.sample(at: Double(i) / 120)
                    stage.fly(s.progress)
                    each(i)
                    try await frame()
                    if s.progress == motion.to || Double(i) / 120 >= until { return s }
                    i += 1
                }
            }
            stage.fly(0)
            try await Task.sleep(for: .milliseconds(700))
            stage.fly(nil)
            try await frame()
            if !kind.still { stage.cover(.out) }
            let opened = try await leg(DockFlight(from: 0, to: 1, velocity: 0), until: kind.reverse ? 0.16 : .infinity) { if $0 == late { stage.showDock(.out) } }
            stage.cover(nil)
            if !kind.reverse { for _ in 0..<20 { try await frame() } }
            _ = try await leg(DockFlight(from: opened.progress, to: 0, velocity: opened.velocity))
            if !kind.still { stage.cover(.home, above: true) }
            for i in 0..<14 {
                if i == (kind.still ? 0 : 4) { stage.fly(nil) }
                if i == late { stage.showDock(.home) }
                if i == 12 { stage.cover(nil) }
                try await frame()
            }
            window.orderOut(nil)
        }
        try await finishWriting()
        return urls
    }

    /// For every icon style, tiles of several sizes at each moment of a landing and a departure. A sheet per
    /// moment, `tile` being the Dock's own full icon with nothing over it: every other sheet must equal it.
    public static func landings(in dir: URL) async throws -> [URL] {
        useRepositoryIcons()
        CursorHome.shared.orbVisible = true
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sides: [CGFloat] = [32, 48, 64, 80.48, 100, 128]   // Dock icons from smallest to fully magnified
        let column: CGFloat = 170
        let size = CGSize(width: column * CGFloat(sides.count), height: 190)
        var urls: [URL] = []
        let only = ProcessInfo.processInfo.environment["CLANKER_SHOT_ONLY"]
        let styles = ["Default", "Dark", "ClearLight", "ClearDark"] + ["Light", "Dark"].flatMap { t in (0..<8).map { "Tinted\(t)-\($0)" } }
        for style in styles where only.map(style.contains) ?? true {
            DockIcon.forcedStyle = style
            for voice in [false, true] {
                let root = NSView(frame: CGRect(origin: .zero, size: size))
                root.appearance = NSAppearance(named: style.contains("Dark") ? .darkAqua : .aqua)
                root.addSubview(backdrop(light: !style.contains("Dark"), size: size))
                let stages = sides.enumerated().map { i, side in
                    let clip = NSView(frame: CGRect(x: CGFloat(i) * column, y: 0, width: column, height: size.height))
                    clip.clipsToBounds = true
                    // A different fraction of a point each, as a crowded Dock has.
                    let at = 0.13 * CGFloat(i) + 0.05
                    let stage = Stage(size: CGSize(width: column, height: 800),
                                      tile: CGRect(x: 14 + at, y: 14, width: side + 4, height: side + 20), controller(voice: voice))
                    clip.addSubview(stage)
                    root.addSubview(clip)
                    return stage
                }
                let window = window(root), filter = try await filter(window)
                stages.forEach { $0.showDock(.home); $0.fly(0) }
                try await Task.sleep(for: .milliseconds(500))
                let moments: [(String, (Stage) -> Void)] = [
                    ("tile", { $0.showDock(.home); $0.cover(nil); $0.fly(nil) }),
                    ("leaving_dock_late", { $0.fly(0); $0.cover(.out) }),
                    ("leaving", { $0.showDock(.out) }),
                    ("last_flying_frame", { $0.cover(nil); $0.showDock(voice ? .stop : .out) }),
                    ("covered", { $0.cover(.home, above: true) }),
                    ("composer_gone", { $0.fly(nil) }),
                    ("dock_updated", { $0.showDock(.home) }),
                    ("cover_gone", { $0.cover(nil) }),
                ]
                for (name, set) in moments {
                    stages.forEach(set)
                    let url = dir.appendingPathComponent("\(style)_\(voice ? "voice" : "typed")_\(name).png")
                    try await shoot(filter, size, to: url)
                    urls.append(url)
                }
                window.orderOut(nil)
            }
        }
        try await finishWriting()
        return urls
    }
}

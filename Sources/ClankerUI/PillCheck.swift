import AppKit
import ClankerCore
import SwiftUI

/// The composer's own window, clear as it is in use and under the desktop picture, taken through opening,
/// the mic and the Dock. Says where a click would land and whether the orb is drawn and moving.
@MainActor
public enum PillCheck {
    /// The real controller, opened from the Dock and spoken to, with sound levels arriving as they do in use.
    public static func run(in dir: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        DockIcon.folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/DockStates")
        let screen = NSScreen.screens[0].frame
        ComposerPanelController.rehearsal = (LiveDesignShots.hiddenLevel, CGRect(x: screen.midX + 640.13, y: 5, width: 84.48, height: 100.48), .zero)
        let c = LiveCompanionController(deltaIntervalMS: 0), composer = ComposerPanelController(controller: c)
        var urls: [URL] = [], talking = false
        let meter = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard c.voiceState == .listening else { return }
                c.meter(level: talking ? .random(in: 0.1...0.7) : .random(in: 0...0.05), bands: (0..<8).map { _ in .random(in: 0...(talking ? 1 : 0.05)) }, speaking: talking)
            }
        }
        defer { meter.invalidate() }
        func shot(_ name: String) throws {
            guard let panel = composer.panel else { return }
            let url = dir.appendingPathComponent("\(name).png"), p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(panel.windowNumber)", url.path]
            try p.run(); p.waitUntilExit()
            print(name, "visible", panel.isVisible, "progress", composer.flight.progress, "orbVisible", CursorHome.shared.orbVisible, "home", CursorHome.shared.isHome, "voice", c.voiceState)
            urls.append(url)
        }
        func wait(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }
        func voice(_ on: Bool) { talking = false; c.voiceState = on ? .listening : .off; c.isCompactVoiceMode = on }
        func timed(_ name: String, _ work: () -> Void) { let t = CACurrentMediaTime(); work(); print(name, "took", Int((CACurrentMediaTime() - t) * 1000), "ms") }
        func cpu() -> Double { var u = rusage(); getrusage(RUSAGE_SELF, &u); return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6 }
        func load(_ name: String) async throws {
            if ProcessInfo.processInfo.environment["PROFILE"].map(name.contains) == true {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                p.arguments = ["\(getpid())", "3", "-file", dir.appendingPathComponent("profile.txt").path]; try p.run()
            }
            let c0 = cpu(); try await wait(4000); print(name, "processor", String(format: "%.1f%%", (cpu() - c0) / 4 * 100)) }
        func caught() -> Int { map(composer).filter { $0 == "#" }.count }
        let tile = ComposerPanelController.rehearsal!.tile
        timed("first open") { composer.show() }
        try await wait(1500); try shot("1_opened"); print("typed\n" + map(composer))
        try await load("typed, idle,")
        if let f = composer.panel?.frame { ComposerPanelController.rehearsal?.pointer = CGPoint(x: f.midX + 125, y: f.maxY - 41) }
        try await wait(500); try shot("1b_hovering")
        voice(true); try await wait(60); try shot("2_voice_first"); try await wait(1100); try shot("2_voice"); print("voice catches", caught(), "of 1080")
        talking = true; c.liveTranscript = "open the notes app and"; try await wait(900); try shot("3_speaking")
        try await load("someone talking,")
        talking = false; c.liveTranscript = ""; c.isSessionRunning = true; try await wait(1200); try shot("4_working")
        c.isSessionRunning = false; try await wait(800); try shot("5_done")
        try await load("listening, quiet,")
        // Home, with the pointer on the tile, as when the tile is clicked.
        ComposerPanelController.rehearsal?.pointer = CGPoint(x: tile.midX, y: tile.midY)
        timed("close") { composer.hide() }
        try await wait(900); try shot("6_landed"); voice(false)
        try await load("in the Dock,")
        timed("open again") { composer.show() }
        try await wait(1200); print("typed again catches", caught(), "of 1080")
        print(map(composer).split(separator: "\n").prefix(4).joined(separator: "\n"))
        try shot("6b_open_again")
        // A graphics fault: nothing the orb draws arrives, and its picture is gone.
        OrbRenderer.broken = true
        voice(true); try await wait(3500); try shot("7_drawing_broken")
        OrbRenderer.broken = false; try await wait(3500); try shot("8_drawing_back")
        return urls
    }

    /// Walks the pointer over the window: # where it would take a click, . where the click goes through.
    /// 20 points a cell.
    static func map(_ composer: ComposerPanelController) -> String {
        guard let panel = composer.panel, let was = ComposerPanelController.rehearsal?.pointer else { return "" }
        defer { ComposerPanelController.rehearsal?.pointer = was; composer.catchPointer() }
        return stride(from: panel.frame.maxY - 10, to: panel.frame.minY, by: -20).map { y in
            stride(from: panel.frame.minX + 10, to: panel.frame.maxX, by: 20).map { x in
                ComposerPanelController.rehearsal?.pointer = CGPoint(x: x, y: y)
                composer.catchPointer()
                return panel.ignoresMouseEvents ? "." : "#"
            }.joined()
        }.joined(separator: "\n")
    }

    /// Whether the window server would give the composer a click at a point, or nil without a window server.
    static func serverGives(_ panel: NSWindow, clickAt point: CGPoint) -> Bool? {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let ids = all.compactMap { $0[kCGWindowNumber as String] as? Int }
        guard let at = ids.firstIndex(of: panel.windowNumber) else { return nil }
        return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: at > 0 ? ids[at - 1] : 0) == panel.windowNumber
    }
}

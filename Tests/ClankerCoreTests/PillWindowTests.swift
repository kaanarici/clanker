import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// The real composer under the desktop picture, with a spot of its own for the Dock's tile.
@MainActor
func rehearsedComposer(_ controller: LiveCompanionController? = nil) -> ComposerPanelController {
    // The app has one composer. One left over from an earlier test would answer the same requests for the keyboard.
    for old in NSApplication.shared.windows where old is NonActivatingComposerPanel {
        old.contentView = nil
        old.close()
    }
    let screen = NSScreen.screens.first?.frame ?? .zero
    ComposerPanelController.rehearsal = (AppDisplay.hiddenLevel, CGRect(x: screen.midX + 300, y: 5, width: 84, height: 100), .zero)
    DockIcon.folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/DockStates").standardizedFileURL
    let composer = ComposerPanelController(controller: controller ?? LiveCompanionController(deltaIntervalMS: 0))
    composer.flightScale = 0.02
    composer.refocusIntervalMS = 20
    return composer
}

@MainActor
final class PillWindowTests: XCTestCase {
    override func tearDown() async throws {
        OrbRenderer.broken = false
        ComposerPanelController.rehearsal = nil
    }

    /// Whether the window server would give the composer a click at a point, or nil without a window server.
    private func serverGives(_ panel: NSWindow, clickAt point: CGPoint) -> Bool? {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let ids = all.compactMap { $0[kCGWindowNumber as String] as? Int }
        guard let at = ids.firstIndex(of: panel.windowNumber) else { return nil }
        return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: at > 0 ? ids[at - 1] : 0) == panel.windowNumber
    }

    /// Lets the real display link and timers run until something is so.
    private func run(upTo seconds: Double = 8, until done: () -> Bool) { runMainLoop(upTo: seconds, until: done) }

    /// What is drawn takes clicks, all of it, and nothing else does: not the empty space under it, which goes to
    /// the app underneath, however often it has been to the Dock and back, typed or with the mic.
    func testOnlyWhatIsDrawnTakesClicks() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), composer = rehearsedComposer(c)
        func at(_ dx: CGFloat, _ down: CGFloat) throws -> (own: Bool, server: Bool?) {
            let panel = try XCTUnwrap(composer.panel), p = CGPoint(x: panel.frame.midX + dx, y: panel.frame.maxY - down)
            ComposerPanelController.rehearsal?.pointer = p
            composer.catchPointer()
            let own = !panel.ignoresMouseEvents
            // The window server hears a few milliseconds later.
            run(upTo: 0.5) { serverGives(panel, clickAt: p) == own }
            return (own, serverGives(panel, clickAt: p))
        }
        func check(_ spots: [(CGFloat, CGFloat, Bool)], _ when: String) throws {
            for (dx, down, takes) in spots {
                let got = try at(dx, down)
                XCTAssertEqual(got.own, takes, "\(when), \(dx) across, \(down) down")
                if let server = got.server { XCTAssertEqual(server, takes, "\(when), \(dx) across, \(down) down, in the window server") }
            }
        }
        let below: [(CGFloat, CGFloat, Bool)] = [(0, 100, false), (0, 300, false), (-140, 580, false), (300, 41, false)]
        for trip in 1...2 {
            composer.show()
            run { composer.flight.progress == 1 && composer.flight.parts.values.contains { $0.width > 280 } }
            try check([(-140, 41, true), (0, 41, true), (125, 41, true)] + below, "typed, trip \(trip)")
            c.voiceState = .listening
            c.isCompactVoiceMode = true
            run { composer.flight.parts.count >= 2 && composer.flight.parts.values.allSatisfy { $0.width < 150 } }
            try check([(0, 41, true), (0, 71, true), (-140, 41, false), (125, 41, false)] + below, "listening, trip \(trip)")
            c.voiceState = .off
            c.isCompactVoiceMode = false
            composer.hide()
            run { composer.panel?.isVisible == false }
        }
    }

    /// The cards under the pill are pressed too: the approval, a problem's banner and the opened editor.
    func testCardsAndTheEditorTakeClicks() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), composer = rehearsedComposer(c)
        composer.show()
        run { composer.flight.progress == 1 && !composer.flight.parts.isEmpty }
        let panel = try XCTUnwrap(composer.panel)
        func takes(_ down: CGFloat) -> Bool {
            ComposerPanelController.rehearsal?.pointer = CGPoint(x: panel.frame.midX, y: panel.frame.maxY - down)
            composer.catchPointer()
            return !panel.ignoresMouseEvents
        }
        XCTAssertFalse(takes(100))
        c.issue = LiveIssue(.microphoneOff)
        run { takes(100) }
        XCTAssertTrue(takes(100), "the banner")
        c.issue = nil
        run { !takes(100) }
        XCTAssertFalse(takes(100), "gone with the banner")
        c.clearOverlay()
        c.submitOrSteerPrompt("Send report externally")
        run { c.pendingReview != nil && takes(130) }
        XCTAssertNotNil(c.pendingReview)
        XCTAssertTrue(takes(130), "the approval card")
        c.stopSession()
        run { !takes(130) }
        XCTAssertFalse(takes(130))
        NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: true)
        run { takes(200) }
        XCTAssertTrue(takes(200), "the editor")
    }

    /// The tile changes only under an orb that is already on screen. Told any earlier, the Dock can show its
    /// arrow before there is an orb over it.
    func testTheDockIsToldOnceTheOrbIsDrawn() throws {
        let composer = rehearsedComposer()
        composer.flightScale = 0.15
        DockIcon.set(.home)
        composer.show()
        XCTAssertEqual(composer.panel?.isVisible, true)
        XCTAssertEqual(DockIcon.told, .home, "still the full icon while the orb is only just asked for")
        run { DockIcon.told != .home }
        XCTAssertEqual(DockIcon.told, .out)
        XCTAssertLessThan(composer.flight.progress, 0.05, "and it hasn't left without it")
        run { composer.flight.progress == 1 }
        composer.hide()
        run { DockIcon.told == .home }
        XCTAssertEqual(composer.flight.progress, 0, "full again only when the orb is home")
    }

    /// The cover waits for a Dock that is slow to answer, as on a Mac short of processor or memory.
    func testTheCoverWaitsForAStarvedDock() {
        let hold = DockHold(now: 10, answers: 100)
        XCTAssertFalse(hold.isOver(now: 10.4, answers: 400), "never in a blink")
        XCTAssertTrue(hold.isOver(now: 11.1, answers: 100 + DockHold.answersNeeded))
        XCTAssertFalse(hold.isOver(now: 13, answers: 103), "the Dock has hardly answered")
        XCTAssertTrue(hold.isOver(now: 18.1, answers: 100), "but not for ever")
    }

    func testTheCloseButtonStaysOutOfTheDock() throws {
        let composer = rehearsedComposer()
        composer.show()
        run { composer.flight.progress == 1 }
        let frame = try XCTUnwrap(composer.panel?.frame), tile = try XCTUnwrap(ComposerPanelController.rehearsal?.tile)
        ComposerPanelController.rehearsal?.pointer = CGPoint(x: frame.midX, y: frame.maxY - 41)
        run { composer.flight.hovering }
        XCTAssertTrue(composer.flight.hovering)
        // Hold a mid-flight frame under the pointer long enough for the real hover timer to run.
        // The accelerated round trip below can finish between ticks.
        composer.flight.progress = 0.5
        run { !composer.flight.hovering }
        XCTAssertFalse(composer.flight.hovering)
        composer.flight.progress = 1
        run { composer.flight.hovering }
        XCTAssertTrue(composer.flight.hovering)
        // The tile is clicked, so the pointer is right where the orb lands.
        ComposerPanelController.rehearsal?.pointer = CGPoint(x: tile.midX, y: tile.midY)
        run { !composer.flight.hovering }
        var shown = false
        let watch = composer.flight.$hovering.sink { shown = shown || $0 }
        composer.hide()
        run { composer.panel?.isVisible == false }
        composer.show()
        run { composer.flight.progress > 0.5 }
        watch.cancel()
        XCTAssertFalse(shown)
    }

    /// Whatever happens to the drawing of the moving orb, there is an orb.
    func testThereIsAlwaysAnOrb() throws {
        OrbRenderer.broken = true
        _ = NSApplication.shared
        var orb = LuminousVoiceOrbView(size: 46, animated: true, bare: true)
        orb.colourOnly = true
        let host = NSHostingView(rootView: orb)
        host.frame = CGRect(x: 0, y: 0, width: 46, height: 46)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 120, y: 160), size: host.frame.size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = AppDisplay.hiddenLevel
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        var middle: NSColor?
        run(upTo: 0.6) {
            guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: picture)
            guard let c = picture.colorAt(x: picture.pixelsWide / 2, y: picture.pixelsHigh / 2),
                  c.alphaComponent > 0.5 else { return false }
            middle = c
            return true
        }
        let color = try XCTUnwrap(middle)
        XCTAssertGreaterThan(color.alphaComponent, 0.5)
        XCTAssertGreaterThan(color.blueComponent, color.redComponent)
    }

    /// Listening to a quiet room costs next to nothing, and a voice still shows at once.
    func testSilenceDoesNotRedrawThePill() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        var redraws = 0
        let watch = c.objectWillChange.sink { redraws += 1 }
        defer { watch.cancel() }
        let bands = [Float](repeating: 0.02, count: 8)
        for i in 0..<500 { c.meter(level: 0.03, bands: bands, speaking: false, now: Double(i) * 0.02) }
        XCTAssertEqual(redraws, 0)
        c.meter(level: 0.6, bands: bands, speaking: true, now: 10.001)
        XCTAssertTrue(c.isUserSpeaking)
        XCTAssertEqual(c.voiceLevel, 0.6)
        c.meter(level: 0.5, bands: bands, speaking: false, now: 10.002)
        XCTAssertFalse(c.isUserSpeaking, "the end of speech is never held back")
        for i in 0..<20 { c.meter(level: 0.01, bands: bands, speaking: false, now: 10.1 + Double(i) * 0.02) }
        XCTAssertEqual(c.voiceLevel, 0.01, "and the level comes back down")
        XCTAssertEqual(MetalOrbView(voiceLevel: 0.25, isListening: true, reduceMotion: false, colourOnly: true).framesPerSecond, 30)
        XCTAssertEqual(MetalOrbView(voiceLevel: 0.5, isListening: true, reduceMotion: false, colourOnly: true).framesPerSecond, 60)
    }

    /// The spoken line redraws while it slides and stops once it has arrived.
    func testTheSpokenLineRestsWhenItArrives() {
        let f = LineFollower()
        f.reset(to: 40)
        XCTAssertFalse(f.isSettled(at: 40))
        var t = 0.0, x: CGFloat = 0
        while !f.isSettled(at: 160), t < 5 { t += 1.0 / 60; x = f.step(toward: 160, at: t) }
        XCTAssertLessThan(t, 2)
        XCTAssertEqual(x, 160, accuracy: 0.3)
        XCTAssertFalse(f.isSettled(at: 220))
    }

    func testHostedComposerMenuCoordinatesAndRetireDraftPreservation() throws {
        _ = NSApplication.shared
        let panel = NonActivatingComposerPanel(contentRect: CGRect(x: -1800, y: 910, width: 720, height: 600),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ComposerDockView(controller: LiveCompanionController(), onHide: {}))
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        func findAnchor(_ view: NSView) -> ComposerMenuView? {
            (view as? ComposerMenuView) ?? view.subviews.lazy.compactMap(findAnchor).first
        }
        let menu = try XCTUnwrap(try XCTUnwrap(findAnchor(host)).makeMenu?())
        menu.update()
        for title in ["Settings…", "Permissions…", "Hide Composer"] { XCTAssertNotNil(menu.item(withTitle: title)) }

        let anchorPanel = NonActivatingComposerPanel(contentRect: NSRect(x: -1900, y: 900, width: 720, height: 600),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let anchor = ComposerMenuView(frame: NSRect(x: 160, y: 140, width: 400, height: 440))
        anchorPanel.contentView?.addSubview(anchor)
        XCTAssertTrue(anchor.containsMenuPoint(NSPoint(x: 360, y: 550)))
        XCTAssertTrue(anchor.containsMenuPoint(NSPoint(x: 285, y: 475)))
        XCTAssertFalse(anchor.containsMenuPoint(NSPoint(x: 30, y: 550)))
        XCTAssertFalse(anchor.containsMenuPoint(NSPoint(x: 360, y: 250)))

        let savedVisible = CursorHome.shared.orbVisible, savedCenter = CursorHome.shared.orbCenterCG
        defer { CursorHome.shared.orbVisible = savedVisible; CursorHome.shared.orbCenterCG = savedCenter }
        let controller = LiveCompanionController()
        controller.promptText = "keep my draft"
        controller.isSessionRunning = true
        CursorHome.shared.orbVisible = true
        CursorHome.shared.orbCenterCG = CGPoint(x: 640, y: 42)
        _ = controller.overlayEngine.cursorEngine.moveTo(CGPoint(x: 640, y: 42), preset: .fast)
        controller.overlayEngine.upsertLabel(id: "last", anchorCG: .zero, text: "old answer")
        controller.stepRenderClock()
        XCTAssertFalse(controller.renderSnapshot.labels.isEmpty)
        ComposerPanelController.retireComposer(controller)
        controller.stepRenderClock()
        XCTAssertFalse(controller.isSessionRunning)
        XCTAssertFalse(CursorHome.shared.orbVisible)
        XCTAssertNil(CursorHome.shared.orbCenterCG)
        XCTAssertFalse(controller.renderSnapshot.cursor.visible)
        XCTAssertTrue(controller.renderSnapshot.labels.isEmpty)
        XCTAssertEqual(controller.promptText, "keep my draft")
    }
}

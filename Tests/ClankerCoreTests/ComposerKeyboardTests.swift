import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Typing, scrolling and messages in the composer do what the person meant.
@MainActor
final class ComposerKeyboardTests: XCTestCase {
    override func tearDown() async throws { ComposerPanelController.rehearsal = nil }

    private func run(upTo seconds: Double = 6, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func open(_ c: LiveCompanionController, keyboard: Bool) throws -> (ComposerPanelController, NonActivatingComposerPanel) {
        let composer = rehearsedComposer(c)
        composer.show()
        run { composer.flight.progress == 1 }
        let panel = try XCTUnwrap(composer.panel)
        panel.keyboardOverride = keyboard
        // The app has one composer; a test before this one must not leave a second listening.
        addTeardownBlock { @MainActor in panel.contentView = nil }
        return (composer, panel)
    }

    /// Ask, watch it finish, type the next thing. No click in between.
    func testAFollowUpCanBeTypedAsSoonAsATaskIsDone() throws {
        for keyboard in [true, false] {
            let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: keyboard)
            NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
            run { panel.firstResponder is NSTextView }
            XCTAssertTrue(panel.firstResponder is NSTextView)
            // Sending lets go of the field, as leaving the window does; the running pill has none.
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            run(upTo: 2) { !(panel.firstResponder is NSTextView) }
            c.isSessionRunning = true
            run(upTo: 0.12) { false }
            XCTAssertFalse(panel.firstResponder is NSTextView)
            c.isSessionRunning = false
            run(upTo: keyboard ? 3 : 0.18) { panel.firstResponder is NSTextView }
            XCTAssertEqual(panel.firstResponder is NSTextView, keyboard, keyboard ? "the next words had nowhere to go" : "they are typing in another app")
            composer.hide()
            run { !panel.isVisible }
        }
    }

    /// A task can be over before the field has left the screen; Return with nothing to send starts none.
    func testTypingGoesOnAfterAQuickTaskAndAnEmptyReturn() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: true)
        NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
        run { panel.firstResponder is NSTextView }
        for ms in [0, 20, 60, 120] {
            c.promptText = "Look around"
            run(upTo: 0.02) { false }
            (panel.firstResponder as? NSTextView)?.insertNewline(nil)
            XCTAssertTrue(c.isSessionRunning)
            run(upTo: Double(ms) / 1000) { false }
            c.isSessionRunning = false
            run(upTo: 1) { panel.firstResponder is NSTextView }
            run(upTo: 0.1) { false }
            XCTAssertTrue(panel.firstResponder is NSTextView, "after a task of \(ms) ms the next words had nowhere to go")
        }
        (panel.firstResponder as? NSTextView)?.insertNewline(nil)
        run(upTo: 0.08) { false }   // at once, not when it comes back later
        XCTAssertTrue(panel.firstResponder is NSTextView, "Return on an empty field let go of it")
        composer.hide()
        run { !panel.isVisible }
    }

    /// A struggling Mac draws late and in jerks, or stalls just as the field comes back. The next words still need a place.
    func testTypingGoesOnAfterATaskOnAStrugglingMac() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: true)
        NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
        run { panel.firstResponder is NSTextView }
        func struggle(for seconds: Double, stalling stall: Double) {
            let started = Date()
            let end = started.addingTimeInterval(seconds)
            let minSettle = started.addingTimeInterval(0.25)
            while Date() < end {
                Thread.sleep(forTimeInterval: stall)
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
                if Date() >= minSettle, panel.firstResponder is NSTextView { break }
            }
        }
        // 0.025 s and 0.14 s bracket the 0.04 s rehearsed refocus tick from both sides.
        for (task, stall) in [(0, 0.025), (0, 0.14), (0.04, 0.025), (0.12, 0.14)] {
            c.promptText = "Look around"
            run(upTo: 0.02) { false }
            (panel.firstResponder as? NSTextView)?.insertNewline(nil)
            run(upTo: task) { false }
            c.isSessionRunning = false
            struggle(for: 0.8, stalling: stall)
            XCTAssertTrue(panel.firstResponder is NSTextView, "a \(task) s task, stalls of \(stall) s: the next words had nowhere to go")
        }
        composer.hide()
        run { !panel.isVisible }
    }

    /// Another app cuts in, while Clanker opens or later, and gives the keyboard back.
    func testTypingWorksAgainWhenTheKeyboardComesBack() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: true)
        NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
        run { panel.firstResponder is NSTextView }
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        run(upTo: 2) { !(panel.firstResponder is NSTextView) }
        XCTAssertFalse(panel.firstResponder is NSTextView)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: NSWindow())
        run(upTo: 0.12) { false }
        XCTAssertFalse(panel.firstResponder is NSTextView, "another window has the keyboard")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        run { panel.firstResponder is NSTextView }
        XCTAssertTrue(panel.firstResponder is NSTextView, "the next words had nowhere to go")
        composer.hide()
        run { !panel.isVisible }
    }

    func testAnUnsentRequestNeverOverwritesANewDraft() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: false)
        c.promptText = "The next thing"
        c.unsentText = "The old request"
        run(upTo: 0.12) { false }
        XCTAssertEqual(c.promptText, "The next thing")
        c.promptText = ""
        _ = panel.makeFirstResponder(nil)
        run(upTo: 0.12) { false }
        c.unsentText = "Another old request"
        run { !c.promptText.isEmpty }
        XCTAssertEqual(c.promptText, "Another old request")
        XCTAssertFalse(panel.firstResponder is NSTextView, "it takes no keyboard from the app they are in")
        composer.hide()
        run { !panel.isVisible }
    }

    /// Two fingers over the empty space under the bar are scrolling the page behind it.
    func testOnlyTheComposerItselfCanBeThrown() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0), (composer, panel) = try open(c, keyboard: false)
        run { composer.flight.catches(CGPoint(x: panel.frame.width / 2, y: 38)) }
        let bar = CGPoint(x: panel.frame.midX, y: panel.frame.maxY - 38), below = CGPoint(x: panel.frame.midX, y: panel.frame.maxY - 125)
        XCTAssertTrue(composer.startsThrow(at: bar, in: nil))
        XCTAssertFalse(composer.startsThrow(at: below, in: nil))
        XCTAssertFalse(composer.startsThrow(at: bar, in: NSWindow()), "over Settings, that scrolls Settings")
        composer.hide()
        run { !panel.isVisible }
    }
}

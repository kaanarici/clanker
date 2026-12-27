import AppKit
import XCTest
import SwiftUI
@testable import ClankerCore
@testable import ClankerUI

final class PermissionFlowTests: XCTestCase {
    @MainActor
    func testHostedComposerBuildsNativeMenu() throws {
        _ = NSApplication.shared
        let panel = NonActivatingComposerPanel(contentRect: CGRect(x: -1800, y: 910, width: 720, height: 600),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ComposerDockView(
            controller: LiveCompanionController(), onHide: {}))
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        func findAnchor(_ view: NSView) -> ComposerMenuView? {
            if let anchor = view as? ComposerMenuView { return anchor }
            for child in view.subviews {
                if let anchor = findAnchor(child) { return anchor }
            }
            return nil
        }
        let anchor = try XCTUnwrap(findAnchor(host))
        let menu = try XCTUnwrap(anchor.makeMenu?())
        menu.update()
        for title in ["Settings…", "Permissions…", "Hide Composer"] {
            XCTAssertNotNil(menu.item(withTitle: title))
        }
    }

    @MainActor
    func testComposerMenuUsesWindowCoordinates() {
        _ = NSApplication.shared
        let panel = NonActivatingComposerPanel(contentRect: NSRect(x: -1900, y: 900, width: 720, height: 600),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let anchor = ComposerMenuView(frame: NSRect(x: 160, y: 140, width: 400, height: 440))
        panel.contentView?.addSubview(anchor)
        XCTAssertTrue(anchor.containsMenuPoint(NSPoint(x: 360, y: 550)))
        XCTAssertTrue(anchor.containsMenuPoint(NSPoint(x: 285, y: 475)))
        XCTAssertFalse(anchor.containsMenuPoint(NSPoint(x: 30, y: 550)))
        XCTAssertFalse(anchor.containsMenuPoint(NSPoint(x: 360, y: 250)))
    }

    func testDirectSettingsRoutesAndVoiceConsent() {
        for fresh in [true, false] {
            XCTAssertEqual(PermissionKind.screen.route(undetermined: fresh), .settings("Privacy_ScreenCapture"))
            XCTAssertEqual(PermissionKind.accessibility.route(undetermined: fresh), .settings("Privacy_Accessibility"))
        }
        XCTAssertEqual(PermissionKind.microphone.route(undetermined: true), .microphone)
        XCTAssertEqual(PermissionKind.speech.route(undetermined: true), .speech)
        XCTAssertEqual(PermissionKind.microphone.route(undetermined: false), .settings("Privacy_Microphone"))
        XCTAssertEqual(PermissionKind.speech.route(undetermined: false), .settings("Privacy_SpeechRecognition"))
    }

    @MainActor func testNarrowSettingsDoesNotCoverControls() {
        let settings = CGRect(x: 50, y: 270, width: 920, height: 500)
        let screen = CGRect(x: 0, y: 0, width: 1024, height: 800)
        let placement = PermissionGuide.placement(beside: settings, card: PermissionGuide.cardSize, screens: [screen])
        let card = CGRect(origin: placement.card, size: PermissionGuide.cardSize)
        XCTAssertTrue(screen.contains(card))
        XCTAssertFalse(settings.intersects(card))
    }

    @MainActor func testRetiringComposerClearsCursorAndLabelsButPreservesDraft() {
        let savedVisible = CursorHome.shared.orbVisible
        let savedCenter = CursorHome.shared.orbCenterCG
        defer {
            CursorHome.shared.orbVisible = savedVisible
            CursorHome.shared.orbCenterCG = savedCenter
        }
        let controller = LiveCompanionController()
        controller.promptText = "keep my draft"
        controller.isSessionRunning = true
        CursorHome.shared.orbVisible = true
        CursorHome.shared.orbCenterCG = CGPoint(x: 640, y: 42)
        let engine = controller.overlayEngine
        _ = engine.cursorEngine.moveTo(CGPoint(x: 640, y: 42), preset: .fast)
        engine.upsertLabel(id: "last", anchorCG: .zero, text: "old answer")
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

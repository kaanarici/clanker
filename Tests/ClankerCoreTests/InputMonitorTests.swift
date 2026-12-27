import AppKit
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class InputMonitorTests: XCTestCase {
    /// Working alongside the user: only input that collides with the agent pauses it.
    func testOnlyCollidingInputPausesTheAgent() {
        let collides = LiveCompanionController.inputCollides
        XCTAssertFalse(collides(.pointerMove, false, 42, nil))
        XCTAssertFalse(collides(.click, false, 42, 7))
        XCTAssertFalse(collides(.keystroke, false, 42, 7))
        XCTAssertFalse(collides(.keystroke, false, nil, 7))
        XCTAssertTrue(collides(.click, false, 42, 42))
        XCTAssertTrue(collides(.keystroke, false, 42, 42))
        XCTAssertTrue(collides(.pointerMove, true, 42, nil))
        XCTAssertTrue(collides(.click, true, nil, 7))
    }

    @MainActor
    func testEscWorksEverywhereOnceAccessibilityIsAllowed() async {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber()), monitor = PhysicalInputMonitor(controller: c)
        var allowed = false
        monitor.isTrusted = { allowed }
        monitor.start()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.watchesOtherApps)
        allowed = true
        c.refreshPermissions()
        XCTAssertTrue(monitor.watchesOtherApps, "no relaunch needed")
    }

    /// Filling in a form elsewhere while a card is up: Tab goes to the next field, not to "yes, send it".
    @MainActor
    func testTabApprovesOnlyOnceTheTypingHasStopped() async {
        let c = LiveCompanionController()
        let monitor = PhysicalInputMonitor(controller: c)
        XCTAssertEqual(monitor.typingPause, .seconds(1.5))
        monitor.typingPause = .milliseconds(80)
        monitor.start()
        defer { monitor.stop(); c.stopSession() }
        c.overlayEngine.presentConfirm(id: "send", anchorCG: .zero, text: "Send", durationMS: 30_000)
        c.redrawOverlay()
        let armed = await waitUntil { monitor.tabAnswersCard }
        XCTAssertTrue(armed, "Tab answers at once when nobody is typing")
        monitor.personTyped()
        XCTAssertFalse(monitor.tabAnswersCard)
        let again = await waitUntil(3) { monitor.tabAnswersCard }
        XCTAssertTrue(again)
        c.overlayEngine.resolveConfirm(approved: false)
        c.redrawOverlay()
        let released = await waitUntil { !monitor.tabAnswersCard }
        XCTAssertTrue(released)
    }

    func testSensitiveFieldLabelMatchesCredentialPatternsAndConfusables() {
        for blocked in ["Password", "Credit Card Number", "Credit\nCard", "API\tKey", "Enter PIN", "Enter\nPIN",
                        "CVV", "API Key", "Recovery Phrase", "2FA", "TOTP code", "pass\u{00AD}word",
                        "Раsswоrd", "p\u{200B}ass\u{202E}word", "ΑΡI\u{FEFF}  Κey"] {
            XCTAssertTrue(SystemOverlayKeyboard.isSensitiveFieldLabel(blocked), blocked)
        }
        for safe in ["Search", "Document Title", "Pin to top", "Shipping address"] {
            XCTAssertFalse(SystemOverlayKeyboard.isSensitiveFieldLabel(safe), safe)
        }
    }

    @MainActor
    func testEscInterruptsActiveHelpersAndRequiredPermissionsExcludeVoice() {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        let monitor = PhysicalInputMonitor(controller: c)
        XCTAssertFalse(monitor.hasInterruptibleWork)
        c.activeHelpers = [HelperSummary(id: "h1", name: "Flights", task: "Searching", color: .teal, phase: .acting)]
        XCTAssertTrue(monitor.hasInterruptibleWork)
        c.activeHelpers = [HelperSummary(id: "h1", name: "Flights", task: "Searching", color: .teal, phase: .done)]
        XCTAssertFalse(monitor.hasInterruptibleWork, "fading .done helpers must not swallow Esc")
        c.activeHelpers = []
        XCTAssertFalse(monitor.hasInterruptibleWork)

        let desktopOnly: (PermissionKind) -> PermissionSource.Status = { kind in
            (kind == .screen || kind == .accessibility) ? .granted : .off
        }
        XCTAssertTrue(PermissionsWindowController.requiredGranted(status: desktopOnly))
        XCTAssertFalse(PermissionsWindowController.allGranted(status: desktopOnly))
        XCTAssertFalse(PermissionsWindowController.requiredGranted { $0 == .screen ? .granted : .off })
    }
}

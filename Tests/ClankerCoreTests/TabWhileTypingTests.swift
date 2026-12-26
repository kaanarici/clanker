import XCTest
@testable import ClankerCore
@testable import ClankerUI

@MainActor
final class TabWhileTypingTests: XCTestCase {
    /// Filling in a form elsewhere while a card is up: Tab goes to the next field, not to "yes, send it".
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
}

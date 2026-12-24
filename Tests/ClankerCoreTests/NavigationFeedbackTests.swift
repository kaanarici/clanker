import XCTest
@testable import ClankerCore

@MainActor
final class NavigationFeedbackTests: XCTestCase {
    func testUnverifiedLocalInputIsReportedWithoutSendingItAgain() async {
        for kind in [CommandKind.hotkey, .scroll] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "nav"
            let receipt = ComputahActionReceipt(ok: true, commandID: "nav", toolCallID: "nav", method: "act",
                                                elapsedMS: 5, refusalCode: "suspected_noop", effectKind: "suspected_noop")
            let receipts = c.receipts()
            await c.replyWithScreen(receipt, callID: "nav", epoch: c.coordinator.stateEpoch, kind: kind.rawValue)
            XCTAssertFalse(c.isSessionRunning)
            XCTAssertNil(c.instantCallID)
            XCTAssertNil(c.actionTail)
            XCTAssertNotNil(c.lastProblem)
            XCTAssertNotNil(c.issue)
            XCTAssertEqual(c.issue?.title, c.lastProblem)
            XCTAssertEqual(receipts.get(), [receipt])
        }
    }

    func testNoNoticeForVerifiedOrVisiblyChangedInputAndNoDisplacedWarnings() async {
        for (effect, changed, warning) in [("confirmed", false, false), ("suspected_noop", true, false), ("suspected_noop", false, true)] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "nav"
            if warning { c.issue = LiveIssue(.limitReached) }
            let r = ComputahActionReceipt(ok: true, commandID: "nav", toolCallID: "nav", method: "act", elapsedMS: 1, effectKind: effect)
            await c.replyWithScreen(r, callID: "nav", epoch: c.coordinator.stateEpoch, kind: "scroll", observedChange: changed)
            XCTAssertEqual(c.issue?.kind, warning ? .limitReached : nil)
            XCTAssertEqual(c.lastProblem != nil, warning)
        }
    }
}

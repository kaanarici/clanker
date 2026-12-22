import XCTest
@testable import ClankerCore

@MainActor
final class ActionIntentTests: XCTestCase {
    func testAnUntargetedShortcutCannotBeApprovedByClickingTheScreenCenter() async throws {
        let controller = LiveCompanionController()
        defer { controller.stopSession() }
        let obs = controller.publishFreshFixtureObservation()
        controller.handleIncomingUpdate(CommandUpdate(
            sequenceID: 1, commandID: "quit", op: .ready, kind: .hotkey, sourceFrameID: obs.frameID,
            payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: "quit")
        ))
        for _ in 0..<100 where controller.activeConfirm == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let prompt = try XCTUnwrap(controller.activeConfirm)
        XCTAssertTrue(prompt.label.contains("Quit"))
        XCTAssertFalse(controller.handleConfirmClick(atCGPoint: prompt.anchorCG))
        XCTAssertTrue(controller.handleConfirmTabKey())
    }

    func testAbandonedStepCannotBeChargedToNextTurn() {
        let controller = LiveCompanionController()
        var old = StepTiming(kind: "wait", actionMS: 6000, doneNS: 1)
        old.sentNS = 2
        controller.pendingStep = old
        controller.stopSession()
        XCTAssertNil(controller.pendingStep)
    }
}

import XCTest
@testable import ClankerCore

final class OverlayKeyPolicyTests: XCTestCase {
    @MainActor
    func testTheWholeRunIsCheckedBeforeAnyOverlayDelivery() async {
        let observation = LiveCompanionController().publishFreshFixtureObservation()
        var delivered: [String] = []
        SystemOverlayKeyboard.testOverride = { action, _ in
            delivered.append(action.payload.hotkeyChord ?? "")
            return ComputahActionReceipt(ok: true, commandID: action.commandID, toolCallID: action.toolCallID,
                                         method: "hotkey", elapsedMS: 0)
        }
        defer { SystemOverlayKeyboard.testOverride = nil }
        func deliver(_ run: String) async -> ComputahActionReceipt {
            let action = ValidatedActionProposal(commandID: "overlay", toolCallID: "keys", kind: .hotkey,
                sourceObservation: observation, validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                payload: CommandPayload(hotkeyChord: run), targetPointCG: nil, approvedByReview: nil)
            return await SystemOverlayKeyboard.deliver(proposal: action, expectedPID: 41,
                                                       startNS: LiveClock.monotonicNanoseconds(), focusedPIDProvider: { 41 })
        }
        for run in ["cmd+tab", "ctrl+cmd+Q", "shift+command+q", "alt+shift+cmd+q",
                    "command+option+esc", "cmd+space", "control+opt+delete", "ctrl+alt+forwarddelete",
                    "cmd+shift+backspace", "shift+cmd+forwarddelete", "meta+opt+delete",
                    "down,option+shift+command+delete,return"] {
            let result = await deliver(run)
            XCTAssertEqual(result.refusalCode, "blocked_key_chord", run)
        }
        let invalid = await deliver("down,invalidkey")
        XCTAssertEqual(invalid.refusalCode, "invalid_action")
        let allowed = await deliver("cmd+a,backspace,down,return")
        XCTAssertTrue(allowed.ok)
        XCTAssertEqual(delivered, ["cmd+a,backspace,down,return"])
    }

    @MainActor
    func testReviewCannotOverrideTheOverlayBlockList() async throws {
        let controller = LiveCompanionController()
        let observation = controller.publishFreshFixtureObservation()
        let session = controller.coordinator
        let outcome = session.ingest(CommandUpdate(sequenceID: 1, commandID: "force-quit",
            op: .ready, kind: .hotkey, sourceFrameID: observation.frameID,
            payload: CommandPayload(hotkeyChord: "cmd+opt+esc")), liveObservation: observation)
        guard case .reviewRequired = outcome else { return XCTFail("Expected a review before delivery") }
        let reviewed = try session.resolvePendingReview(decision: .approved).get()
        SystemOverlayKeyboard.testOverride = { action, _ in
            XCTFail("A blocked shortcut reached the overlay")
            return ComputahActionReceipt(ok: true, commandID: action.commandID, toolCallID: action.toolCallID,
                                         method: "hotkey", elapsedMS: 0)
        }
        defer { SystemOverlayKeyboard.testOverride = nil }
        let result = await SystemOverlayKeyboard.deliver(proposal: reviewed, expectedPID: 41,
            startNS: LiveClock.monotonicNanoseconds(), focusedPIDProvider: { 41 })
        XCTAssertEqual(result.refusalCode, "blocked_key_chord")
    }

    @MainActor
    func testQuitAndCloseVariantsStillRequireReviewBeforeRouting() {
        let controller = LiveCompanionController()
        let observation = controller.publishFreshFixtureObservation()
        let session = controller.coordinator
        for (index, chord) in ["command\t+q", "down,cmd+\tw", "left,super_l+q", "win+w",
                               "shift_r+super_r+d", "alt_l+cmd+esc"].enumerated() {
            let outcome = session.ingest(CommandUpdate(sequenceID: UInt64(index + 1), commandID: "key-\(index)",
                op: .ready, kind: .hotkey, sourceFrameID: observation.frameID,
                payload: CommandPayload(hotkeyChord: chord)), liveObservation: observation)
            guard case .reviewRequired = outcome else { XCTFail("Missing review for \(chord)"); continue }
            _ = session.resolvePendingReview(decision: .denied)
        }
    }
}

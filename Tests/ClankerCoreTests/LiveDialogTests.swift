import AppKit
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// A dialog blocks the work: it waits for the person to close it, and goes on only then.
@MainActor
final class LiveDialogTests: LiveTestCase {
    nonisolated private static let sheet = Win(id: 31, pid: notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 320, height: 260))

    /// A task whose click a sheet in front of Notes refused, and that now waits. The box it returns closes the sheet.
    private func blocked(task: String = "Review the pictures", code: String = "covered_target", tryParent: Bool = false, setUp: () -> Void = {}) async throws -> TestBox<Set<Int>> {
        let closed = TestBox(Set<Int>())
        try await recovering(driver([Self.sheet, Self.notes], closed: closed) { _, _ in ["effect": "refused", "code": code, "reason": "blocked"] })
        ctrl.userIdleSeconds = { 3 }
        ctrl.systemFocusedPID = { UInt32(Self.sheet.pid) }
        setUp()
        await start(task)
        try await call("busy", "click", at(400, 350))
        if tryParent {
            let parent = try await call("parent", "click", at(140, 130))
            XCTAssertEqual(parent.refusalCode, "covered_target")
        }
        adapter.playReply("finished", [])
        await expect { ctrl.waitingForDialog }
        ctrl.systemWindowAt = { _ in Self.sheet.info }
        return closed
    }

    func testBackgroundSheetRefusalWaitsWithoutTakingFocusOrReplaying() async throws {
        let closed = try await blocked(code: "background_unavailable") {
            ctrl.preferences.preferForegroundControl = false
            ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
            ctrl.movePointer = { _ in XCTFail("Background delivery moved the pointer") }
        }
        let before = turns.count
        ctrl.systemFocusedPID = { UInt32(Self.sheet.pid) }
        ctrl.dialogClick(at: CGPoint(x: 400, y: 350))
        closed.set([Self.sheet.id])
        await expect { turns.count > before }
        XCTAssertEqual(turns.count, before + 1)
        XCTAssertEqual(acts.map(\.mode), ["background"])
        XCTAssertFalse(methods.contains("foreground"))
    }

    func testDialogDismissalResumesOnlyAfterTheOriginalWindowReturns() async throws {
        let closed = try await blocked(task: "Organize the pictures") { ctrl.takeoverQuietSeconds = 0.01 }
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(6_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection)
        XCTAssertTrue(ctrl.isSessionRunning)
        let before = turns.count
        let deliveries = acts.count
        ctrl.dialogClick(at: CGPoint(x: 110, y: 110))
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(turns.count, before, "A click with the sheet still present is not clearance")
        func windowReads() -> Int { methods.filter { $0 == "windows" }.count }
        let reads = windowReads()
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        await expect { windowReads() > reads }
        try await Task.sleep(for: .milliseconds(40))
        closed.set([Self.sheet.id])
        ctrl.systemWindowAt = { _ in Self.notes.info }
        await expect(2) { turns.count > before }
        XCTAssertEqual(turns.count, before + 1)
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, Self.notes.info.windowID)
        XCTAssertTrue(sentTexts.last?.contains("Organize the pictures") == true)
        XCTAssertTrue(Self.contentTypes(try XCTUnwrap(turns.last)).contains("input_image"))
        XCTAssertEqual(acts.count, deliveries, "Never replay a click after the person dismissed the dialog")
    }

    func testDialogRecoveryCannotReviveStoppedWorkOrFollowADifferentWindow() async throws {
        let closed = try await blocked()
        let count = turns.count
        let point = CGPoint(x: 405, y: 355)
        ctrl.systemWindowAt = { _ in Self.mail.info }
        ctrl.dialogClick(at: point)
        closed.set([Self.sheet.id])
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(turns.count, count)
        ctrl.systemWindowAt = { _ in Self.notes.info }
        ctrl.dialogClick(at: point)
        ctrl.triggerPhysicalTakeover(reason: .escapeKey)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(ctrl.waitingForDialog)
        XCTAssertEqual(turns.count, count)
    }

    func testDialogStillBlocksARefusedClickOnItsParent() async throws {
        let closed = try await blocked(tryParent: true)
        let count = turns.count
        ctrl.systemWindowAt = { _ in Self.sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([Self.sheet.id])
        await expect { turns.count > count }
        XCTAssertEqual(turns.count, count + 1)
    }

    func testDialogReturnRequiresFocusThenVerifiedDismissal() async throws {
        XCTAssertTrue(PhysicalInputMonitor.isDialogReturn(keyCode: 36, flags: []))
        XCTAssertTrue(PhysicalInputMonitor.isDialogReturn(keyCode: 76, flags: [.numericPad, .function]))
        for flag in [NSEvent.ModifierFlags.command, .option, .shift, .control] {
            XCTAssertFalse(PhysicalInputMonitor.isDialogReturn(keyCode: 36, flags: flag))
        }
        XCTAssertFalse(PhysicalInputMonitor.isDialogReturn(keyCode: 53, flags: []))
        let closed = try await blocked()
        let count = turns.count
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemFrontWindow = { _ in Self.sheet.info }
        ctrl.dialogReturn()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemFocusedPID = { UInt32(Self.sheet.pid) }
        ctrl.systemFrontWindow = { _ in Self.notes.info }
        ctrl.dialogReturn()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemFrontWindow = { _ in Self.sheet.info }
        ctrl.dialogReturn()
        await ctrl.dialogCheck?.value
        XCTAssertEqual(turns.count, count, "Return can merely change a field")
        ctrl.dialogReturn()
        closed.set([Self.sheet.id])
        ctrl.systemFrontWindow = { _ in Self.notes.info }
        await expect { turns.count > count }
        XCTAssertEqual(turns.count, count + 1)
        XCTAssertTrue(sentTexts.last?.contains("Do not replay") == true)
    }

    func testDialogWaitSurvivesDisplayChangesAndTracksTheActualSheet() async throws {
        let closed = try await blocked()
        let count = turns.count
        ctrl.handleDisplayReconfiguration()
        XCTAssertTrue(ctrl.waitingForDialog)
        let expanded = Win(id: 31, pid: Self.sheet.pid, title: "Print", rect: CGRect(x: 280, y: 200, width: 560, height: 420))
        ctrl.systemWindowAt = { _ in expanded.info }
        ctrl.dialogClick(at: CGPoint(x: 770, y: 570))
        closed.set([Self.sheet.id])
        await expect { turns.count > count }
        XCTAssertEqual(turns.count, count + 1)
        XCTAssertFalse(ctrl.waitingForDialog)
    }

    func testDialogMovingBeforeDismissalRefreshesTheParentHitArea() async throws {
        let closed = try await blocked()
        let count = turns.count
        let moved = Win(id: Self.sheet.id, pid: Self.sheet.pid, title: "Print", rect: CGRect(x: 120, y: 160, width: 280, height: 200))
        ctrl.systemFrontWindow = { _ in moved.info }
        ctrl.handleDisplayReconfiguration()
        await expect { ctrl.dialogBlock?.window.bounds.cgRect == moved.rect }
        ctrl.systemWindowAt = { _ in Self.notes.info }
        ctrl.dialogClick(at: CGPoint(x: 560, y: 400))
        XCTAssertNil(ctrl.dialogCheck, "The old sheet area is stale")
        closed.set([Self.sheet.id])
        ctrl.dialogClick(at: CGPoint(x: 150, y: 200))
        await expect { turns.count > count }
    }

    func testNewRequestDuringDialogReplacesActiveGoal() async throws {
        _ = try await blocked()
        let count = turns.count
        ctrl.submitOrSteerPrompt("Open Safari")
        await expect { turns.count > count }
        XCTAssertEqual(ctrl.taskText, "Open Safari")
        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.resumeTaskText, "Open Safari")
    }

    func testDialogFollowUpKeepsGoalForReconnect() async throws {
        _ = try await blocked()
        let count = turns.count
        ctrl.submitOrSteerPrompt("Only the favorites")
        await expect { turns.count > count }
        XCTAssertFalse(ctrl.waitingForDialog)
        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.resumeTaskText, "Only the favorites")
        let before = turns.count
        ctrl.networkPathChanged(online: true)
        await waitForAnotherTurn(after: before)
        let text = try XCTUnwrap(sentTexts.last)
        XCTAssertTrue(text.contains("Prior request for context only: Review the pictures"))
        XCTAssertTrue(text.contains("Do not resume it"))
        let taskLines = text.split(separator: "\n").filter { $0.hasPrefix("The task:") }
        XCTAssertEqual(taskLines, ["The task: Only the favorites"])
        XCTAssertNil(ctrl.priorDialogContext, "said once")
        ctrl.priorDialogContext = "Previous task"
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        XCTAssertNil(ctrl.priorDialogContext)
    }

    func testPendingDismissalSurvivesDisplayChangeExactlyOnce() async throws {
        let closed = try await blocked()
        let count = turns.count
        ctrl.systemWindowAt = { _ in Self.sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([Self.sheet.id])
        ctrl.handleDisplayReconfiguration()
        ctrl.handleDisplayReconfiguration()
        await expect { turns.count > count }
        XCTAssertEqual(turns.count, count + 1)
        XCTAssertFalse(ctrl.waitingForDialog)
    }

    func testDisplayChangeDoesNotCreateADismissalOrOutliveStop() async throws {
        let closed = try await blocked()
        let count = turns.count
        ctrl.handleDisplayReconfiguration()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemWindowAt = { _ in Self.sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([Self.sheet.id])
        ctrl.handleDisplayReconfiguration()
        let pending = ctrl.dialogCheck
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        await pending?.value
        XCTAssertEqual(turns.count, count)
        XCTAssertFalse(ctrl.waitingForDialog)
    }
}

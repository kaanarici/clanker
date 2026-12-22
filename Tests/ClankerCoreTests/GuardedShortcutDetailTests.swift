import XCTest
@testable import ClankerCore

@MainActor
final class GuardedShortcutDetailTests: XCTestCase {
    private func present(_ keys: String, detail: String?) async throws -> LiveCompanionController {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        let ctx = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                              ns: c.coordinator.connectionNamespace, obs: obs)
        var stream = ToolCallStream()
        var args = ["keys": keys]
        args["review"] = detail
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let id = "keyboard"
        var updates = stream.begin(itemID: id, callID: id, tool: .key, responseID: "reply", context: ctx)
        updates += stream.ingest(itemID: id, delta: wire)
        updates += stream.finish(try XCTUnwrap(stream.take(id)), args: args)
        for update in updates { c.handleIncomingUpdate(update) }
        let visible = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(visible)
        return c
    }

    func testGuardedKeyKeepsItsWarningAndTheActionDetailsOnEverySurface() async throws {
        for (keys, detail) in [
            ("shift+cmd+d", "Send three attachments to all 37 recipients including example@example.com"),
            ("cmd+delete", "Move 14 files from the shared project archive to Trash"),
            ("cmd+q", "Quit the document editor with two open windows")
        ] {
            let c = try await present(keys, detail: detail)
            defer { c.stopSession() }
            let review = try XCTUnwrap(c.pendingReview)
            let warning = try XCTUnwrap(LiveSessionCoordinator.guardedHotkeySummary(for: keys))
            XCTAssertTrue(review.summary.hasPrefix(warning))
            XCTAssertTrue(review.summary.hasSuffix(detail))
            XCTAssertEqual(c.activeConfirm?.label, review.summary)
            XCTAssertEqual(c.overlayEngine.confirmState(id: review.commandID)?.text, review.summary)
            c.denyPendingReview(expected: review)
            XCTAssertNil(c.coordinator.pendingReview)
            XCTAssertNil(c.actionTail)
        }
    }

    func testShortcutWithoutExtraInformationDoesNotRepeatItself() async throws {
        let warning = try XCTUnwrap(LiveSessionCoordinator.guardedHotkeySummary(for: "cmd+w"))
        for detail in [nil, "  ", warning] as [String?] {
            let c = try await present("cmd+w", detail: detail)
            defer { c.stopSession() }
            XCTAssertEqual(c.pendingReview?.summary, warning)
            XCTAssertNil(c.actionTail)
        }
    }
}

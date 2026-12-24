import XCTest
@testable import ClankerCore

@MainActor
final class ReviewReadingTimeTests: XCTestCase {
    /// An unanswered card waits 30 seconds, however short its text. A yes just before the end still acts, one after it never does.
    func testACardWaitsThirtySecondsForItsAnswer() async throws {
        for (count, waited) in [(1, 29.0), (200, 29.0), (1, 30.1)] {
            let c = LiveCompanionController(deltaIntervalMS: 0)
            defer { c.stopSession() }
            c.isSessionRunning = true
            let observation = c.publishFreshFixtureObservation()
            let context = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                                      ns: c.coordinator.connectionNamespace, obs: observation)
            let files = (1...count).map { "statement-\($0).pdf" }.joined(separator: ", ")
            let args = ["keys": "cmd+delete", "review": "Move to Trash: \(files)"]
            var stream = ToolCallStream()
            var updates = stream.begin(itemID: "i", callID: "delete", tool: .key, responseID: "r", context: context)
            updates += stream.ingest(itemID: "i", delta: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self))
            updates += stream.finish(try XCTUnwrap(stream.take("i")), args: args)
            for update in updates { c.handleIncomingUpdate(update) }
            let shown = await waitUntil { c.activeConfirm != nil }
            XCTAssertTrue(shown)
            let id = try XCTUnwrap(c.activeConfirm?.id)
            let prompt = try XCTUnwrap(c.overlayEngine.confirmState(id: id))
            XCTAssertTrue(prompt.text.contains(files))
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, 0)
            let expected: ConfirmPromptState.Outcome = waited < 30 ? .approved : .elapsed
            XCTAssertEqual(c.overlayEngine.resolveConfirm(id: id, approved: true, nowSec: prompt.createdAtSec + waited), expected)
            let answered = await waitUntil { c.pendingReview == nil }
            XCTAssertTrue(answered)
            await c.actionTail?.value
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, waited < 30 ? 1 : 0)
        }
    }

    func testPagingRenewsOnlyTheWaitingReviewAndNeverPastThreeMinutes() {
        let engine = OverlayStageEngine()
        engine.presentConfirm(id: "review", anchorCG: .zero, text: "Move documents", durationMS: 30_000,
                              hasTarget: false, usesComposerCard: true, nowSec: 100)
        engine.extendReviewForReading(id: "old", nowSec: 120)
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 30)
        engine.extendReviewForReading(id: "review", nowSec: 129)
        _ = engine.tick(nowSec: 131)
        XCTAssertEqual(engine.confirmState(id: "review")?.outcome, .waiting)
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 59)
        for time in stride(from: 149, through: 269, by: 20) {
            engine.extendReviewForReading(id: "review", nowSec: Double(time))
        }
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 180)
        XCTAssertEqual(engine.resolveConfirm(id: "review", approved: true, nowSec: 280), .elapsed)
    }

    func testLateScrollCannotArmAnExpiredCancelledOrStandaloneQuestion() {
        let engine = OverlayStageEngine()
        for id in ["expired", "cancelled", "standalone"] {
            engine.presentConfirm(id: id, anchorCG: .zero, text: id, durationMS: 5_000,
                                  usesComposerCard: id != "standalone", nowSec: 10)
        }
        _ = engine.resolveConfirm(id: "cancelled", approved: false, nowSec: 11)
        engine.extendReviewForReading(id: "cancelled", nowSec: 12)
        engine.extendReviewForReading(id: "standalone", nowSec: 13)
        engine.extendReviewForReading(id: "expired", nowSec: 15)
        _ = engine.tick(nowSec: 15)
        XCTAssertNil(engine.confirmState(id: "cancelled"))
        for id in ["expired", "standalone"] {
            XCTAssertEqual(engine.confirmState(id: id)?.outcome, .elapsed)
            XCTAssertNil(engine.resolveConfirm(id: id, approved: true, nowSec: 15.1))
        }
    }
}

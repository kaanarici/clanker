import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// The composer shows a decision it would otherwise cut in full on arrival; the reusable row stays compact.
/// Opened, the top line is an intact heading and the action text appears exactly once below it.
final class ComposerApprovalInitialDetailTests: XCTestCase {
    @MainActor private func review(title: String, summary: String, window: String, in c: LiveCompanionController) -> ActionReviewRequest {
        let obs = c.publishFreshFixtureObservation()
        let o = Observation(frameID: obs.frameID, epoch: obs.epoch, displayGeneration: obs.displayGeneration, windowID: obs.windowID,
                            windowTitle: window, windowBoundsCG: obs.windowBoundsCG, transform: obs.transform,
                            snapshotID: "frame-1", regionRevision: obs.regionRevision, targetRegionHash: obs.targetRegionHash)
        return ActionReviewRequest(commandID: "c", kind: .hotkey, title: title, summary: summary, targetDescription: "", sourceObservation: o)
    }

    @MainActor private func height(_ r: ActionReviewRequest, _ detail: ActionReviewCardView.InitialDetail) -> CGFloat {
        laidOutHeight(ActionReviewCardView(review: r, initialDetail: detail, onApprove: {}, onCancel: {}), width: 380)
    }

    @MainActor func testComposerOpensOnlyWhatWouldBeCut() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let long = review(title: "Send email",
                          summary: "Send the reply with 3 attachments to all 37 recipients of the thread, including partners-emea@acme-distribution.example",
                          window: "Mail — Re: Q4 launch brief", in: c)
        let short = review(title: "Keyboard shortcut", summary: "Quit app (⌘Q)?", window: "Finder", in: c)

        XCTAssertGreaterThan(height(long, .fullWhenClipped), height(long, .compact) + 30, "composer must open a clipped decision")
        XCTAssertEqual(height(short, .fullWhenClipped), height(short, .compact), accuracy: 0.5, "a decision that fits stays compact")
        XCTAssertLessThanOrEqual(height(long, .compact), 48, "the reusable row stays one row by default")

        let card = ActionReviewCardView(review: long, onApprove: {}, onCancel: {})
        XCTAssertEqual(card.expandedHeading, "Send email")
        XCTAssertTrue(card.expandedBody.contains("37 recipients") && card.expandedBody.contains("partners-emea@acme-distribution.example"))
        XCTAssertTrue(card.expandedBody.hasSuffix("In Mail — Re: Q4 launch brief"))
        XCTAssertFalse(card.expandedBody.contains("Send email"), "the heading is not repeated in the body")
    }

    /// The approval people meet most is one row that says it all, not a card opened to repeat a line that fits.
    @MainActor func testAnOrdinarySendFitsInTheRow() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let send = review(title: "Keyboard shortcut", summary: "Send the message (Return)?", window: "Messages", in: c)
        XCTAssertFalse(ActionReviewCardView(review: send, onApprove: {}, onCancel: {}).overflows)
        XCTAssertLessThanOrEqual(height(send, .fullWhenClipped), 48)
    }

    /// A heading too long to fit is never shown cut above its own full text: it becomes a plain label and the body carries it.
    @MainActor func testClippedActionMovesWholeIntoTheBody() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let title = String(repeating: "Archive every message from the quarterly planning thread ", count: 2)
        let card = ActionReviewCardView(review: review(title: title, summary: title, window: "Mail", in: c), onApprove: {}, onCancel: {})
        XCTAssertEqual(card.expandedHeading, "Confirm action")
        XCTAssertTrue(card.expandedBody.hasPrefix(card.lines.primary))
        XCTAssertEqual(card.expandedBody.components(separatedBy: card.lines.primary).count, 2, "the action appears once")
    }
}

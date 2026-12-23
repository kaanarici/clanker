@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// The composer's review row stays one calm line or two, fits any title, and waits for its confirmation.
final class ActionReviewCardTests: XCTestCase {
    static let short = "Close Spotify"
    static let long = "Press Command-Shift-Option-Escape to force quit the frontmost application and every one of its open windows without saving"

    @MainActor func review(title: String, summary: String, commandID: String = "cmd-1", in c: LiveCompanionController) -> ActionReviewRequest {
        ActionReviewRequest(commandID: commandID, kind: .hotkey, title: title, summary: summary, targetDescription: "",
                            sourceObservation: c.publishFreshFixtureObservation())
    }

    @MainActor func testSummaryOnlyAddsALineWhenItSaysMore() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let same = ActionReviewCardView(review: review(title: Self.short, summary: Self.short, in: c), onApprove: {}, onCancel: {})
        XCTAssertEqual(same.headline, Self.short)
        XCTAssertNil(same.detail)
        let untitled = ActionReviewCardView(review: review(title: " ", summary: Self.short, in: c), onApprove: {}, onCancel: {})
        XCTAssertEqual(untitled.headline, Self.short)
        XCTAssertNil(untitled.detail)
        let both = ActionReviewCardView(review: review(title: Self.short, summary: Self.long, in: c), onApprove: {}, onCancel: {})
        XCTAssertEqual(both.detail, Self.long)
    }

    /// Long text truncates inside the row instead of growing it.
    @MainActor func testRowStaysCompactForShortAndLongText() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        for (name, title, summary) in [("short", Self.short, Self.short), ("long", Self.long, Self.long + " " + Self.long),
                                       ("two-line", Self.short, "Quits the app; unsaved songs in the queue are kept")] {
            let height = laidOutHeight(ActionReviewCardView(review: review(title: title, summary: summary, in: c), onApprove: {}, onCancel: {}), width: 380)
            XCTAssert((40...48).contains(height), "\(name) row is \(height) tall")
        }
    }

    /// The row only shows while its own confirmation is live, and never over the editor.
    @MainActor func testComposerShowsRowOnlyForTheLiveConfirmation() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        c.isSessionRunning = true
        c.taskLabel = "Confirm: Close Spotify"
        func row() -> ActionReviewRequest? { ComposerDockView(controller: c).shownReview }
        let pending = review(title: Self.short, summary: Self.short, in: c)
        c.pendingReview = pending
        XCTAssertNil(row(), "row showed before its confirmation was live")
        c.activeConfirm = (id: "other", anchorCG: .zero, label: "")
        XCTAssertNil(row(), "row showed for someone else's confirmation")
        c.activeConfirm = (id: pending.commandID, anchorCG: .zero, label: Self.short)
        XCTAssertEqual(row(), pending, "row missing while its confirmation waits")
    }
}

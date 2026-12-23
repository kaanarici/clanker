@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// The composer card names the action and where it lands at rest, and opens the whole decision when it can't fit.
final class ApprovalCardDisclosureTests: XCTestCase {
    typealias Fixtures = ApprovalFullDecisionTests

    @MainActor func testCardNamesTheDestinationAndOffersTheFullDecision() throws {
        let cases = Dictionary(uniqueKeysWithValues: try Fixtures.cases())
        let quit = ActionReviewCardView(review: try XCTUnwrap(cases["quit-shortcut"]).review, onApprove: {}, onCancel: {})
        XCTAssertEqual(quit.shown.primary, "Quit app (⌘Q)?")
        XCTAssertEqual(quit.shown.secondary, "In \(Fixtures.longWindow)", "a guarded shortcut must say which window it hits")
        for (name, c) in cases {
            let card = ActionReviewCardView(review: c.review, onApprove: {}, onCancel: {})
            XCTAssertTrue(card.fullDecision.contains(c.review.summary), name)
            XCTAssertTrue(card.fullDecision.contains(c.review.sourceObservation.windowTitle), name)
            XCTAssertTrue(card.overflows, "\(name) is cut at rest, so it must offer the disclosure")
            // Rest row plus disclosure together say everything, without repeating what already reads in full.
            let reachable = ([card.shown.primary, card.shown.secondary].compactMap { $0 } + card.hiddenLines).joined(separator: "\n")
            for line in card.fullDecision.split(separator: "\n") { XCTAssertTrue(reachable.contains(line), "\(name) hides: \(line)") }
            XCTAssertEqual(Set(card.hiddenLines).count, card.hiddenLines.count, name)
        }
    }

    @MainActor func testShortDecisionStaysOneQuietRowWithoutDisclosure() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let review = ActionReviewRequest(commandID: "c", kind: .hotkey, title: "Keyboard shortcut", summary: "Quit app (⌘Q)?",
                                         targetDescription: "cmd+q", sourceObservation: c.publishFreshFixtureObservation())
        let card = ActionReviewCardView(review: review, onApprove: {}, onCancel: {})
        XCTAssertFalse(card.overflows, "\(card.shown)")
    }

    /// At rest the row keeps its old bounds; opened, it grows to show every line (scrolling past its cap) and keeps its width.
    @MainActor func testOpenedCardFitsTheWholeDecisionWithinBounds() throws {
        _ = NSApplication.shared
        for (name, c) in try Fixtures.cases() {
            func height(_ expanded: Bool) -> CGFloat {
                laidOutHeight(ActionReviewCardView(review: c.review, expanded: expanded, onApprove: {}, onCancel: {}), width: 380)
            }
            let rest = height(false), open = height(true)
            XCTAssertLessThanOrEqual(rest, 48, "\(name) grew at rest")
            let card = ActionReviewCardView(review: c.review, onApprove: {}, onCancel: {})
            let text = ConfirmPill.wrapped(card.hiddenLines.joined(separator: "\n"), font: ActionReviewCardView.detailFont, width: 380 - 14 - 6 - 8)
            XCTAssertGreaterThanOrEqual(open, 40 + 8 + min(text.height, ActionReviewCardView.fullMaxHeight) - 2, "\(name) opened too short to show the decision")
            XCTAssertLessThanOrEqual(open, 40 + 8 + ActionReviewCardView.fullMaxHeight + 12 + 1, "\(name) opened past its bound")
        }
    }
}

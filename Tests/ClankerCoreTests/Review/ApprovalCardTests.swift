import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Composer approval card: compact row bounds, disclosure, initial detail expansion, scrolling overflow, and live display-snapshot shapes.
final class ApprovalCardTests: XCTestCase {
    private static let short = "Close Spotify"
    private static let long = "Press Command-Shift-Option-Escape to force quit the frontmost application and every one of its open windows without saving"
    private static let liveSendText = "Send the reply “Re: Q4 launch brief — final numbers, owners and the revised timeline for every regional team” "
        + "with 3 attachments to all 37 recipients of the thread, including partners-emea@acme-distribution.example"

    @MainActor private func review(title: String, summary: String, commandID: String = "cmd-1", in c: LiveCompanionController) -> ActionReviewRequest {
        ActionReviewRequest(commandID: commandID, kind: .hotkey, title: title, summary: summary, sourceObservation: c.publishFreshFixtureObservation())
    }

    @MainActor private func reviewOnWindow(title: String, summary: String, window: String, in c: LiveCompanionController) -> ActionReviewRequest {
        let obs = c.publishFreshFixtureObservation()
        let o = Observation(frameID: obs.frameID, epoch: obs.epoch, displayGeneration: obs.displayGeneration, windowID: obs.windowID,
                            windowTitle: window, windowBoundsCG: obs.windowBoundsCG, transform: obs.transform,
                            snapshotID: "frame-1", contentID: obs.contentID)
        return ActionReviewRequest(commandID: "c", kind: .hotkey, title: title, summary: summary, sourceObservation: o)
    }

    private static func snapshotReview(_ summary: String, title: String, window: String, snapshot: String, id: String = UUID().uuidString) -> ActionReviewRequest {
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let obs = Observation(frameID: 7, epoch: 0, displayGeneration: 0, windowID: 1, windowTitle: window, windowBoundsCG: bounds,
                              transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 982,
                                                             targetBoundsCG: bounds, imagePixelSize: bounds.size),
                              snapshotID: snapshot, contentID: 7)
        return ActionReviewRequest(id: id, commandID: "c-\(id)", kind: .hotkey, title: title, summary: summary, sourceObservation: obs)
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

    @MainActor func testRowStaysCompactForShortAndLongText() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        for (name, title, summary) in [("short", Self.short, Self.short), ("long", Self.long, Self.long + " " + Self.long),
                                       ("two-line", Self.short, "Quits the app; unsaved songs in the queue are kept")] {
            let height = laidOutHeight(ActionReviewCardView(review: review(title: title, summary: summary, in: c), onApprove: {}, onCancel: {}), width: 380)
            XCTAssert((40...48).contains(height), "\(name) row is \(height) tall")
        }
    }

    @MainActor func testComposerShowsRowOnlyForTheLiveConfirmation() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        c.isSessionRunning = true
        c.taskLabel = "Confirm: Close Spotify"
        let flight = ComposerFlight()
        func row() -> ActionReviewRequest? { ComposerDockView.shownReview(flight: flight, editing: false, controller: c) }
        let pending = review(title: Self.short, summary: Self.short, in: c)
        c.pendingReview = pending
        XCTAssertNil(row(), "row showed before its confirmation was live")
        c.activeConfirm = (id: "other", anchorCG: .zero, label: "")
        XCTAssertNil(row(), "row showed for someone else's confirmation")
        c.activeConfirm = (id: pending.commandID, anchorCG: .zero, label: Self.short)
        XCTAssertEqual(row(), pending, "row missing while its confirmation waits")
    }

    @MainActor func testCardNamesTheDestinationAndOffersTheFullDecision() throws {
        let cases = Dictionary(uniqueKeysWithValues: try ConfirmOverlayTests.cases())
        let quit = ActionReviewCardView(review: try XCTUnwrap(cases["quit-shortcut"]).review, onApprove: {}, onCancel: {})
        XCTAssertEqual(quit.shown.primary, "Quit app (⌘Q)?")
        XCTAssertEqual(quit.shown.secondary, "In \(ConfirmOverlayTests.longWindow)", "a guarded shortcut must say which window it hits")
        for (name, c) in cases {
            let card = ActionReviewCardView(review: c.review, onApprove: {}, onCancel: {})
            XCTAssertTrue(card.fullDecision.contains(c.review.summary), name)
            XCTAssertTrue(card.fullDecision.contains(c.review.sourceObservation.windowTitle), name)
            XCTAssertTrue(card.overflows, "\(name) is cut at rest, so it must offer the disclosure")
            let reachable = ([card.shown.primary, card.shown.secondary].compactMap { $0 } + card.hiddenLines).joined(separator: "\n")
            for line in card.fullDecision.split(separator: "\n") { XCTAssertTrue(reachable.contains(line), "\(name) hides: \(line)") }
            XCTAssertEqual(Set(card.hiddenLines).count, card.hiddenLines.count, name)
        }
    }

    @MainActor func testShortDecisionStaysOneQuietRowWithoutDisclosure() throws {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let review = ActionReviewRequest(commandID: "c", kind: .hotkey, title: "Keyboard shortcut", summary: "Quit app (⌘Q)?",
                                         sourceObservation: c.publishFreshFixtureObservation())
        let card = ActionReviewCardView(review: review, onApprove: {}, onCancel: {})
        XCTAssertFalse(card.overflows, "\(card.shown)")
    }

    @MainActor func testOpenedCardFitsTheWholeDecisionWithinBounds() throws {
        _ = NSApplication.shared
        for (name, c) in try ConfirmOverlayTests.cases() {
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

    @MainActor func testDisplaySnapshotNamesNoDestination() {
        let shapes = [
            ("display-short", Self.snapshotReview("Quit app (⌘Q)?", title: "Keyboard shortcut", window: "Display 1", snapshot: "screen-1-7")),
            ("display-long", Self.snapshotReview(Self.liveSendText, title: "Send email", window: "Built-in Retina Display", snapshot: "screen-2-7")),
            ("window-long", Self.snapshotReview(Self.liveSendText, title: "Send email", window: "Mail — Re: Q4 launch brief", snapshot: "frame-7")),
        ]
        for (name, r) in shapes {
            let card = ActionReviewCardView(review: r, onApprove: {}, onCancel: {})
            let text = ([card.shown.primary, card.shown.secondary].compactMap { $0 } + card.hiddenLines + [card.fullDecision]).joined()
            if r.sourceObservation.snapshotID.hasPrefix("screen-") {
                XCTAssertNil(card.destination, name)
                XCTAssertFalse(text.contains(r.sourceObservation.windowTitle), "\(name) presents a display as a window")
            } else {
                XCTAssertEqual(card.destination, "In Mail — Re: Q4 launch brief", name)
            }
            XCTAssertTrue(card.fullDecision.contains(r.summary), name)
        }
    }

    @MainActor func testLongReviewScrollsOnlyTheActionAndKeepsTheWindowOutsideTheList() throws {
        _ = NSApplication.shared
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        controller.targetWindowTitle = "Finder — Receipts"
        let files = (1...200).map { "receipt-\($0).pdf" }.joined(separator: ", ")
        let review = ActionReviewRequest(commandID: "move", kind: .hotkey, title: "Move to Trash",
                                         summary: files, sourceObservation: controller.publishFreshFixtureObservation())
        let card = ActionReviewCardView(review: review, initialDetail: .fullWhenClipped, onApprove: {}, onCancel: {})
        let host = NSHostingView(rootView: card)
        host.frame = NSRect(x: 0, y: 0, width: 380, height: 240)
        host.layoutSubtreeIfNeeded()
        func findList(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is NSTextView { return scroll }
            for child in view.subviews {
                if let list = findList(child) { return list }
            }
            return nil
        }
        let list = try XCTUnwrap(findList(host))
        let text = try XCTUnwrap(list.documentView as? NSTextView)
        XCTAssertEqual(text.string, files)
        XCTAssertEqual(card.expandedSplit.pinned, "In Finder — Receipts")
        XCTAssertFalse(text.isEditable)
        XCTAssertFalse(list.autohidesScrollers)
        XCTAssertTrue(list.hasVerticalScroller)
        XCTAssertGreaterThan(list.contentSize.height, 0)
        let line = try XCTUnwrap(text.layoutManager).lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height
        XCTAssertGreaterThan(line, 0)
        XCTAssertEqual(list.contentSize.height.remainder(dividingBy: line), 0, accuracy: 0.5, "bottom edge cuts through a file name")
        text.scrollRangeToVisible(NSRange(location: text.string.utf16.count - 1, length: 1))
        XCTAssertGreaterThan(list.contentView.bounds.minY, 0)
        XCTAssertEqual(list.contentView.bounds.minY.remainder(dividingBy: line), 0, accuracy: 0.5, "top edge cuts through a file name")
    }

    @MainActor func testComposerOpensOnlyWhatWouldBeCut() {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let long = reviewOnWindow(title: "Send email",
                                  summary: "Send the reply with 3 attachments to all 37 recipients of the thread, including partners-emea@acme-distribution.example",
                                  window: "Mail — Re: Q4 launch brief", in: c)
        let short = reviewOnWindow(title: "Keyboard shortcut", summary: "Quit app (⌘Q)?", window: "Finder", in: c)
        func height(_ r: ActionReviewRequest, _ detail: ActionReviewCardView.InitialDetail) -> CGFloat {
            laidOutHeight(ActionReviewCardView(review: r, initialDetail: detail, onApprove: {}, onCancel: {}), width: 380)
        }
        XCTAssertGreaterThan(height(long, .fullWhenClipped), height(long, .compact) + 30, "composer must open a clipped decision")
        XCTAssertEqual(height(short, .fullWhenClipped), height(short, .compact), accuracy: 0.5, "a decision that fits stays compact")
        XCTAssertLessThanOrEqual(height(long, .compact), 48, "the reusable row stays one row by default")
        let card = ActionReviewCardView(review: long, onApprove: {}, onCancel: {})
        XCTAssertEqual(card.expandedHeading, "Send email")
        XCTAssertTrue(card.expandedBody.contains("37 recipients") && card.expandedBody.contains("partners-emea@acme-distribution.example"))
        XCTAssertTrue(card.expandedBody.hasSuffix("In Mail — Re: Q4 launch brief"))
        XCTAssertFalse(card.expandedBody.contains("Send email"), "the heading is not repeated in the body")
    }

    @MainActor func testAnOrdinarySendFitsInTheRow() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let send = reviewOnWindow(title: "Keyboard shortcut", summary: "Send the message (Return)?", window: "Messages", in: c)
        XCTAssertFalse(ActionReviewCardView(review: send, onApprove: {}, onCancel: {}).overflows)
        XCTAssertLessThanOrEqual(laidOutHeight(ActionReviewCardView(review: send, initialDetail: .fullWhenClipped, onApprove: {}, onCancel: {}), width: 380), 48)
    }

    @MainActor func testClippedActionMovesWholeIntoTheBody() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let title = String(repeating: "Archive every message from the quarterly planning thread ", count: 2)
        let card = ActionReviewCardView(review: reviewOnWindow(title: title, summary: title, window: "Mail", in: c), onApprove: {}, onCancel: {})
        XCTAssertEqual(card.expandedHeading, "Confirm action")
        XCTAssertTrue(card.expandedBody.hasPrefix(card.lines.primary))
        XCTAssertEqual(card.expandedBody.components(separatedBy: card.lines.primary).count, 2, "the action appears once")
    }
}

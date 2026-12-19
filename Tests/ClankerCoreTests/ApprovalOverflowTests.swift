import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class ApprovalOverflowTests: XCTestCase {
    @MainActor func testLongReviewScrollsOnlyTheActionAndKeepsTheWindowOutsideTheList() throws {
        _ = NSApplication.shared
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        controller.targetWindowTitle = "Finder — Receipts"
        let files = (1...200).map { "receipt-\($0).pdf" }.joined(separator: ", ")
        let review = ActionReviewRequest(commandID: "move", kind: .hotkey, title: "Move to Trash",
                                         summary: files, targetDescription: "",
                                         sourceObservation: controller.publishFreshFixtureObservation())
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
}

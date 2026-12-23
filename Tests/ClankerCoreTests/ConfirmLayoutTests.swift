import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Confirmation layout: untargeted reviews become a low strip (no empty well); targeted ones stay anchored.
final class ConfirmLayoutTests: XCTestCase {
    private let canvas = CGSize(width: 1440, height: 900)

    private func prompt(_ text: String, anchor: CGPoint, rect: CGRect? = nil, hasTarget: Bool = true) -> ConfirmPromptState {
        var p = ConfirmPromptState(id: "c", anchorCG: anchor, text: text, createdAtSec: 0, durationSec: 8,
                                   outcome: .waiting, targetRectCG: rect)
        p.hasTarget = hasTarget
        return p
    }

    private func rects(_ p: ConfirmPromptState, canvas: CGSize? = nil) -> [CGRect] {
        ConfirmPill.occupiedRects([p], canvas: canvas ?? self.canvas, toLocal: { $0 })
    }

    func testUntargetedReviewIsOneLowCentredStripWithoutWell() throws {
        let p = prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false)
        let layout = try XCTUnwrap(ConfirmPill.layout(p, canvas: canvas, toLocal: { $0 }))
        XCTAssertNil(layout.well)
        XCTAssertNil(layout.hint)
        let strip = try XCTUnwrap(layout.strip)
        XCTAssertEqual(rects(p), [strip.rect])
        XCTAssertEqual(strip.rect.midX, canvas.width / 2, accuracy: 1)
        XCTAssertGreaterThanOrEqual(canvas.height - strip.rect.maxY, ConfirmPill.stripBottomClearance)
        XCTAssertEqual(strip.title, "Close Spotify")
        // Title, Tab, Allow, Esc, Cancel read left to right without overlapping and inside the strip.
        let parts = [strip.titleRect, strip.tabKey, strip.allowLabel, strip.escKey, strip.cancelLabel]
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX) }
        for part in parts { XCTAssertTrue(strip.rect.insetBy(dx: -0.5, dy: -0.5).contains(part), "\(part) outside strip") }
    }

    func testLongUntargetedTextWrapsWithinWidthOnNarrowAndWideDisplays() throws {
        let text = "Quit the frontmost app with Command-Q and discard any unsaved changes in the open document"
        for size in [canvas, CGSize(width: 640, height: 480)] {
            let p = prompt(text, anchor: CGPoint(x: size.width / 2, y: size.height / 2), hasTarget: false)
            let strip = try XCTUnwrap(ConfirmPill.layout(p, canvas: size, toLocal: { $0 })?.strip)
            XCTAssertLessThanOrEqual(strip.rect.width, min(ConfirmPill.stripMaxWidth, size.width - 2 * ConfirmPill.stripSideMargin))
            XCTAssertGreaterThanOrEqual(strip.rect.minX, ConfirmPill.stripSideMargin - 0.5)
            XCTAssertGreaterThan(strip.titleRect.height, ConfirmPill.lineHeight(ConfirmPill.stripFont) * 1.5, "long text should wrap")
            XCTAssertGreaterThanOrEqual(strip.rect.minY, 8)
        }
    }

    func testUntargetedPromptOnAnotherDisplayDrawsNothingHere() {
        let p = prompt("Close Spotify", anchor: CGPoint(x: 2000, y: 400), hasTarget: false)
        XCTAssertTrue(rects(p).isEmpty)
    }

    func testTargetedRectKeepsWellOnButtonAndHintOnScreenAtBottomRightEdge() throws {
        let button = CGRect(x: 1360, y: 866, width: 76, height: 28)
        let p = prompt("Click Share & Send to send Q4 Launch Brief externally?", anchor: CGPoint(x: 1398, y: 880), rect: button)
        let layout = try XCTUnwrap(ConfirmPill.layout(p, canvas: canvas, toLocal: { $0 }))
        XCTAssertNil(layout.strip)
        XCTAssertEqual(layout.well?.rect, button.insetBy(dx: -9, dy: -9))
        let hint = try XCTUnwrap(layout.hint).rect
        XCTAssertTrue(CGRect(origin: .zero, size: canvas).insetBy(dx: 8, dy: 8).contains(hint))
        XCTAssertFalse(hint.intersects(button.insetBy(dx: -9, dy: -9)))
        XCTAssertEqual(rects(p), [button.insetBy(dx: -9, dy: -9), hint])
        XCTAssertGreaterThan(try XCTUnwrap(layout.hint).titleRect.size.height, ConfirmPill.lineHeight(ConfirmPill.detailFont) * 1.5)
    }

    func testPointOnlyTargetStillGetsAnchoredWell() throws {
        let p = prompt("Delete", anchor: CGPoint(x: 400, y: 300))
        let well = try XCTUnwrap(ConfirmPill.layout(p, canvas: canvas, toLocal: { $0 })?.well)
        XCTAssertEqual(well.rect.midX, 400, accuracy: 0.5)
        XCTAssertEqual(well.rect.midY, 300, accuracy: 0.5)
    }

    func testStripTitleCleansAgentPhrasing() {
        XCTAssertEqual(ConfirmPill.stripTitle("Tab to close Spotify."), "Close Spotify")
        XCTAssertEqual(ConfirmPill.stripTitle("  quit Notes "), "Quit Notes")
        XCTAssertEqual(ConfirmPill.stripTitle(""), "Confirm this step")
        XCTAssertEqual(ConfirmPill.stripTitle("Send email?"), "Send email?")
    }

    func testHelperTagStepsClearOfStrip() {
        let p = prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false)
        let taken = rects(p)
        let size = CGSize(width: 110, height: 22)
        let cursor = CGPoint(x: taken[0].midX, y: taken[0].midY)
        let spot = HelperShardsRenderer.tagOrigin(size: size, cursor: cursor, canvas: canvas, taken: taken)
        XCTAssertFalse(CGRect(origin: spot, size: size).intersects(taken[0]))
    }
}

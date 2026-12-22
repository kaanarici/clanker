import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// A policy review the open composer shows as a card is not repeated as an overlay strip; folded or hidden,
/// the strip comes back. Targeted wells and model-confirm strips always draw.
final class ComposerCardOverlayTests: XCTestCase {
    private let canvas = CGSize(width: 1440, height: 900)

    private func prompt(id: String, target: Bool, card: Bool) -> ConfirmPromptState {
        var p = ConfirmPromptState(id: id, anchorCG: CGPoint(x: 720, y: 420), text: "Close Spotify", createdAtSec: 0,
                                   durationSec: 8, outcome: .waiting,
                                   targetRectCG: target ? CGRect(x: 700, y: 400, width: 40, height: 20) : nil)
        p.hasTarget = target
        p.usesComposerCard = card
        return p
    }

    func testEveryCombination() {
        for target in [false, true] {
            for card in [false, true] {
                for composer in [false, true] {
                    let p = prompt(id: "c", target: target, card: card)
                    let hidden = composer && card && !target
                    let shown = ConfirmPill.onOverlay([p], composerShowsCard: composer).map(\.id)
                    XCTAssertEqual(shown, hidden ? [] : ["c"], "target=\(target) card=\(card) composer=\(composer)")
                    let rects = ConfirmPill.occupiedRects([p], canvas: canvas, composerShowsCard: composer, toLocal: { $0 })
                    XCTAssertEqual(rects.isEmpty, hidden, "target=\(target) card=\(card) composer=\(composer)")
                }
            }
        }
    }

    func testOnlyTheCardPromptDropsAmongOthers() {
        let prompts = [prompt(id: "policy", target: false, card: true), prompt(id: "model", target: false, card: false),
                       prompt(id: "well", target: true, card: true)]
        XCTAssertEqual(ConfirmPill.onOverlay(prompts, composerShowsCard: true).map(\.id), ["model", "well"])
        XCTAssertEqual(ConfirmPill.onOverlay(prompts, composerShowsCard: false).map(\.id), ["policy", "model", "well"])
    }

    func testSharedFlagDrivesDefaultsAndFoldsBackToStrip() {
        let saved = ConfirmPill.composerShowsCard
        defer { ConfirmPill.composerShowsCard = saved }
        let p = prompt(id: "c", target: false, card: true)
        ConfirmPill.composerShowsCard = true
        XCTAssertTrue(ConfirmPill.occupiedRects([p], canvas: canvas, toLocal: { $0 }).isEmpty)
        ConfirmPill.composerShowsCard = false
        XCTAssertEqual(ConfirmPill.occupiedRects([p], canvas: canvas, toLocal: { $0 }).count, 1)
    }
}

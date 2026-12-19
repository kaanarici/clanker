@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// Live-shaped reviews: a whole-screen snapshot names a display, not a window, so the card must not present it as
/// where the action lands. Disclosure is clicked through a real NSHostingView in a hidden window it owns.
final class ApprovalLiveShapeTests: XCTestCase {
    static let sendText = "Send the reply “Re: Q4 launch brief — final numbers, owners and the revised timeline for every regional team” "
        + "with 3 attachments to all 37 recipients of the thread, including partners-emea@acme-distribution.example"

    static func review(_ summary: String, title: String, window: String, snapshot: String, id: String = UUID().uuidString) -> ActionReviewRequest {
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let obs = Observation(frameID: 7, epoch: 0, displayGeneration: 0, windowID: 1, windowTitle: window, windowBoundsCG: bounds,
                              transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 982,
                                                             targetBoundsCG: bounds, imagePixelSize: bounds.size),
                              snapshotID: snapshot, regionRevision: 7, targetRegionHash: 7)
        return ActionReviewRequest(id: id, commandID: "c-\(id)", kind: .hotkey, title: title, summary: summary, targetDescription: "",
                                   sourceObservation: obs, requestedAtMonotonicNS: 0)
    }

    static var shapes: [(String, ActionReviewRequest)] {
        [("display-short", review("Quit app (⌘Q)?", title: "Keyboard shortcut", window: "Display 1", snapshot: "screen-1-7")),
         ("display-long", review(sendText, title: "Send email", window: "Built-in Retina Display", snapshot: "screen-2-7")),
         ("window-long", review(sendText, title: "Send email", window: "Mail — Re: Q4 launch brief", snapshot: "frame-7"))]
    }

    @MainActor func testDisplaySnapshotNamesNoDestination() {
        for (name, r) in Self.shapes {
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
}

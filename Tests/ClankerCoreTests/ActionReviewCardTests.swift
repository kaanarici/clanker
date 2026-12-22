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

    /// Long text truncates inside the row instead of growing it or pushing the buttons out.
    @MainActor func testRowStaysCompactForShortAndLongTextInBothAppearances() throws {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let out = ProcessInfo.processInfo.environment["CARD_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        for (name, title, summary) in [("short", Self.short, Self.short), ("long", Self.long, Self.long + " " + Self.long),
                                       ("two-line", Self.short, "Quits the app; unsaved songs in the queue are kept")] {
            for scheme in [ColorScheme.light, .dark] {
                let card = ActionReviewCardView(review: review(title: title, summary: summary, in: c), onApprove: {}, onCancel: {})
                    .environment(\.liveStaticRender, true)
                    .environment(\.colorScheme, scheme)
                let fitted = ImageRenderer(content: card.fixedSize(horizontal: false, vertical: true).frame(width: 380))
                fitted.scale = 2
                let size = try XCTUnwrap(fitted.cgImage).width
                XCTAssertEqual(size, 760, "\(name) row widened past its frame")
                let height = CGFloat(try XCTUnwrap(fitted.cgImage).height) / 2
                XCTAssertLessThanOrEqual(height, 48, "\(name) row grew past two lines")
                XCTAssertGreaterThanOrEqual(height, 40)
                if let out {
                    let scene = ZStack { (scheme == .dark ? Color(white: 0.12) : Color(white: 0.93)); card }
                        .environment(\.colorScheme, scheme)
                    try LiveSnapshotRenderer.renderPNG(scene.padding(16), size: CGSize(width: 412, height: 80),
                                                       to: out.appendingPathComponent("after-card-\(name)-\(scheme == .dark ? "dark" : "light").png"))
                }
            }
        }
    }

    /// The row only shows while its own confirmation is live, and never over the editor.
    @MainActor func testComposerShowsRowOnlyForTheLiveConfirmation() throws {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        c.isSessionRunning = true
        c.taskLabel = "Confirm: Close Spotify"
        func shot(_ name: String) throws -> Data {
            let view = ZStack { Color(white: 0.2); ComposerDockView(controller: c, isStaticSnapshot: true).padding(.top, 40) }
                .environment(\.colorScheme, .dark).environment(\.renderingSnapshotPNG, true)
            let r = ImageRenderer(content: view.frame(width: 680, height: 260))
            // Default nonlinear output dithers otherwise identical glass by one code value.
            // Compare every pixel in linear light, including the full space under the composer.
            r.colorMode = .linear
            r.scale = 1
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            if let dir = ProcessInfo.processInfo.environment["CARD_RENDER_DIR"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("composer-\(name).png"))
            }
            return rep.bitmapData.map { Data(bytes: $0, count: rep.bytesPerRow * rep.pixelsHigh) } ?? png
        }
        let idle = try shot("idle")
        let pending = review(title: Self.short, summary: Self.short, in: c)
        c.pendingReview = pending
        XCTAssertEqual(try shot("pending-before-confirm"), idle, "row showed before its confirmation was live")
        c.activeConfirm = (id: "other", anchorCG: .zero, label: "")
        XCTAssertEqual(try shot("other-confirm"), idle, "row showed for someone else's confirmation")
        c.activeConfirm = (id: pending.commandID, anchorCG: .zero, label: Self.short)
        XCTAssertNotEqual(try shot("live-confirm"), idle, "row missing while its confirmation waits")
    }
}

@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// A policy shortcut review is always asked on exactly one surface: the composer's card, or the overlay strip
/// when the card can't show (expanded editor open, composer folding). Never both, never neither.
final class OneReviewSurfaceTests: XCTestCase {
    static let title = "Keyboard shortcut", summary = "Quit app (⌘Q)?"

    @MainActor private func policyPrompt(_ id: String) -> ConfirmPromptState {
        var p = ConfirmPromptState(id: id, anchorCG: CGPoint(x: 720, y: 450), text: Self.summary, createdAtSec: 0,
                                   durationSec: 8, outcome: .waiting)
        p.hasTarget = false
        p.usesComposerCard = true
        return p
    }

    @MainActor func testExactlyOneSurfaceWhileEditorOpensAndClosesAndComposerFolds() throws {
        _ = NSApplication.shared
        let saved = ConfirmPill.composerShowsCard
        defer { ConfirmPill.composerShowsCard = saved }
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let review = ActionReviewRequest(commandID: "quit-1", kind: .hotkey, title: Self.title, summary: Self.summary,
                                         targetDescription: "", sourceObservation: c.publishFreshFixtureObservation())
        c.isSessionRunning = true
        c.pendingReview = review
        c.activeConfirm = (id: review.commandID, anchorCG: .zero, label: Self.summary)
        c.taskLabel = "Waiting for you"
        let flight = ComposerFlight()
        // The composer is open and landed, as the panel reports it; the user has the expanded editor open.
        ConfirmPill.composerShowsCard = true
        var view = ComposerDockView(controller: c, flight: flight)
        view.previewEditorOpen = true
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 680, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        defer { window.contentView = nil }
        func strips() -> Int { ConfirmPill.onOverlay([policyPrompt(review.commandID)], composerShowsCard: ConfirmPill.composerShowsCard).count }
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(4)
            repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } while !done() && Date() < deadline
        }

        settle { strips() == 1 }
        XCTAssertEqual(strips(), 1, "expanded editor hides the card, so the strip must ask")
        NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: false)
        settle { strips() == 0 }
        XCTAssertEqual(strips(), 0, "editor closed: the card asks, the strip steps aside")
        NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: true)
        settle { strips() == 1 }
        XCTAssertEqual(strips(), 1, "editor reopened over a live card: the strip comes back")
        NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: false)
        settle { strips() == 0 }
        XCTAssertEqual(strips(), 0)
        flight.progress = 0.5
        settle { strips() == 1 }
        XCTAssertEqual(strips(), 1, "mid-flight the card is gone, so the strip asks")
        flight.progress = 1
        settle { strips() == 0 }
        XCTAssertEqual(strips(), 0)
        c.activeConfirm = nil
        c.pendingReview = nil
        settle { !ConfirmPill.composerShowsCard }
        XCTAssertFalse(ConfirmPill.composerShowsCard, "resolved review leaves no card claim behind")
        // A targeted well or a model's own confirm is never suppressed by the card.
        var well = policyPrompt("w"); well.hasTarget = true
        var model = policyPrompt("m"); model.usesComposerCard = false
        XCTAssertEqual(ConfirmPill.onOverlay([well, model], composerShowsCard: true).map(\.id), ["w", "m"])
    }

    /// Renders the real card and the real strip for this review, light and dark, so both can be read.
    @MainActor func testRenderBothSurfacesForTheShortcutReview() throws {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let review = ActionReviewRequest(commandID: "quit-1", kind: .hotkey, title: Self.title, summary: Self.summary,
                                         targetDescription: "", sourceObservation: c.publishFreshFixtureObservation())
        let card = ActionReviewCardView(review: review, onApprove: {}, onCancel: {})
        XCTAssertEqual(card.headline, Self.title)
        XCTAssertEqual(card.detail, Self.summary)
        let canvas = CGSize(width: 760, height: 220)
        XCTAssertEqual(ConfirmPill.stripLayout(Self.summary, canvas: canvas).title, Self.summary, "strip title cut")
        guard let dir = ProcessInfo.processInfo.environment["CARD_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { return }
        let prompt = policyPrompt("quit-1")
        for scheme in [ColorScheme.light, .dark] {
            let name = scheme == .dark ? "dark" : "light"
            let bg = scheme == .dark ? Color(white: 0.12) : Color(white: 0.93)
            try LiveSnapshotRenderer.renderPNG(ZStack { bg; card.environment(\.liveStaticRender, true).frame(width: 380) }
                .environment(\.colorScheme, scheme), size: CGSize(width: 412, height: 80),
                to: dir.appendingPathComponent("card-\(name).png"))
            let strip = Canvas { ctx, size in
                ConfirmPill.draw([prompt], now: 1, canvas: size, dark: scheme == .dark, reduceMotion: true,
                                 composerShowsCard: false, toLocal: { _ in CGPoint(x: 380, y: 110) }, context: &ctx)
            }
            try LiveSnapshotRenderer.renderPNG(ZStack { bg; strip }.environment(\.colorScheme, scheme), size: canvas,
                                               to: dir.appendingPathComponent("strip-\(name).png"))
        }
    }
}

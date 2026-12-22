@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// Every review surface reads the same: the action, then [tab] Allow [esc] Cancel; a well at a screen corner
/// keeps its full hit rect but draws its ring inside the screen.
final class ConfirmConsistencyTests: XCTestCase {
    private let screen = CGSize(width: 1440, height: 900)
    private let cornerButton = CGRect(x: 1360, y: 866, width: 76, height: 28)
    private static let long = "Click Share & Send to send Q4 Launch Brief externally?"

    private func prompt(_ text: String, anchor: CGPoint, rect: CGRect? = nil, hasTarget: Bool = true) -> ConfirmPromptState {
        var p = ConfirmPromptState(id: "c", anchorCG: anchor, text: text, createdAtSec: 0, durationSec: 8,
                                   outcome: .waiting, targetRectCG: rect)
        p.hasTarget = hasTarget
        return p
    }

    private func assertReadsTitleTabAllowEscCancel(_ bar: ConfirmPill.StripLayout, _ name: String) {
        let parts = [bar.titleRect, bar.tabKey, bar.allowLabel, bar.escKey, bar.cancelLabel]
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX, name) }
        for part in parts { XCTAssertTrue(bar.rect.insetBy(dx: -0.5, dy: -0.5).contains(part), "\(name): \(part) outside") }
    }

    func testTargetHintAndStripShareWordsAndOrderAndNameTheAction() throws {
        for text in ["Send email", Self.long] {
            let strip = try XCTUnwrap(ConfirmPill.layout(prompt(text, anchor: CGPoint(x: 720, y: 400), hasTarget: false),
                                                         canvas: screen, toLocal: { $0 })?.strip)
            let hint = try XCTUnwrap(ConfirmPill.layout(prompt(text, anchor: CGPoint(x: 400, y: 300)),
                                                        canvas: screen, toLocal: { $0 })?.hint)
            XCTAssertEqual(hint.title, strip.title, "target and strip name the action differently")
            XCTAssertNotEqual(hint.title.lowercased(), "to confirm")
            assertReadsTitleTabAllowEscCancel(strip, "strip \(text)")
            assertReadsTitleTabAllowEscCancel(hint, "hint \(text)")
            XCTAssertLessThanOrEqual(hint.rect.width, ConfirmPill.hintMaxWidth)
        }
    }

    func testCornerWellKeepsHitRectButDrawsRingInsideScreenAndOffButton() throws {
        let p = prompt(Self.long, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)
        let well = try XCTUnwrap(ConfirmPill.layout(p, canvas: screen, toLocal: { $0 })?.well)
        XCTAssertEqual(well.rect, cornerButton.insetBy(dx: -9, dy: -9), "hit margin changed")
        let drawn = ConfirmPill.drawnWell(well, canvas: screen)
        let bounds = CGRect(origin: .zero, size: screen)
        XCTAssertTrue(bounds.contains(drawn.well), "well body leaves the screen")
        XCTAssertTrue(bounds.contains(drawn.rim.insetBy(dx: -1.25, dy: -1.25)), "ring stroke leaves the screen")
        XCTAssertTrue(drawn.rim.insetBy(dx: 1.25, dy: 1.25).contains(cornerButton), "ring stroke covers the button")
        // Away from edges nothing moves.
        let mid = try XCTUnwrap(ConfirmPill.layout(prompt("Send", anchor: CGPoint(x: 400, y: 300), rect: CGRect(x: 360, y: 280, width: 80, height: 40)),
                                                   canvas: screen, toLocal: { $0 })?.well)
        let midDrawn = ConfirmPill.drawnWell(mid, canvas: screen)
        XCTAssertEqual(midDrawn.well, mid.rect)
        XCTAssertEqual(midDrawn.rim, mid.rect.insetBy(dx: 3.5, dy: 3.5))
    }

    /// Draws the corner well on a larger canvas whose "screen" is the top-left 1440×900, and checks no coloured
    /// ring pixel lands outside it.
    @MainActor func testCornerRingPixelsStayOnScreen() throws {
        _ = NSApplication.shared
        let p = prompt(Self.long, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)
        let pad: CGFloat = 40
        let view = Canvas { ctx, _ in
            ConfirmPill.draw([p], now: 4, canvas: self.screen, dark: false, reduceMotion: true, composerShowsCard: false,
                             toLocal: { $0 }, context: &ctx)
        }
        let r = ImageRenderer(content: view.frame(width: screen.width + pad, height: screen.height + pad))
        r.scale = 1
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        var outside = 0, inside = 0
        for y in Int(screen.height - 60)..<rep.pixelsHigh {
            for x in Int(screen.width - 120)..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.3,
                      c.saturationComponent > 0.35 else { continue }
                if x >= Int(screen.width) || y >= Int(screen.height) { outside += 1 } else { inside += 1 }
            }
        }
        XCTAssertGreaterThan(inside, 20, "ring not drawn")
        XCTAssertEqual(outside, 0, "ring drawn past the screen edge")
    }

    @MainActor func testCardDropsGenericShortcutHeadingAndKeepsRealTitles() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        func card(_ title: String, _ summary: String) -> ActionReviewCardView {
            ActionReviewCardView(review: ActionReviewRequest(commandID: "k", kind: .hotkey, title: title, summary: summary,
                                                             targetDescription: "", sourceObservation: c.publishFreshFixtureObservation()),
                                 onApprove: {}, onCancel: {})
        }
        XCTAssertEqual(card("Keyboard shortcut", "Quit app (⌘Q)?").lines.primary, "Quit app (⌘Q)?")
        XCTAssertNil(card("Keyboard shortcut", "Quit app (⌘Q)?").lines.secondary)
        XCTAssertEqual(card("Close Spotify", "Unsaved queue is kept").lines.primary, "Close Spotify")
        XCTAssertEqual(card("Close Spotify", "Unsaved queue is kept").lines.secondary, "Unsaved queue is kept")
    }

    /// Writes every surface in both appearances to CONSISTENCY_RENDER_DIR for a reviewer to read side by side.
    @MainActor func testRenderAllSurfaces() throws {
        guard let dir = ProcessInfo.processInfo.environment["CONSISTENCY_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("CONSISTENCY_RENDER_DIR not set")
        }
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        func review(_ title: String, _ summary: String) -> ActionReviewRequest {
            ActionReviewRequest(commandID: "k", kind: .hotkey, title: title, summary: summary, targetDescription: "",
                                sourceObservation: c.publishFreshFixtureObservation())
        }
        let cards = [("card-shortcut", review("Keyboard shortcut", "Quit app (⌘Q)?")),
                     ("card-two-line", review("Close Spotify", "Quits the app; unsaved songs in the queue are kept")),
                     ("card-long", review(ActionReviewCardTests.long, ActionReviewCardTests.long))]
        // Overlay scenes: (name, prompts, canvas size, local origin of the crop shown)
        let small = CGSize(width: 760, height: 260)
        let scenes: [(String, [ConfirmPromptState], CGSize, CGPoint)] = [
            ("strip", [prompt("Quit app (⌘Q)?", anchor: CGPoint(x: 380, y: 130), hasTarget: false)], small, .zero),
            ("strip-long", [prompt(ActionReviewCardTests.long, anchor: CGPoint(x: 380, y: 130), hasTarget: false)], small, .zero),
            ("target", [prompt("Send email", anchor: CGPoint(x: 380, y: 80), rect: CGRect(x: 330, y: 62, width: 100, height: 34))], small, .zero),
            ("target-long", [prompt(Self.long, anchor: CGPoint(x: 380, y: 80), rect: CGRect(x: 330, y: 62, width: 100, height: 34))], small, .zero),
            ("corner", [prompt(Self.long, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)], screen,
             CGPoint(x: screen.width - small.width, y: screen.height - small.height)),
        ]
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            let bg = scheme == .dark ? Color(white: 0.12) : Color(white: 0.93)
            for (name, r) in cards {
                let card = ActionReviewCardView(review: r, onApprove: {}, onCancel: {}).environment(\.liveStaticRender, true)
                try LiveSnapshotRenderer.renderPNG(ZStack { bg; card.frame(width: 380) }.environment(\.colorScheme, scheme),
                                                   size: CGSize(width: 412, height: 80),
                                                   to: dir.appendingPathComponent("\(name)-\(suffix).png"))
            }
            for (name, prompts, canvas, origin) in scenes {
                // The fake button the well frames, so the clear opening reads against something.
                let buttons = prompts.compactMap(\.targetRectCG)
                let overlay = Canvas { ctx, _ in
                    ctx.translateBy(x: -origin.x, y: -origin.y)
                    for b in buttons {
                        ctx.fill(Path(roundedRect: b, cornerRadius: 6), with: .color(.accentColor))
                        ctx.draw(Text("Send").font(.system(size: 12, weight: .semibold)).foregroundColor(.white),
                                 at: CGPoint(x: b.midX, y: b.midY))
                    }
                    ConfirmPill.draw(prompts, now: 3, canvas: canvas, dark: scheme == .dark, reduceMotion: true,
                                     composerShowsCard: false, toLocal: { $0 }, context: &ctx)
                }
                try LiveSnapshotRenderer.renderPNG(ZStack { bg; overlay }.environment(\.colorScheme, scheme), size: small,
                                                   to: dir.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }
    }
}

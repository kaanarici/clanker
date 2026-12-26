import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Confirmation overlay geometry, pixel containment, composer/overlay handoff, and full decision text preservation.
final class ConfirmOverlayTests: XCTestCase {
    private let canvas = CGSize(width: 1440, height: 900)
    private let cornerButton = CGRect(x: 1360, y: 866, width: 76, height: 28)
    private static let longLabel = "Click Share & Send to send Q4 Launch Brief externally?"

    static let longWindow = "Spotify Premium — Liked Songs — Late Night Drives, Rainy Mornings and Everything In Between (2,431 songs)"
    static let archive = "Finder — Shared Drive — Marketing — Archive — 2026 — Q4 Launch (Final, Do Not Edit)"
    static let deleteText = "Move 14 reviewed files to the Trash: Q4-launch-brief-final-v7.key, Q4-launch-brief-final-v7 (copy).key, "
        + "budget-forecast-2027-draft.numbers, board-deck-appendix-notes.pages, invoice-0042-acme.pdf, invoice-0043-acme.pdf, "
        + "invoice-0044-acme.pdf, team-offsite-photos.zip, onboarding-checklist-old.docx, legacy-export-2024.csv, "
        + "contracts-signed-scan.pdf, roadmap-H1-2027.key and 2 more from “Shared Drive / Marketing / Archive 2026”"
    static let sendText = "Send the reply “Re: Q4 launch brief — final numbers, owners and the revised timeline for every regional team” "
        + "with 3 attachments to all 37 recipients of the thread, including the external list partners-emea@acme-distribution.example"

    struct NoReview: Error { let args: String }
    struct DecisionCase { let name: String; let review: ActionReviewRequest; let target: CGPoint? }

    static func decide(_ tool: TerraToolName, _ args: [String: Any], window: String) throws -> DecisionCase {
        let session = LiveSessionCoordinator()
        var stream = ToolCallStream()
        let bounds = CGRect(x: 40, y: 40, width: 700, height: 500)
        let transform = CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900,
                                            targetBoundsCG: bounds, imagePixelSize: bounds.size)
        let obs = Observation(frameID: 1, epoch: 0, displayGeneration: 0, windowID: 42, windowTitle: window,
                              windowBoundsCG: bounds, transform: transform, snapshotID: "frame-1", contentID: 1)
        session.registerObservation(obs)
        let id = UUID().uuidString
        let context = TurnContext(rev: session.steeringRevision, obs: obs)
        for update in stream.begin(itemID: id, callID: id, tool: tool, responseID: id, context: context) { _ = session.ingest(update) }
        let call = try XCTUnwrap(stream.take(id))
        let ready = try XCTUnwrap(stream.finish(call, args: args).last)
        guard case .reviewRequired(let review) = session.ingest(ready) else { throw NoReview(args: "\(args)") }
        let target = review.kind == .hotkey ? nil : session.pendingReviewTargetPointCG
        return DecisionCase(name: "\(tool)", review: review, target: target)
    }

    static func cases() throws -> [(String, DecisionCase)] {
        [("quit-shortcut", try decide(.key, ["keys": "cmd+q"], window: longWindow)),
         ("empty-trash-shortcut", try decide(.key, ["keys": "cmd+shift+backspace"], window: archive)),
         ("reviewed-delete", try decide(.click, ["x": 0.82, "y": 0.9, "review": deleteText], window: archive)),
         ("reviewed-send", try decide(.key, ["keys": "cmd+return", "review": sendText], window: longWindow))]
    }

    static func prompt(_ c: DecisionCase) -> ConfirmPromptState {
        let bounds = c.review.sourceObservation.windowBoundsCG
        var p = ConfirmPromptState(id: c.review.commandID, anchorCG: c.target ?? CGPoint(x: bounds.midX, y: bounds.midY),
                                   text: c.review.summary, createdAtSec: 0, durationSec: 8, outcome: .waiting)
        p.hasTarget = c.target != nil
        p.usesComposerCard = true
        return p
    }

    private func prompt(_ text: String, anchor: CGPoint, rect: CGRect? = nil, hasTarget: Bool = true,
                        id: String = "c", usesCard: Bool = false) -> ConfirmPromptState {
        var p = ConfirmPromptState(id: id, anchorCG: anchor, text: text, createdAtSec: 0, durationSec: 8,
                                   outcome: .waiting, targetRectCG: rect)
        p.hasTarget = hasTarget
        p.usesComposerCard = usesCard
        return p
    }

    private func rects(_ p: ConfirmPromptState, canvas: CGSize? = nil) -> [CGRect] {
        ConfirmPill.occupiedRects([p], canvas: canvas ?? self.canvas, toLocal: { $0 })
    }

    private func assertReadsTitleTabAllowEscCancel(_ bar: ConfirmPill.StripLayout, _ name: String) {
        let parts = [bar.titleRect, bar.tabKey, bar.allowLabel, bar.escKey, bar.cancelLabel]
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX, name) }
        for part in parts { XCTAssertTrue(bar.rect.insetBy(dx: -0.5, dy: -0.5).contains(part), "\(name): \(part) outside") }
    }

    // MARK: Layout & Consistency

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
        assertReadsTitleTabAllowEscCancel(strip, "untargeted")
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
        let p = prompt(Self.longLabel, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)
        let layout = try XCTUnwrap(ConfirmPill.layout(p, canvas: canvas, toLocal: { $0 }))
        XCTAssertNil(layout.strip)
        XCTAssertEqual(layout.well?.rect, cornerButton.insetBy(dx: -9, dy: -9))
        let hint = try XCTUnwrap(layout.hint).rect
        XCTAssertTrue(CGRect(origin: .zero, size: canvas).insetBy(dx: 8, dy: 8).contains(hint))
        XCTAssertFalse(hint.intersects(cornerButton.insetBy(dx: -9, dy: -9)))
        XCTAssertEqual(rects(p), [cornerButton.insetBy(dx: -9, dy: -9), hint])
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
        XCTAssertEqual(ConfirmPill.stripLayout("Quit app (⌘Q)?", canvas: CGSize(width: 760, height: 220)).title, "Quit app (⌘Q)?")
    }

    func testHelperTagStepsClearOfStrip() {
        let p = prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false)
        let taken = rects(p)
        let size = CGSize(width: 110, height: 22)
        let cursor = CGPoint(x: taken[0].midX, y: taken[0].midY)
        let spot = HelperShardsRenderer.tagOrigin(size: size, cursor: cursor, canvas: canvas, taken: taken)
        XCTAssertFalse(CGRect(origin: spot, size: size).intersects(taken[0]))
    }

    func testTargetHintAndStripShareWordsAndOrderAndNameTheAction() throws {
        for text in ["Send email", Self.longLabel] {
            let strip = try XCTUnwrap(ConfirmPill.layout(prompt(text, anchor: CGPoint(x: 720, y: 400), hasTarget: false),
                                                         canvas: canvas, toLocal: { $0 })?.strip)
            let hint = try XCTUnwrap(ConfirmPill.layout(prompt(text, anchor: CGPoint(x: 400, y: 300)),
                                                        canvas: canvas, toLocal: { $0 })?.hint)
            XCTAssertEqual(hint.title, strip.title, "target and strip name the action differently")
            XCTAssertNotEqual(hint.title.lowercased(), "to confirm")
            assertReadsTitleTabAllowEscCancel(strip, "strip \(text)")
            assertReadsTitleTabAllowEscCancel(hint, "hint \(text)")
            XCTAssertLessThanOrEqual(hint.rect.width, ConfirmPill.hintMaxWidth)
        }
    }

    func testCornerWellKeepsHitRectButDrawsRingInsideScreenAndOffButton() throws {
        let p = prompt(Self.longLabel, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)
        let well = try XCTUnwrap(ConfirmPill.layout(p, canvas: canvas, toLocal: { $0 })?.well)
        XCTAssertEqual(well.rect, cornerButton.insetBy(dx: -9, dy: -9), "hit margin changed")
        let drawn = ConfirmPill.drawnWell(well, canvas: canvas)
        let bounds = CGRect(origin: .zero, size: canvas)
        XCTAssertTrue(bounds.contains(drawn.well), "well body leaves the screen")
        XCTAssertTrue(bounds.contains(drawn.rim.insetBy(dx: -1.25, dy: -1.25)), "ring stroke leaves the screen")
        XCTAssertTrue(drawn.rim.insetBy(dx: 1.25, dy: 1.25).contains(cornerButton), "ring stroke covers the button")
        let mid = try XCTUnwrap(ConfirmPill.layout(prompt("Send", anchor: CGPoint(x: 400, y: 300), rect: CGRect(x: 360, y: 280, width: 80, height: 40)),
                                                   canvas: canvas, toLocal: { $0 })?.well)
        let midDrawn = ConfirmPill.drawnWell(mid, canvas: canvas)
        XCTAssertEqual(midDrawn.well, mid.rect)
        XCTAssertEqual(midDrawn.rim, mid.rect.insetBy(dx: 3.5, dy: 3.5))
    }

    @MainActor func testCornerRingPixelsStayOnScreen() throws {
        _ = NSApplication.shared
        let p = prompt(Self.longLabel, anchor: CGPoint(x: 1398, y: 880), rect: cornerButton)
        let pad: CGFloat = 40
        let view = Canvas { ctx, _ in
            ConfirmPill.draw([p], now: 4, canvas: self.canvas, dark: false, reduceMotion: true, composerShowsCard: false,
                             toLocal: { $0 }, context: &ctx)
        }
        let r = ImageRenderer(content: view.frame(width: canvas.width + pad, height: canvas.height + pad))
        r.scale = 1
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        var outside = 0, inside = 0
        for y in Int(canvas.height - 60)..<rep.pixelsHigh {
            for x in Int(canvas.width - 120)..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.3,
                      c.saturationComponent > 0.35 else { continue }
                if x >= Int(canvas.width) || y >= Int(canvas.height) { outside += 1 } else { inside += 1 }
            }
        }
        XCTAssertGreaterThan(inside, 20, "ring not drawn")
        XCTAssertEqual(outside, 0, "ring drawn past the screen edge")
    }

    @MainActor func testCardDropsGenericShortcutHeadingAndKeepsRealTitles() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        func card(_ title: String, _ summary: String) -> ActionReviewCardView {
            ActionReviewCardView(review: ActionReviewRequest(commandID: "k", kind: .hotkey, title: title, summary: summary,
                                                             sourceObservation: c.publishFreshFixtureObservation()),
                                 onApprove: {}, onCancel: {})
        }
        XCTAssertEqual(card("Keyboard shortcut", "Quit app (⌘Q)?").lines.primary, "Quit app (⌘Q)?")
        XCTAssertNil(card("Keyboard shortcut", "Quit app (⌘Q)?").lines.secondary)
        XCTAssertEqual(card("Close Spotify", "Unsaved queue is kept").lines.primary, "Close Spotify")
        XCTAssertEqual(card("Close Spotify", "Unsaved queue is kept").lines.secondary, "Unsaved queue is kept")
    }

    // MARK: Composer Card vs Overlay Strip Handoff

    func testEveryCombination() {
        for target in [false, true] {
            for card in [false, true] {
                for composer in [false, true] {
                    let p = prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420),
                                   rect: target ? CGRect(x: 700, y: 400, width: 40, height: 20) : nil,
                                   hasTarget: target, id: "c", usesCard: card)
                    let hidden = composer && card && !target
                    let shown = ConfirmPill.onOverlay([p], composerShowsCard: composer).map(\.id)
                    XCTAssertEqual(shown, hidden ? [] : ["c"], "target=\(target) card=\(card) composer=\(composer)")
                    let occupied = ConfirmPill.occupiedRects([p], canvas: canvas, composerShowsCard: composer, toLocal: { $0 })
                    XCTAssertEqual(occupied.isEmpty, hidden, "target=\(target) card=\(card) composer=\(composer)")
                }
            }
        }
    }

    func testOnlyTheCardPromptDropsAmongOthers() {
        let prompts = [
            prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false, id: "policy", usesCard: true),
            prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false, id: "model", usesCard: false),
            prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), rect: CGRect(x: 700, y: 400, width: 40, height: 20), hasTarget: true, id: "well", usesCard: true),
        ]
        XCTAssertEqual(ConfirmPill.onOverlay(prompts, composerShowsCard: true).map(\.id), ["model", "well"])
        XCTAssertEqual(ConfirmPill.onOverlay(prompts, composerShowsCard: false).map(\.id), ["policy", "model", "well"])
    }

    func testSharedFlagDrivesDefaultsAndFoldsBackToStrip() {
        let p = prompt("Close Spotify", anchor: CGPoint(x: 720, y: 420), hasTarget: false, id: "c", usesCard: true)
        XCTAssertEqual(ConfirmPill.occupiedRects([p], canvas: canvas, toLocal: { $0 }).count, 1)
        XCTAssertTrue(ConfirmPill.occupiedRects([p], canvas: canvas, composerShowsCard: true, toLocal: { $0 }).isEmpty)
        XCTAssertEqual(ConfirmPill.occupiedRects([p], canvas: canvas, composerShowsCard: false, toLocal: { $0 }).count, 1)
    }

    @MainActor func testExactlyOneSurfaceWhileEditorOpensAndClosesAndComposerFolds() throws {
        _ = NSApplication.shared
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let review = ActionReviewRequest(commandID: "quit-1", kind: .hotkey, title: "Keyboard shortcut", summary: "Quit app (⌘Q)?",
                                         sourceObservation: c.publishFreshFixtureObservation())
        c.isSessionRunning = true
        c.pendingReview = review
        c.activeConfirm = (id: review.commandID, anchorCG: .zero, label: "Quit app (⌘Q)?")
        c.taskLabel = "Waiting for you"
        let flight = ComposerFlight()
        c.composerShowsReviewCard = true
        let view = ComposerDockView(controller: c, flight: flight)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 680, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        defer { window.contentView = nil }
        func policyPrompt(_ id: String) -> ConfirmPromptState {
            prompt("Quit app (⌘Q)?", anchor: CGPoint(x: 720, y: 450), hasTarget: false, id: id, usesCard: true)
        }
        func strips() -> Int { ConfirmPill.onOverlay([policyPrompt(review.commandID)], composerShowsCard: c.composerShowsReviewCard).count }
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(4)
            repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } while !done() && Date() < deadline
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        NotificationCenter.default.post(name: ComposerDockView.editorRequest, object: true)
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
        settle { !c.composerShowsReviewCard }
        XCTAssertFalse(c.composerShowsReviewCard, "resolved review leaves no card claim behind")
        var well = policyPrompt("w"); well.hasTarget = true
        var model = policyPrompt("m"); model.usesComposerCard = false
        XCTAssertEqual(ConfirmPill.onOverlay([well, model], composerShowsCard: true).map(\.id), ["w", "m"])
    }

    // MARK: Full Decision Preservation

    func testOverlayBarsShowTheWholeDecisionOrKeepBothEnds() throws {
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 800, height: 600)] {
            for (name, c) in try Self.cases() {
                let p = Self.prompt(c)
                let layout = try XCTUnwrap(ConfirmPill.layout(p, canvas: size, toLocal: { $0 }), name)
                let bar = try XCTUnwrap(layout.strip ?? layout.hint, name)
                let full = ConfirmPill.stripTitle(p.text)
                let needed = ConfirmPill.wrapped(bar.title, font: ConfirmPill.stripFont, width: bar.titleRect.width - 1).height
                XCTAssertLessThanOrEqual(needed, bar.titleRect.height + 0.5, "\(name) @\(size): drawn text is cut off silently")
                XCTAssertTrue(bar.title.hasPrefix(String(full.prefix(14))), "\(name): lost the action — \(bar.title)")
                XCTAssertTrue(bar.title.hasSuffix(String(full.suffix(24))), "\(name): lost the destination — \(bar.title)")
                assertReadsTitleTabAllowEscCancel(bar, name)
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(bar.rect), "\(name): bar off screen")
                XCTAssertLessThanOrEqual(bar.rect.width, layout.strip != nil ? ConfirmPill.stripMaxWidth : ConfirmPill.hintMaxWidth)
                XCTAssertLessThanOrEqual(bar.rect.height, 5 * ConfirmPill.lineHeight(ConfirmPill.stripFont) + 24, "\(name): bar unbounded")
            }
        }
    }
}

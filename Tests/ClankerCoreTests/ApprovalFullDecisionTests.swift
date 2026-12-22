@testable import ClankerCore
@testable import ClankerUI
import SwiftUI
import XCTest

/// Long approvals never silently lose the action or where it lands. Reviews come from the real coordinator
/// (guarded shortcut, reviewed multi-file delete, reviewed send) on windows with very long names, then go
/// through the overlay's real layout: the fallback strip and the hint beside a target.
final class ApprovalFullDecisionTests: XCTestCase {
    static let longWindow = "Spotify Premium — Liked Songs — Late Night Drives, Rainy Mornings and Everything In Between (2,431 songs)"
    static let archive = "Finder — Shared Drive — Marketing — Archive — 2026 — Q4 Launch (Final, Do Not Edit)"
    static let deleteText = "Move 14 reviewed files to the Trash: Q4-launch-brief-final-v7.key, Q4-launch-brief-final-v7 (copy).key, "
        + "budget-forecast-2027-draft.numbers, board-deck-appendix-notes.pages, invoice-0042-acme.pdf, invoice-0043-acme.pdf, "
        + "invoice-0044-acme.pdf, team-offsite-photos.zip, onboarding-checklist-old.docx, legacy-export-2024.csv, "
        + "contracts-signed-scan.pdf, roadmap-H1-2027.key and 2 more from “Shared Drive / Marketing / Archive 2026”"
    static let sendText = "Send the reply “Re: Q4 launch brief — final numbers, owners and the revised timeline for every regional team” "
        + "with 3 attachments to all 37 recipients of the thread, including the external list partners-emea@acme-distribution.example"

    struct NoReview: Error { let args: String }
    struct Case { let name: String; let review: ActionReviewRequest; let target: CGPoint? }

    /// One fresh coordinator per decision, exactly as the controller asks it.
    static func decide(_ tool: TerraToolName, _ args: [String: Any], window: String) throws -> Case {
        let session = LiveSessionCoordinator()
        var stream = ToolCallStream()
        let bounds = CGRect(x: 40, y: 40, width: 700, height: 500)
        let transform = CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900,
                                            targetBoundsCG: bounds, imagePixelSize: bounds.size)
        let obs = Observation(frameID: 1, epoch: 0, displayGeneration: 0, windowID: 42, windowTitle: window,
                              windowBoundsCG: bounds, transform: transform, snapshotID: "frame-1",
                              regionRevision: 1, targetRegionHash: 1)
        session.registerObservation(obs)
        let id = UUID().uuidString
        let context = TurnContext(rev: session.steeringRevision, obs: obs)
        for update in stream.begin(itemID: id, callID: id, tool: tool, responseID: id, context: context) { _ = session.ingest(update) }
        let call = try XCTUnwrap(stream.take(id))
        let ready = try XCTUnwrap(stream.finish(call, args: args).last)
        guard case .reviewRequired(let review) = session.ingest(ready) else {
            throw NoReview(args: "\(args)")
        }
        let target = review.kind == .hotkey ? nil : session.pendingReviewTargetPointCG
        return Case(name: "\(tool)", review: review, target: target)
    }

    static func cases() throws -> [(String, Case)] {
        [("quit-shortcut", try decide(.key, ["keys": "cmd+q"], window: longWindow)),
         ("empty-trash-shortcut", try decide(.key, ["keys": "cmd+shift+backspace"], window: archive)),
         ("reviewed-delete", try decide(.click, ["x": 0.82, "y": 0.9, "review": deleteText], window: archive)),
         ("reviewed-send", try decide(.key, ["keys": "cmd+return", "review": sendText], window: longWindow))]
    }

    /// The prompt the controller hands the overlay for a policy review: the summary, untargeted for shortcuts.
    static func prompt(_ c: Case) -> ConfirmPromptState {
        let bounds = c.review.sourceObservation.windowBoundsCG
        var p = ConfirmPromptState(id: c.review.commandID, anchorCG: c.target ?? CGPoint(x: bounds.midX, y: bounds.midY),
                                   text: c.review.summary, createdAtSec: 0, durationSec: 8, outcome: .waiting)
        p.hasTarget = c.target != nil
        p.usesComposerCard = true
        return p
    }

    /// Whatever the bar draws fits its rect, and still opens with the action and ends with the destination.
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
                // Explicit keys and bounds hold: in order, inside the bar, the bar on screen and within its width.
                let parts = [bar.titleRect, bar.tabKey, bar.allowLabel, bar.escKey, bar.cancelLabel]
                for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX, name) }
                for part in parts { XCTAssertTrue(bar.rect.insetBy(dx: -0.5, dy: -0.5).contains(part), "\(name): \(part) outside bar") }
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(bar.rect), "\(name): bar off screen")
                XCTAssertLessThanOrEqual(bar.rect.width, layout.strip != nil ? ConfirmPill.stripMaxWidth : ConfirmPill.hintMaxWidth)
                XCTAssertLessThanOrEqual(bar.rect.height, 5 * ConfirmPill.lineHeight(ConfirmPill.stripFont) + 24, "\(name): bar unbounded")
            }
        }
    }

    /// Before/after evidence: the composer card at rest and the overlay bar, light and dark, with the real reviews.
    @MainActor func testRenderApprovalSurfaces() throws {
        let dir = ProcessInfo.processInfo.environment["APPROVAL_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let canvas = CGSize(width: 800, height: 600)
        for (name, c) in try Self.cases() {
            for dark in [false, true] {
                let scheme: ColorScheme = dark ? .dark : .light
                let tag = "\(name)-\(dark ? "dark" : "light")"
                let card = ActionReviewCardView(review: c.review, onApprove: {}, onCancel: {})
                let cardScene = ZStack(alignment: .top) { Color(white: dark ? 0.12 : 0.93); card.padding(16) }
                    .environment(\.liveStaticRender, true).environment(\.colorScheme, scheme)
                try LiveSnapshotRenderer.renderPNG(cardScene, size: CGSize(width: 412, height: 80),
                                                   to: dir.appendingPathComponent("card-\(tag).png"))
                let p = Self.prompt(c)
                let overlay = Canvas { ctx, size in
                    ConfirmPill.draw([p], now: 2, canvas: size, dark: dark, reduceMotion: true, composerShowsCard: false,
                                     toLocal: { $0 }, context: &ctx)
                }
                let overlayScene = ZStack { Color(white: dark ? 0.16 : 0.86); overlay }.environment(\.colorScheme, scheme)
                try LiveSnapshotRenderer.renderPNG(overlayScene, size: canvas, scale: 1,
                                                   to: dir.appendingPathComponent("overlay-\(tag).png"))
                for surface in ["card", "overlay"] {
                    let file = dir.appendingPathComponent("\(surface)-\(tag).png")
                    XCTAssertNotNil(NSImage(contentsOf: file), "Missing or undecodable \(file.lastPathComponent)")
                }
            }
        }
    }
}

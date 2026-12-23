import CoreGraphics
import XCTest
@testable import ClankerCore

/// The agent cursor flies within a display, hops softly across displays (fade and shrink out, fade
/// and grow in), never pops, and stays where it last acted between actions.
final class CursorJumpTests: XCTestCase {
    private let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let above = CGRect(x: 600, y: -1440, width: 2560, height: 1440)

    private func stage() -> OverlayStageEngine {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [laptop, above]
        return s
    }

    func testItFliesWithinADisplayAndHopsAcrossDisplays() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 1)
        XCTAssertGreaterThan(cursor.moveTo(CGPoint(x: 800, y: 600), preset: .balanced, nowSec: 10), 0, "same display: it flies")
        XCTAssertNil(cursor.state.hop)
        _ = cursor.tick(nowSec: 12)
        let d = cursor.moveTo(CGPoint(x: 2000, y: -700), preset: .balanced, nowSec: 20)
        XCTAssertEqual(d, CursorHop.totalSec, accuracy: 1e-9, "other display: a short soft hop, not an instant pop")
        XCTAssertEqual(cursor.state.hop?.from, CGPoint(x: 800, y: 600))
    }

    /// No frame of a hop changes the pointer's visibility abruptly: opacity moves at most a small step
    /// per 120 Hz frame, the old pointer fades out where it was, the new one fades in at the target,
    /// and no trail streaks across.
    func testAHopNeverPops() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 800, y: 600), preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 2)
        _ = cursor.moveTo(CGPoint(x: 2000, y: -700), preset: .balanced, nowSec: 10)
        let hop = try! XCTUnwrap(cursor.state.hop)
        var prev = hop.phases(at: 10)
        XCTAssertEqual(prev.leaving.opacity, 1, accuracy: 1e-9, "starts fully visible where it was")
        var t = 10.0
        while t < 10 + CursorHop.totalSec + 0.02 {
            t += 1.0 / 120
            let p = hop.phases(at: t)
            XCTAssertLessThan(abs(p.leaving.opacity - prev.leaving.opacity), 0.2)
            XCTAssertLessThan(abs(p.arriving.opacity - prev.arriving.opacity), 0.2)
            XCTAssertLessThan(abs(p.arriving.scale - prev.arriving.scale), 0.1)
            prev = p
            let state = cursor.tick(nowSec: t).cursor
            XCTAssertEqual(state.positionCG, CGPoint(x: 2000, y: -700))
            XCTAssertTrue(state.trail.allSatisfy { $0 == CGPoint(x: 2000, y: -700) }, "no streak across the hop")
        }
        XCTAssertEqual(prev.arriving.opacity, 1, accuracy: 1e-9)
        XCTAssertNil(cursor.state.hop, "the hop is over")
    }

    func testAVisiblePointerNeverPopsEvenAtFastSpeed() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 1)
        XCTAssertGreaterThan(cursor.moveTo(CGPoint(x: 600, y: 400), preset: .fast, nowSec: 5), 0)
        XCTAssertNotNil(cursor.state.hop, "too quick to fly: it hops instead of popping")
    }

    func testReduceMotionOnlyFades() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 1)
        _ = cursor.moveTo(CGPoint(x: 600, y: 400), preset: .balanced, reduceMotion: true, nowSec: 5)
        let hop = try! XCTUnwrap(cursor.state.hop)
        XCTAssertTrue(hop.fadeOnly)
        for t in stride(from: 5.0, to: 5.3, by: 0.01) {
            XCTAssertEqual(hop.phases(at: t).leaving.scale, 1)
            XCTAssertEqual(hop.phases(at: t).arriving.scale, 1)
        }
    }

    /// Between actions the pointer goes straight from one target to the next: every point of the
    /// second flight lies on the line between them, never back toward the orb.
    func testConsecutiveActionsGoStraightToTheNextTarget() {
        let cursor = stage().cursorEngine
        let a = CGPoint(x: 300, y: 300), b = CGPoint(x: 1200, y: 800)
        _ = cursor.moveTo(a, preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 2)
        XCTAssertEqual(cursor.state.positionCG, a, "it rests where it last acted")
        let d = cursor.moveTo(b, preset: .balanced, nowSec: 10)
        var t = 10.0
        while t < 10 + d {
            t += 1.0 / 120
            let p = cursor.tick(nowSec: t).cursor.positionCG
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            XCTAssertLessThan(abs(cross) / hypot(b.x - a.x, b.y - a.y), 0.5, "on the straight path")
        }
        XCTAssertEqual(cursor.tick(nowSec: t + 0.1).cursor.positionCG, b)
    }

    func testScrollTypingAndKeysLeaveTheCursorStillWithACue() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 400, y: 400), preset: .balanced, nowSec: 0)
        _ = cursor.tick(nowSec: 2)
        cursor.emitGesture(.scroll(dx: 0, dy: -1), durationSec: 0.7, nowSec: 3)
        cursor.emitGesture(.typing, durationSec: 1, nowSec: 3)
        var state = cursor.tick(nowSec: 3.3).cursor
        XCTAssertEqual(state.gestures.count, 2)
        XCTAssertEqual(state.positionCG, CGPoint(x: 400, y: 400), "the pointer stays put")
        state = cursor.tick(nowSec: 4.5).cursor
        XCTAssertTrue(state.gestures.isEmpty, "cues fade and go")
        XCTAssertEqual(LiveCompanionController.scrollVector("up").dy, -1)
        XCTAssertEqual(LiveCompanionController.scrollVector("down").dy, 1)
    }

    func testADragCarriesThePointerHeldDown() {
        let cursor = stage().cursorEngine
        _ = cursor.moveTo(CGPoint(x: 300, y: 300), preset: .balanced, nowSec: 0)
        cursor.carry(to: CGPoint(x: 700, y: 300))
        var t = 0.0, sawHolding = false
        while t < 3 {
            t += 1.0 / 120
            let s = cursor.tick(nowSec: t).cursor
            if s.holding { sawHolding = true; XCTAssertEqual(s.positionCG.y, 300, accuracy: 0.5) }
        }
        XCTAssertTrue(sawHolding)
        XCTAssertEqual(cursor.state.positionCG, CGPoint(x: 700, y: 300))
        XCTAssertFalse(cursor.state.holding, "lets go at the end")
    }

    /// Stop on the way to a drag's start, or in the middle of the drag: the pointer stays where it is.
    func testStopEndsADragWhereverItIs() {
        for stopAt in [0.05, 0.6] {
            let cursor = stage().cursorEngine
            _ = cursor.moveTo(CGPoint(x: 300, y: 300), preset: .balanced, nowSec: 0)
            cursor.carry(to: CGPoint(x: 900, y: 300))
            for t in stride(from: 0.0, through: stopAt, by: 1.0 / 120) { cursor.tick(nowSec: t) }
            cursor.haltImmediately()
            let there = cursor.state.positionCG
            for t in stride(from: stopAt, through: 3, by: 1.0 / 120) { cursor.tick(nowSec: t) }
            XCTAssertEqual(cursor.state.positionCG, there, "it went on dragging after Stop")
            XCTAssertFalse(cursor.state.holding)
        }
    }

    /// The pen lifts, and nothing is left to redraw.
    func testThePointerRestsOnceADrawingIsDone() {
        let s = stage()
        s.upsertStroke(id: "line", kind: .line, pointsCG: [CGPoint(x: 200, y: 200), CGPoint(x: 700, y: 500)], style: InkStyle(), isFinalized: true, nowSec: 0)
        for t in stride(from: 0.0, through: 6, by: 1.0 / 120) { _ = s.tick(nowSec: t) }
        XCTAssertFalse(s.hasActiveAnimation(at: 6), "every frame is still drawn")
    }

    /// Erased or dismissed a moment ago and drawn again under the same name: it is there, not fading away.
    func testADrawingMadeAgainWhileTheOldOneFadesStays() {
        let s = stage()
        let points = [CGPoint(x: 200, y: 200), CGPoint(x: 400, y: 200)]
        func draw(_ now: Double) {
            s.upsertStroke(id: "named-a", kind: .line, pointsCG: points, style: InkStyle(), isFinalized: true, nowSec: now)
            s.upsertLabel(id: "named-b", anchorCG: CGPoint(x: 900, y: 600), text: "Here", nowSec: now)
        }
        draw(0)
        for t in stride(from: 0.0, through: 3, by: 1.0 / 60) { _ = s.tick(nowSec: t) }
        s.erase(alongCG: points, radius: 20)
        s.dismissLabel(id: "named-b")
        _ = s.tick(nowSec: 3.02)
        draw(3.03)
        for t in stride(from: 3.03, through: 6, by: 1.0 / 60) { _ = s.tick(nowSec: t) }
        let shown = s.tick(nowSec: 6.02)
        XCTAssertEqual(shown.strokes.map(\.id), ["named-a"])
        XCTAssertEqual(shown.labels.map(\.visibleText), ["Here"])
    }
}

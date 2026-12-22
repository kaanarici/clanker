import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// The agent cursor is one continuous thing: a new target mid-flight bends its path instead of
/// stopping it dead, a click never yanks it ahead, its body gives like liquid in motion and settles,
/// and its tip stays on the hotspot throughout.
final class CursorContinuityTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func cursor(at p: CGPoint) -> CursorMotionEngine {
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [screen]
        let e = stage.cursorEngine
        _ = e.moveTo(p, preset: .balanced, nowSec: 0)
        _ = e.tick(nowSec: 3)
        return e
    }

    /// Flying right at speed, a new target behind it: the next frame still moves right at a good share
    /// of its speed, then curves round and lands on time.
    func testAReversalMidFlightKeepsMomentum() {
        let e = cursor(at: CGPoint(x: 200, y: 500))
        _ = e.moveTo(CGPoint(x: 1300, y: 500), preset: .balanced, nowSec: 10)
        var t = 10.0
        while t < 10.15 { t += 1.0 / 120; _ = e.tick(nowSec: t) }
        let before = e.state.velocityCG
        XCTAssertGreaterThan(before.x, 1500, "mid-flight at speed")
        let back = CGPoint(x: 300, y: 560)
        let d = e.moveTo(back, preset: .balanced, nowSec: t)
        let start = t
        t += 1.0 / 120
        let after = e.tick(nowSec: t).cursor.velocityCG
        XCTAssertGreaterThan(after.x, before.x * 0.35, "it keeps going its old way for a beat, never stops dead")
        var furthest = e.state.positionCG.x
        let turnFrom = e.state.positionCG.x
        while t < start + d - 1e-6 { t += 1.0 / 120; furthest = max(furthest, e.tick(nowSec: min(t, start + d - 1e-6)).cursor.positionCG.x) }
        XCTAssertLessThanOrEqual(furthest - turnFrom, CursorMotionEngine.maxCarryBulge, "a short drift, then it turns")
        XCTAssertEqual(e.tick(nowSec: start + d).cursor.positionCG, back, "lands exactly on the target, on time")
    }

    /// The old momentum is a bend, never a wild detour: drift past the straight path stays small even
    /// from top speed.
    func testCarriedMomentumIsCapped() {
        let c = CursorMotionEngine.carry(velocity: CGPoint(x: 9000, y: 0), duration: 0.4)
        XCTAssertLessThanOrEqual(hypot(c.x, c.y) * CursorMotionEngine.bend(0.25), CursorMotionEngine.maxCarryBulge + 1e-6)
        XCTAssertEqual(CursorMotionEngine.bend(0), 0)
        XCTAssertEqual(CursorMotionEngine.bend(1), 0)
    }

    /// Irregular bursts that change direction mid-flight never fling the pointer off: every frame stays
    /// within the targets' bounds plus the capped drift, and the last move lands on its target.
    func testRapidZigZagStaysOnCourse() {
        let e = cursor(at: CGPoint(x: 860, y: 560))
        let pts = [CGPoint(x: 1400, y: 300), CGPoint(x: 300, y: 800), CGPoint(x: 1300, y: 900), CGPoint(x: 200, y: 200),
                   CGPoint(x: 900, y: 600), CGPoint(x: 1500, y: 200)]
        let bounds = (pts + [CGPoint(x: 860, y: 560)]).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            .insetBy(dx: -CursorMotionEngine.maxCarryBulge - 1, dy: -CursorMotionEngine.maxCarryBulge - 1)
        let gaps = [0.9, 0.12, 0.3, 0.09, 0.2, 0.6]
        var t = 10.0
        for (p, gap) in zip(pts, gaps) {
            _ = e.moveTo(p, preset: .balanced, nowSec: t)
            e.emitClickRipple(at: p, nowSec: t)
            let end = t + gap
            while t < end {
                t += 1.0 / 120
                let now = e.tick(nowSec: t).cursor.positionCG
                XCTAssertTrue(bounds.contains(now), "stays on course: \(now)")
            }
        }
        XCTAssertEqual(e.state.positionCG, pts.last!, "the last move lands on its target")
    }

    /// A click fired with its move must not snap the pointer to the target for a frame.
    func testAClickDoesNotYankAFlightAhead() {
        let e = cursor(at: CGPoint(x: 200, y: 200))
        _ = e.moveTo(CGPoint(x: 1000, y: 600), preset: .balanced, nowSec: 10)
        e.emitClickRipple(at: CGPoint(x: 1000, y: 600), nowSec: 10)
        let s = e.tick(nowSec: 10 + 1.0 / 120).cursor
        XCTAssertLessThan(hypot(s.positionCG.x - 200, s.positionCG.y - 200), 20, "still leaving the start")
        XCTAssertLessThan(hypot(s.velocityCG.x, s.velocityCG.y), 4000, "no bogus speed from a one-frame snap")
        XCTAssertEqual(e.ripples.last?.centerCG, CGPoint(x: 1000, y: 600), "the ripple marks the real click spot")
    }

    /// The body stretches along the travel while moving fast, squashes a touch as it stops, then is
    /// exactly still, so the overlay can stop ticking.
    func testTheBodyStretchesInMotionAndSettles() {
        let e = cursor(at: CGPoint(x: 200, y: 500))
        XCTAssertEqual(e.state.stretch, 0)
        let d = e.moveTo(CGPoint(x: 1100, y: 500), preset: .balanced, nowSec: 10)
        var t = 10.0, peak: CGFloat = 0, squash: CGFloat = 0
        while t < 10 + d {
            t += 1.0 / 120
            let s = e.tick(nowSec: t).cursor
            peak = max(peak, s.stretch)
            if s.stretch > 0.01 { XCTAssertEqual(s.stretchAngle, 0, accuracy: 1e-6, "along the travel") }
        }
        XCTAssertGreaterThan(peak, 0.08, "visible give at speed")
        XCTAssertLessThanOrEqual(peak, CursorMotionEngine.maxStretch * 1.1 + 1e-6, "restrained")
        while t < 10 + d + 0.3 { t += 1.0 / 120; squash = min(squash, e.tick(nowSec: t).cursor.stretch) }
        XCTAssertLessThan(squash, -0.002, "one soft squash as it stops")
        XCTAssertGreaterThan(squash, -peak * 0.4)
        while t < 10 + d + 1.0 { t += 1.0 / 120; _ = e.tick(nowSec: t) }
        XCTAssertEqual(e.state.stretch, 0)
        XCTAssertFalse(e.hasActiveAnimation(at: t + 1), "settled: the frame loop can pause")
    }

    func testTheGiveLooksTheSameAt60And120Hz() {
        func peak(_ hz: Double) -> CGFloat {
            let e = cursor(at: CGPoint(x: 200, y: 500))
            let d = e.moveTo(CGPoint(x: 1100, y: 500), preset: .balanced, nowSec: 10)
            var t = 10.0, m: CGFloat = 0
            while t < 10 + d + 0.3 { t += 1 / hz; m = max(m, e.tick(nowSec: t).cursor.stretch) }
            return m
        }
        XCTAssertEqual(peak(60), peak(120), accuracy: 0.02)
    }

    /// Pinned at the tip: whatever the give and direction, the tip's rounding stays where it is and the
    /// body keeps its area.
    func testTheTipStaysOnTheHotspot() {
        for angle in stride(from: 0.0, to: 2 * .pi, by: .pi / 8) {
            for amount in [-CursorMotionEngine.maxStretch / 2, CursorMotionEngine.maxStretch * 1.1] {
                let t = AgentCursorRenderer.liquid(stretch: amount, angle: angle)
                let pin = AgentCursorRenderer.tipPivot.applying(t)
                XCTAssertEqual(pin.x, AgentCursorRenderer.tipPivot.x, accuracy: 1e-6)
                XCTAssertEqual(pin.y, AgentCursorRenderer.tipPivot.y, accuracy: 1e-6)
                XCTAssertEqual(t.a * t.d - t.b * t.c, 1, accuracy: 1e-6, "keeps its area")
                var s = CursorState(visible: true)
                s.stretch = amount; s.stretchAngle = angle; s.velocityCG = CGPoint(x: cos(angle) * 3000, y: sin(angle) * 3000)
                let posed = AgentCursorRenderer.tipPivot.applying(AgentCursorRenderer.pose(s, time: 0))
                XCTAssertEqual(posed.x, AgentCursorRenderer.tipPivot.x, accuracy: 1e-6)
                XCTAssertEqual(posed.y, AgentCursorRenderer.tipPivot.y, accuracy: 1e-6)
            }
        }
    }

    func testReduceMotionNeverStretches() {
        let e = cursor(at: CGPoint(x: 200, y: 500))
        _ = e.moveTo(CGPoint(x: 1100, y: 500), preset: .balanced, reduceMotion: true, nowSec: 10)
        XCTAssertEqual(e.state.hop?.fadeOnly, true)
        var t = 10.0
        while t < 11 { t += 1.0 / 120; XCTAssertEqual(e.tick(nowSec: t).cursor.stretch, 0) }
    }

    func testHideClearsTheGive() {
        let e = cursor(at: CGPoint(x: 200, y: 500))
        _ = e.moveTo(CGPoint(x: 1100, y: 500), preset: .balanced, nowSec: 10)
        _ = e.tick(nowSec: 10.1)
        XCTAssertNotEqual(e.state.stretch, 0)
        e.hide()
        XCTAssertEqual(e.state.stretch, 0)
    }
}

// REEL-BEGIN
/// Writes a frame-exact reel of a real action burst (calm click, quick click, two reversals mid-flight)
/// when `CURSOR_REEL_DIR` is set: every 120 Hz frame as a PNG with the hotspot marked in red, plus a
/// CSV of position, speed and per-frame travel. Off screen; nothing is shown.
final class CursorContinuityReel: XCTestCase {
    @MainActor
    func testWriteContinuityReel() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["CURSOR_REEL_DIR"] else { throw XCTSkip("set CURSOR_REEL_DIR") }
        let dir = URL(fileURLWithPath: dirPath)
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        let e = stage.cursorEngine
        _ = e.moveTo(CGPoint(x: 120, y: 240), preset: .balanced, nowSec: 0)
        _ = e.tick(nowSec: 3)
        let script: [(Double, CGPoint)] = [(10.10, CGPoint(x: 560, y: 220)), (10.55, CGPoint(x: 940, y: 330)),
                                           (10.68, CGPoint(x: 320, y: 420)), (10.78, CGPoint(x: 760, y: 120))]
        var csv = ["frame,t,x,y,vx,vy,step"]
        var t = 10.0, prev = e.state.positionCG, i = 0, next = 0
        var path: [CGPoint] = []
        while t < 11.6 {
            while next < script.count, script[next].0 <= t + 1e-9 {
                _ = e.moveTo(script[next].1, preset: .balanced, nowSec: script[next].0)
                e.emitClickRipple(at: script[next].1, nowSec: script[next].0)
                next += 1
            }
            let (s, ripples) = e.tick(nowSec: t)
            path.append(s.positionCG)
            csv.append(String(format: "%d,%.4f,%.2f,%.2f,%.0f,%.0f,%.2f", i, t, s.positionCG.x, s.positionCG.y, s.velocityCG.x,
                              s.velocityCG.y, hypot(s.positionCG.x - prev.x, s.positionCG.y - prev.y)))
            prev = s.positionCG
            let trace = path
            let view = ZStack {
                Color(white: 0.93)
                Canvas { ctx, _ in
                    var line = Path(); line.addLines(trace)
                    ctx.stroke(line, with: .color(.black.opacity(0.25)), lineWidth: 1)
                    for (_, p) in script { ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(.blue.opacity(0.5))) }
                    for r in ripples { AgentCursorRenderer.drawClickPulse(in: &ctx, at: r.centerCG, progress: r.progress(at: t)) }
                    AgentCursorRenderer.draw(in: &ctx, at: s.positionCG, state: s, time: t)
                    ctx.fill(Path(ellipseIn: CGRect(x: s.positionCG.x - 1, y: s.positionCG.y - 1, width: 2, height: 2)), with: .color(.red))
                    ctx.draw(Text(String(format: "%.3fs  %4.0f pt/s", t - 10, hypot(s.velocityCG.x, s.velocityCG.y)))
                        .font(.system(size: 11).monospacedDigit()), at: CGPoint(x: 90, y: 16))
                }
            }
            _ = try LiveSnapshotRenderer.renderPNG(view, size: CGSize(width: 1000, height: 480), scale: 1,
                                                   to: dir.appendingPathComponent(String(format: "frames/f%04d.png", i)))
            t += 1.0 / 120; i += 1
        }
        try csv.joined(separator: "\n").write(to: dir.appendingPathComponent("path.csv"), atomically: true, encoding: .utf8)
    }
}

import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Agent cursor motion: momentum continuity, display hops, pace adaptation, streamed moves, travel trails, and orb handoff.
final class CursorMotionTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let above = CGRect(x: 600, y: -1440, width: 2560, height: 1440)
    private let targets = (0..<8).map { CGPoint(x: 200 + Double($0 % 4) * 380, y: $0 < 4 ? 260 : 820) }

    private struct Burst { var moves: [Double] = []; var cues: [Double] = [] }

    private func stage() -> OverlayStageEngine {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [screen, above]
        return s
    }

    private func cursor(at p: CGPoint) -> CursorMotionEngine {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [screen]
        let e = s.cursorEngine
        _ = e.moveTo(p, preset: .balanced, nowSec: 0)
        _ = e.tick(nowSec: 3)
        return e
    }

    private func burst(gap: Double, start: Double = 10, cursor: CursorMotionEngine? = nil) -> Burst {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [screen]
        let e = cursor ?? s.cursorEngine
        _ = e.moveTo(CGPoint(x: 860, y: 560), preset: .balanced, nowSec: 0)
        _ = e.tick(nowSec: 2)
        var out = Burst(), t = start
        for (i, p) in targets.enumerated() {
            let at = start + Double(i) * gap
            while t < at { t += 1.0 / 120; _ = e.tick(nowSec: t) }
            out.moves.append(e.moveTo(p, preset: .balanced, nowSec: at))
            if i.isMultiple(of: 2) {
                e.emitClickRipple(at: p, nowSec: at)
                out.cues.append(e.ripples.last!.durationSec)
            } else {
                e.emitGesture(.key, durationSec: 0.45, nowSec: at)
                out.cues.append(e.state.gestures.last!.durationSec)
            }
            let next = at + gap
            guard i > 0, i < targets.count - 1 else { continue }
            while t < next - 1e-6 { t += 1.0 / 120; _ = e.tick(nowSec: min(t, next - 1e-6)) }
            let state = e.tick(nowSec: next - 1e-6)
            XCTAssertEqual(state.cursor.positionCG, p, "gap \(gap): action \(i + 1)'s move is still in flight when action \(i + 2) fires")
            XCTAssertTrue(state.ripples.isEmpty && state.cursor.gestures.isEmpty, "gap \(gap): action \(i + 1)'s cue outlives the next action")
        }
        return out
    }

    // MARK: Continuity & Liquid Give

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

    func testCarriedMomentumIsCapped() {
        let c = CursorMotionEngine.carry(velocity: CGPoint(x: 9000, y: 0), duration: 0.4)
        XCTAssertLessThanOrEqual(hypot(c.x, c.y) * CursorMotionEngine.bend(0.25), CursorMotionEngine.maxCarryBulge + 1e-6)
        XCTAssertEqual(CursorMotionEngine.bend(0), 0)
        XCTAssertEqual(CursorMotionEngine.bend(1), 0)
    }

    func testRapidZigZagStaysOnCourse() {
        let e = cursor(at: CGPoint(x: 860, y: 560))
        let pts = [CGPoint(x: 1400, y: 300), CGPoint(x: 300, y: 800), CGPoint(x: 1300, y: 900), CGPoint(x: 200, y: 200),
                   CGPoint(x: 900, y: 600), CGPoint(x: 1500, y: 200)]
        let bounds = (pts + [CGPoint(x: 860, y: 560)]).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            .insetBy(dx: -CursorMotionEngine.maxCarryBulge - 1, dy: -CursorMotionEngine.maxCarryBulge - 1)
        let gaps = [0.9, 0.12, 0.3, 0.09, 0.2, 0.6]
        var t = 10.0, prev = e.state.positionCG
        for (p, gap) in zip(pts, gaps) {
            _ = e.moveTo(p, preset: .balanced, nowSec: t)
            e.emitClickRipple(at: p, nowSec: t)
            let end = t + gap
            while t < end {
                t += 1.0 / 120
                let now = e.tick(nowSec: t).cursor.positionCG
                XCTAssertTrue(bounds.contains(now), "stays on course: \(now)")
                XCTAssertLessThan(hypot(now.x - prev.x, now.y - prev.y), 60, "reads as motion, never a teleport")
                prev = now
            }
        }
        XCTAssertEqual(e.state.positionCG, pts.last!, "the last move lands on its target")
    }

    func testAClickDoesNotYankAFlightAhead() {
        let e = cursor(at: CGPoint(x: 200, y: 200))
        _ = e.moveTo(CGPoint(x: 1000, y: 600), preset: .balanced, nowSec: 10)
        e.emitClickRipple(at: CGPoint(x: 1000, y: 600), nowSec: 10)
        let s = e.tick(nowSec: 10 + 1.0 / 120).cursor
        XCTAssertLessThan(hypot(s.positionCG.x - 200, s.positionCG.y - 200), 20, "still leaving the start")
        XCTAssertLessThan(hypot(s.velocityCG.x, s.velocityCG.y), 4000, "no bogus speed from a one-frame snap")
        XCTAssertEqual(e.ripples.last?.centerCG, CGPoint(x: 1000, y: 600), "the ripple marks the real click spot")
    }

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

    // MARK: Hops, Drags & Gestures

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

    // MARK: Pace, Streaming, Trail Render & Orb Handoff

    func testEightActionsInOneSecondNeverWaitOnTheCursor() {
        let b = burst(gap: 1.0 / 8)
        XCTAssertTrue(b.moves.dropFirst().allSatisfy { $0 > 0.05 }, "it still flies (never pops) at full pace: \(b.moves)")
    }

    func testDurationsShrinkWithTheActionRate() {
        let rates = [2.0, 4.0, 8.0].map { burst(gap: 1 / $0) }
        for (slow, fast) in zip(rates, rates.dropFirst()) {
            XCTAssertGreaterThan(slow.moves.last!, fast.moves.last!, "moves shorten as actions come faster")
            XCTAssertGreaterThan(slow.cues.last!, fast.cues.last!, "cues shorten as actions come faster")
        }
    }

    func testASingleActionStaysCalm() {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [screen]
        let e = s.cursorEngine
        _ = burst(gap: 1.0 / 8, cursor: e)
        _ = e.tick(nowSec: 19)
        let d = e.moveTo(CGPoint(x: 1500, y: 900), preset: .balanced, nowSec: 20)
        XCTAssertEqual(d, CursorMotionEngine.computeMoveDuration(distancePoints: hypot(1500 - 1340, 900 - 820), preset: .balanced), accuracy: 1e-9)
        e.emitGesture(.key, durationSec: 0.45, nowSec: 20)
        XCTAssertEqual(e.state.gestures.last?.durationSec, 0.45)
    }

    func testReduceMotionStillNeverFlies() {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [screen]
        let e = s.cursorEngine
        _ = e.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        for i in 1...8 {
            _ = e.moveTo(targets[i - 1], preset: .balanced, reduceMotion: true, nowSec: Double(i) / 8)
            XCTAssertNotNil(e.state.hop, "Reduce Motion: a fade, never a flight")
            XCTAssertEqual(e.state.hop?.fadeOnly, true)
        }
    }

    func testPreviewAndReadyShareOneContinuousFlight() {
        for preset in [CursorSpeedPreset.fast, .balanced] {
            let start = CGPoint(x: 140, y: 100)
            let end = CGPoint(x: 1190, y: 790)
            let engine = CursorMotionEngine(initialPositionCG: start)
            _ = engine.moveTo(start, preset: preset, nowSec: 0)
            var last = engine.tick(nowSec: 1).cursor.positionCG
            var worst = 0.0
            for (i, point) in [end, start, end].enumerated() {
                let t = 2 + Double(i) * 0.6
                _ = engine.moveTo(point, preset: preset, nowSec: t)
                for frame in 0...36 {
                    let now = t + Double(frame) / 60
                    if frame == 2 { _ = engine.moveTo(point, preset: preset, nowSec: now) }
                    let next = engine.tick(nowSec: now).cursor.positionCG
                    worst = max(worst, hypot(next.x - last.x, next.y - last.y))
                    last = next
                }
                XCTAssertEqual(last, point)
            }
            XCTAssertLessThan(worst, 125, "A streamed \(preset) move jumped between 60 Hz frames")
        }
    }

    @MainActor
    func testTravelDrawsATrailWhichClearsAtRest() throws {
        func hasTrail(_ state: CursorState) throws -> Bool {
            let canvas = Canvas { ctx, _ in
                AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: 310, y: 40), state: state, time: 1.15)
            }.frame(width: 400, height: 100)
            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return (0..<bitmap.pixelsHigh).contains { y in
                (bitmap.colorAt(x: 420, y: y)?.alphaComponent ?? 0) > 0.03
            }
        }
        for preset in [CursorSpeedPreset.fast, .balanced] {
            let origin = CGPoint(x: 80, y: 80)
            let engine = CursorMotionEngine(initialPositionCG: origin)
            _ = engine.moveTo(origin, preset: preset, nowSec: 0)
            _ = engine.tick(nowSec: 0.9)
            _ = engine.moveTo(CGPoint(x: 1280, y: 80), preset: preset, nowSec: 1)
            for frame in 0...17 { _ = engine.tick(nowSec: 1 + Double(frame) / 120) }
            XCTAssertTrue(try hasTrail(engine.tick(nowSec: 1.15).cursor), "\(preset) lost its trail")
            XCTAssertFalse(try hasTrail(engine.tick(nowSec: 2).cursor))
        }
    }

    func testLaunchAndLandingAreSeamless() {
        let off = AgentCursorRenderer.bodyCentreOffset
        let rest = CGPoint(x: 70 - off.width, y: 70 - off.height)
        let e = CursorMotionEngine(initialPositionCG: rest)
        var t = 10.0, maxStep: CGFloat = 0, last = rest
        func run(_ sec: Double) -> CursorState {
            var s = e.state
            for _ in 0..<Int(sec * 120) {
                t += 1.0 / 120; s = e.tick(nowSec: t).cursor
                maxStep = max(maxStep, hypot(s.positionCG.x - last.x, s.positionCG.y - last.y)); last = s.positionCG
            }
            return s
        }
        _ = e.moveTo(CGPoint(x: 400, y: 200), preset: .balanced, nowSec: t)
        let first = run(1.0 / 120)
        XCTAssertLessThan(hypot(first.positionCG.x - rest.x, first.positionCG.y - rest.y), 12, "launch leaves the orb gradually")
        _ = run(1.5)
        let flight = e.moveTo(rest, preset: .balanced, nowSec: t)
        let landing = run(flight + 1.0 / 120)
        XCTAssertEqual(landing.positionCG.x, rest.x, accuracy: 0.01)
        XCTAssertLessThan(abs(landing.stretch), 0.01, "the pointer must look like the resting mark when it swaps in")
        XCTAssertLessThan(maxStep, 40)
    }

    func testFlightCurveDurationCapsHotspotAndIdleWave() {
        XCTAssertGreaterThan(CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .deliberate),
                             CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .balanced))
        XCTAssertEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .fast), 0)
        XCTAssertEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .deliberate, reduceMotion: true), 0)
        XCTAssertLessThanOrEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 5000, preset: .balanced), 0.7)
        XCTAssertLessThanOrEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 5000, preset: .deliberate), 0.95)

        XCTAssertEqual(CursorMotionEngine.flightCurve(0), 0)
        XCTAssertEqual(CursorMotionEngine.flightCurve(1), 1, accuracy: 1e-9)
        let speeds = stride(from: 0.0, to: 1.0, by: 0.02).map { CursorMotionEngine.flightCurve($0 + 0.02) - CursorMotionEngine.flightCurve($0) }
        let peak = speeds.indices.max { speeds[$0] < speeds[$1] }!
        XCTAssertLessThan(speeds.first!, speeds[peak] * 0.2)
        XCTAssertLessThan(speeds.last!, speeds[peak] * 0.1)
        XCTAssertLessThan(peak, speeds.count / 2)

        let box = AgentCursorRenderer.makeCursorPath().boundingBox
        XCTAssertEqual(box.minX, 0, accuracy: 0.6); XCTAssertEqual(box.minY, 0, accuracy: 0.6); XCTAssertLessThan(box.maxY, 23)

        let trailEngine = CursorMotionEngine(initialPositionCG: .zero)
        var tt = 50.0
        let d = trailEngine.moveTo(CGPoint(x: 900, y: 0), preset: .balanced, nowSec: tt)
        var trailState = trailEngine.tick(nowSec: tt).cursor
        while tt < 50 + d * 0.4 { tt += 1.0 / 120; trailState = trailEngine.tick(nowSec: tt).cursor }
        XCTAssertGreaterThan(trailState.trail.count, 3)
        XCTAssertEqual(trailState.trail.last, trailState.positionCG)
        XCTAssertGreaterThan(AgentCursorRenderer.pose(trailState, time: tt).a, 1)
        while tt < 50 + d + 0.3 { tt += 1.0 / 120; trailState = trailEngine.tick(nowSec: tt).cursor }
        XCTAssertLessThan(trailState.trail.map { hypot($0.x - trailState.positionCG.x, $0.y - trailState.positionCG.y) }.max() ?? 0, 0.5)

        let rest = CursorState(positionCG: .zero, visible: true)
        for time in [0.0, 0.7, 1.9] { XCTAssertEqual(CGPoint.zero.applying(AgentCursorRenderer.pose(rest, time: time)), .zero) }
        let pin = AgentCursorRenderer.tipPivot
        for wave: CGFloat in [-0.07, -0.02, 0.03, 0.07] {
            let moved = pin.applying(AgentCursorRenderer.pose(rest, time: 0, wave: wave))
            XCTAssertEqual(moved.x, pin.x, accuracy: 1e-9); XCTAssertEqual(moved.y, pin.y, accuracy: 1e-9)
        }
        for s in stride(from: 0.0, through: 1.4, by: 0.1) { XCTAssertEqual(AgentCursorRenderer.waveAngle(stillFor: s), 0) }
        let degrees = stride(from: 0.0, through: 60, by: 1.0 / 60).map { abs(AgentCursorRenderer.waveAngle(stillFor: $0)) * 180 / .pi }
        XCTAssertGreaterThan(degrees.max()!, 2); XCTAssertLessThan(degrees.max()!, 3.5)

        let idle = CursorIdle(), calm = CursorIdle()
        var s = rest, t = 0.0, wavePeak: CGFloat = 0
        while t < 6 {
            t += 1.0 / 60
            wavePeak = max(wavePeak, abs(idle.wave(s, now: t, reduceMotion: false)))
            XCTAssertEqual(calm.wave(s, now: t, reduceMotion: true), 0)
        }
        XCTAssertGreaterThan(wavePeak, 0.02)
        s.velocityCG = CGPoint(x: 400, y: 0)
        let start = t
        var last: CGFloat = 0
        while t < start + 0.15 { t += 1.0 / 60; s.positionCG.x += 6; last = idle.wave(s, now: t, reduceMotion: false) }
        XCTAssertLessThan(abs(last), 0.002)
        s.velocityCG = .zero; t += 1.0 / 60
        XCTAssertLessThan(abs(idle.wave(s, now: t, reduceMotion: false)), 0.002)
    }
}

import CoreGraphics
import XCTest
@testable import ComputahLiveCore

/// When actions come quickly, the agent cursor keeps pace: every move lands and every cue finishes
/// before the next action fires, and it goes back to calm motion for a single action.
final class CursorPaceTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let targets = (0..<8).map { CGPoint(x: 200 + Double($0 % 4) * 380, y: $0 < 4 ? 260 : 820) }

    private struct Burst { var moves: [Double] = []; var cues: [Double] = [] }

    /// Eight actions `gap` apart, alternating a click and a key press at a new place, ticking at 120 Hz.
    /// Fails if the cursor has not reached an action's target, or a cue is still playing, by the time
    /// the next action fires.
    private func burst(gap: Double, start: Double = 10, cursor: CursorMotionEngine? = nil) -> Burst {
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [screen]
        let e = cursor ?? stage.cursorEngine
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
            let s = e.tick(nowSec: next - 1e-6)
            XCTAssertEqual(s.cursor.positionCG, p, "gap \(gap): action \(i + 1)'s move is still in flight when action \(i + 2) fires")
            XCTAssertTrue(s.ripples.isEmpty && s.cursor.gestures.isEmpty, "gap \(gap): action \(i + 1)'s cue outlives the next action")
        }
        return out
    }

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
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [screen]
        let e = stage.cursorEngine
        _ = burst(gap: 1.0 / 8, cursor: e)
        _ = e.tick(nowSec: 19)
        // A few seconds later, one action on its own flies at the calm, readable pace again.
        let d = e.moveTo(CGPoint(x: 1500, y: 900), preset: .balanced, nowSec: 20)
        XCTAssertEqual(d, CursorMotionEngine.computeMoveDuration(distancePoints: hypot(1500 - 1340, 900 - 820), preset: .balanced), accuracy: 1e-9)
        e.emitGesture(.key, durationSec: 0.45, nowSec: 20)
        XCTAssertEqual(e.state.gestures.last?.durationSec, 0.45)
    }

    func testReduceMotionStillNeverFlies() {
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [screen]
        let e = stage.cursorEngine
        _ = e.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        for i in 1...8 {
            _ = e.moveTo(targets[i - 1], preset: .balanced, reduceMotion: true, nowSec: Double(i) / 8)
            XCTAssertNotNil(e.state.hop, "Reduce Motion: a fade, never a flight")
            XCTAssertEqual(e.state.hop?.fadeOnly, true)
        }
    }
}

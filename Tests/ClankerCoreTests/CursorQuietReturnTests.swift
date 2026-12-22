import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// After the grace (or on Stop) the pointer goes home unseen: it is parked once, never shown again, and
/// the orb's mark fades in instead of popping, also under Reduce Motion. The real engine and schedule, on a stepped clock.
@MainActor
final class CursorQuietReturnTests: XCTestCase {
    private let fast = CursorRetirement.Timing(hold: 0.08, fade: 0.06, grace: 0.5, stopGrace: 0.2)
    private let orb = CGPoint(x: 70, y: 70)
    private let spot = CGPoint(x: 400, y: 200)
    private var rest: CGPoint {
        let off = AgentCursorRenderer.bodyCentreOffset
        return CGPoint(x: orb.x - off.width, y: orb.y - off.height)
    }

    struct Row { var t: Double; var x: CGFloat; var y: CGFloat; var alpha: Double; var home: Bool; var mark: Double; var ticks: Bool }

    private func scenario(stopped: Bool = false, seconds: Double) -> (rows: [Row], parks: Int, home: CursorHome, end: Double) {
        let time = SteppedClock()
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let engine = stage.cursorEngine
        let home = CursorHome()
        home.clock = { time.now }
        home.after = { delay, work in time.after(delay) { work() } }
        home.orbVisible = true
        home.orbCenterCG = orb
        var parks = 0, rows: [Row] = []
        let t0 = time.now
        func run(_ seconds: Double) {
            time.advance(seconds, step: 1.0 / 240) {
                let snap = stage.tick(nowSec: time.now)
                rows.append(Row(t: time.now - t0, x: snap.cursor.positionCG.x, y: snap.cursor.positionCG.y,
                                alpha: home.opacity(now: time.now), home: home.isHome,
                                mark: home.isHome ? home.markOpacity(age: time.now - home.landedAt) : 0,
                                ticks: home.markTicks(animated: false)))
            }
        }
        run(0.2)
        home.leave(now: time.now)
        _ = engine.moveTo(spot, preset: .balanced, nowSec: time.now)
        run(0.9)
        home.retire(stopped: stopped, timing: fast, idle: { true }, moving: { engine.hasActiveAnimation(at: time.now) }, park: {
            parks += 1
            _ = engine.moveTo(self.rest, preset: .fast, reduceMotion: true, nowSec: time.now)
            engine.hide()
        })
        run(seconds)
        return (rows, parks, home, time.now)
    }

    func testQuietReturnAndStopFadeTheMarkInWithoutAPop() {
        for (name, run) in [("grace", scenario(seconds: 1.4)), ("stop", scenario(stopped: true, seconds: 1.2))] {
            XCTAssertEqual(run.parks, 1, "\(name): parked once")
            XCTAssertTrue(run.home.isHome, name)
            XCTAssertTrue(run.home.landedQuietly, name)
            let landed = run.rows.firstIndex { $0.home && $0.t > 0.3 }!
            XCTAssertLessThan(run.rows[landed].mark, 0.2, "\(name): the mark starts (nearly) unseen, no pop")
            let after = run.rows[landed...]
            XCTAssert(after.allSatisfy { $0.alpha == 0 }, "\(name): the pointer is not seen again once home")
            XCTAssert(after.contains { $0.mark > 0.05 && $0.mark < 0.95 }, "\(name): drawn translucent on its way in")
            XCTAssertEqual(after.last?.mark, 1, "\(name): then rests fully drawn")
            XCTAssertLessThan(hypot(after.last!.x - rest.x, after.last!.y - rest.y), 1, "\(name): parked under the mark")
        }
    }

    /// Reduce Motion pauses the landing bounce, but the quiet fade-in must still tick to full; before this
    /// the mark's timeline was paused whenever `animated` was false and stayed at its first (invisible) frame.
    func testMarkRedrawsUnderReduceMotion() {
        let run = scenario(seconds: 1.4)
        let landed = run.rows.firstIndex { $0.home && $0.t > 0.3 }!
        XCTAssertTrue(run.rows[landed].ticks, "the reduced-motion mark keeps redrawing while it fades in")
        XCTAssertFalse(run.rows.last!.ticks, "and stops redrawing once it rests (no idle CPU)")
        let home = CursorHome()
        home.orbVisible = true
        home.landedQuietly = false
        home.settling = true
        XCTAssertFalse(home.markTicks(animated: false), "a flown-home landing under Reduce Motion has no bounce to tick")
        XCTAssertEqual(home.markOpacity(age: 0), 1, "and its mark is drawn the frame it lands")
    }

    /// Parked with the pointer unseen, nothing reappears later on its own (the live grace is 6.5 s).
    func testNoDelayedReappearanceAfterTheGrace() {
        let run = scenario(seconds: 2.0)
        let home = run.home
        let tail = run.rows.filter { $0.t > 1.1 + fast.grace + fast.fade + 0.15 }
        XCTAssertFalse(tail.isEmpty)
        XCTAssert(tail.allSatisfy { $0.alpha == 0 && $0.home }, "no reappearance after parking")
        XCTAssertFalse(home.needsFrames(now: run.end), "the overlay goes idle")
    }

    /// The orb moving to another display while the pointer rests: the hidden pointer jumps with it in one
    /// step and stays hidden, so there is no visible trip across displays.
    func testOrbMoveAcrossDisplaysIsUnseen() {
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let home = CursorHome()
        home.orbVisible = true
        home.follow(orb: orb, engine: stage.cursorEngine)
        home.follow(orb: CGPoint(x: 2200, y: 500), engine: stage.cursorEngine)
        let off = AgentCursorRenderer.bodyCentreOffset
        let now = LiveClock.monotonicSeconds()
        let c = stage.tick(nowSec: now).cursor
        XCTAssertEqual(home.opacity(now: now), 0, "unseen")
        XCTAssertFalse(stage.cursorEngine.hasActiveAnimation(), "moved in one step, not animated across")
        XCTAssertLessThan(hypot(c.positionCG.x - (2200 - off.width), c.positionCG.y - (500 - off.height)), 0.5)
    }

}

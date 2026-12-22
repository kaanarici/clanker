import CoreGraphics
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Orb -> cursor -> orb at 120 Hz through the real engine: the frame the resting mark replaces the
/// flying pointer must look like the mark (no stretch or lean left), and no step may jump.
final class OrbHandoffFrameTests: XCTestCase {
    func testLaunchAndLandingAreSeamless() {
        let off = AgentCursorRenderer.bodyCentreOffset
        let rest = CGPoint(x: 70 - off.width, y: 70 - off.height)
        let e = CursorMotionEngine(initialPositionCG: rest)
        var t = 10.0, maxStep: CGFloat = 0, last = rest
        func run(_ sec: Double) -> CursorState {
            var s = e.state
            for _ in 0..<Int(sec * 120) { t += 1.0 / 120; s = e.tick(nowSec: t).cursor
                maxStep = max(maxStep, hypot(s.positionCG.x - last.x, s.positionCG.y - last.y)); last = s.positionCG }
            return s
        }
        _ = e.moveTo(CGPoint(x: 400, y: 200), preset: .balanced, nowSec: t)
        let first = run(1.0 / 120)
        XCTAssertLessThan(hypot(first.positionCG.x - rest.x, first.positionCG.y - rest.y), 12, "launch leaves the orb gradually")
        _ = run(1.5)
        let flight = e.moveTo(rest, preset: .balanced, nowSec: t)
        let landing = run(flight + 1.0 / 120)
        print("HANDOFF flight=\(flight) maxStep=\(maxStep) landingStretch=\(landing.stretch) lean=\(landing.leanRadians) pos=\(landing.positionCG)")
        XCTAssertEqual(landing.positionCG.x, rest.x, accuracy: 0.01)
        XCTAssertLessThan(abs(landing.stretch), 0.01, "the pointer must look like the resting mark when it swaps in")
        XCTAssertLessThan(maxStep, 40)
    }
}

@MainActor
final class OrbFollowTests: XCTestCase {
    /// Parked in the orb, then the orb moves (composer moved or another display): the next task's
    /// first frame must start at the orb's mark, not where the orb used to be.
    func testLaunchStartsFromWhereTheOrbIsNow() {
        let home = CursorHome()
        let off = AgentCursorRenderer.bodyCentreOffset
        let e = CursorMotionEngine(initialPositionCG: CGPoint(x: 70 - off.width, y: 70 - off.height))
        home.follow(orb: CGPoint(x: 70, y: 70), engine: e)
        home.follow(orb: CGPoint(x: 900, y: 500), engine: e)
        var t = 20.0
        _ = e.moveTo(CGPoint(x: 700, y: 300), preset: .balanced, nowSec: t)
        t += 1.0 / 120
        let s = e.tick(nowSec: t).cursor
        XCTAssertNil(s.hop, "a launch from the orb flies; it never fades in elsewhere")
        XCTAssertLessThan(hypot(s.positionCG.x - (900 - off.width), s.positionCG.y - (500 - off.height)), 12)
    }

    /// While the pointer is out working, the orb moving must not yank it back.
    func testFollowLeavesAWorkingPointerAlone() {
        let home = CursorHome()
        let e = CursorMotionEngine(initialPositionCG: CGPoint(x: 300, y: 300))
        home.leave(now: 1)
        home.follow(orb: CGPoint(x: 900, y: 500), engine: e)
        XCTAssertEqual(e.state.positionCG, CGPoint(x: 300, y: 300))
    }
}

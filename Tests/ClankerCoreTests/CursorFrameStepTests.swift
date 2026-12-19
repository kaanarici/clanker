import CoreGraphics
import XCTest
@testable import ClankerCore

/// The same irregular zig-zag burst as `CursorContinuityTests.testRapidZigZagStaysOnCourse`, judged
/// frame by frame: at 120 Hz the pointer never covers 60 pt or more between two frames, so a quick
/// change of target reads as motion, never a teleport.
final class CursorFrameStepTests: XCTestCase {
    func testRapidZigZagNeverStepsSixtyPointsInOneFrame() {
        let stage = OverlayStageEngine()
        stage.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        let e = stage.cursorEngine
        _ = e.moveTo(CGPoint(x: 860, y: 560), preset: .balanced, nowSec: 0)
        _ = e.tick(nowSec: 3)
        let pts = [CGPoint(x: 1400, y: 300), CGPoint(x: 300, y: 800), CGPoint(x: 1300, y: 900), CGPoint(x: 200, y: 200),
                   CGPoint(x: 900, y: 600), CGPoint(x: 1500, y: 200)]
        let gaps = [0.9, 0.12, 0.3, 0.09, 0.2, 0.6]
        var t = 10.0, prev = e.state.positionCG
        for (i, (p, gap)) in zip(pts, gaps).enumerated() {
            _ = e.moveTo(p, preset: .balanced, nowSec: t)
            e.emitClickRipple(at: p, nowSec: t)
            let end = t + gap
            while t < end {
                t += 1.0 / 120
                let now = e.tick(nowSec: t).cursor.positionCG
                let step = hypot(now.x - prev.x, now.y - prev.y)
                XCTAssertLessThan(step, 60, String(format: "move %d, t=%.4f: one frame jumps %.1f pt", i + 1, t - 10, step))
                prev = now
            }
        }
        XCTAssertEqual(e.state.positionCG, pts.last!, "the last move lands on its target")
    }
}

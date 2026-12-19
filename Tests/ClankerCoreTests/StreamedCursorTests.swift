import XCTest
@testable import ClankerCore

final class StreamedCursorTests: XCTestCase {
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
                // Model target preview, then the final call about two refreshes later.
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
}

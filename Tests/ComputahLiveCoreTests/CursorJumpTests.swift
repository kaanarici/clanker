import CoreGraphics
import XCTest
@testable import ComputahLiveCore

/// The agent cursor never flies across displays or far from a hidden cursor; it appears at the target.
final class CursorJumpTests: XCTestCase {
    func testCursorJumpsBetweenDisplaysAndFliesWithinOne() {
        let stage = OverlayStageEngine()
        let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let above = CGRect(x: 600, y: -1440, width: 2560, height: 1440)
        stage.displayBoundsCG = [laptop, above]
        let cursor = stage.cursorEngine
        _ = cursor.moveTo(CGPoint(x: 100, y: 100), preset: .balanced, nowSec: 0)
        XCTAssertGreaterThan(cursor.moveTo(CGPoint(x: 800, y: 600), preset: .balanced, nowSec: 10), 0, "same display: it flies")
        XCTAssertEqual(cursor.moveTo(CGPoint(x: 2000, y: -700), preset: .balanced, nowSec: 20), 0, "other display: it appears there")
    }
}

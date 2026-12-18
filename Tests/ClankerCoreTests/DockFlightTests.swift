import AppKit
import XCTest
import ClankerCore
@testable import ClankerUI

final class DockFlightTests: XCTestCase {
    @MainActor
    func testComposerFitsItsFlightFrame() {
        _ = NSApplication.shared
        let host = FirstMouseHostingView(rootView: ComposerDockView(
            controller: LiveCompanionController(), isStaticSnapshot: true, onHide: {}))
        XCTAssertEqual(host.fittingSize.width, ComposerPanelController.panelSize.width)
    }

    func testSideTilesOnOffsetDisplaysKeepTheirHorizontalCenter() {
        for origin in [CGPoint(x: -1920, y: 200), CGPoint(x: 3200, y: -800)] {
            let tile = CGRect(origin: origin, size: CGSize(width: 80, height: 64))
            let center = DockGeometry.orbCenter(inTile: tile)
            XCTAssertEqual(center.x, origin.x + 40)
            XCTAssertEqual(center.y, origin.y + 32.25)
        }
    }

    func testBothDirectionsReachExactRestAtEveryRefreshRate() {
        for end in [0.0, 1.0] {
            let motion = DockFlight(from: 1 - end, to: end, velocity: 0)
            XCTAssertLessThanOrEqual(motion.duration, end == 0 ? 0.30 : 0.36)
            for hz in [30, 60, 80, 90, 120, 144, 165, 240] {
                var previous = 1 - end
                for frame in 0...Int(ceil(motion.duration * Double(hz))) {
                    let sample = motion.sample(at: Double(frame) / Double(hz))
                    XCTAssertTrue((0...1).contains(sample.progress))
                    XCTAssertLessThanOrEqual(abs(sample.progress - end), abs(previous - end))
                    previous = sample.progress
                }
                XCTAssertEqual(previous, end)
                XCTAssertEqual(motion.sample(at: motion.duration).velocity, 0)
            }
        }
    }

    func testReversalAndThrowStartAtCurrentPositionWithoutJumpingPastTarget() {
        for v in [-35.0, -1, 0, 1, 35] {
            for end in [0.0, 1.0] {
                let motion = DockFlight(from: 0.41, to: end, velocity: v)
                XCTAssertEqual(motion.sample(at: 0).progress, 0.41, accuracy: 1e-10)
                for i in 0...100 {
                    let sample = motion.sample(at: Double(i) * motion.duration / 100)
                    XCTAssertGreaterThanOrEqual(sample.progress, min(0.41, end) - 1e-8)
                    XCTAssertLessThanOrEqual(sample.progress, max(0.41, end) + 1e-8)
                }
                XCTAssertEqual(motion.sample(at: 1).progress, end)
            }
        }
    }
}

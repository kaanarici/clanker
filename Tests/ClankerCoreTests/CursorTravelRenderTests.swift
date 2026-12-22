import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class CursorTravelRenderTests: XCTestCase {
    @MainActor
    func testTravelDrawsATrailWhichClearsAtRest() throws {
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

    @MainActor
    private func hasTrail(_ state: CursorState) throws -> Bool {
        let canvas = Canvas { ctx, _ in
            AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: 310, y: 40), state: state, time: 1.15)
        }.frame(width: 400, height: 100)
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        // Sample behind the pointer, clear of both its body and its shadow.
        return (0..<bitmap.pixelsHigh).contains { y in
            (bitmap.colorAt(x: 420, y: y)?.alphaComponent ?? 0) > 0.03
        }
    }
}

import AppKit
import XCTest
import ClankerCore
@testable import ClankerUI

final class DockFlightTests: XCTestCase {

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

/// The rendered icons (scripts/icons/make.py): one tile and one dimple in every state and style.
final class DockStateTests: XCTestCase {
    private static let size = 512
    private static let styles = ["Default", "Dark", "ClearLight", "ClearDark"]
        + ["Light", "Dark"].flatMap { t in (0..<8).map { "Tinted\(t)-\($0)" } }

    private func pixels(_ name: String) throws -> [UInt8] {
        let n = Self.size, url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/DockStates/\(name).png")
        let image = try XCTUnwrap(NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        return Array(UnsafeRawBufferPointer(start: ctx.data, count: n * n * 4))
    }

    /// Leaving or landing, the Dock swaps one of these for another: outside the dimple nothing may change.
    func testStatesDifferOnlyInsideTheDimple() throws {
        for style in Self.styles {
            let home = try pixels("home-\(style)")
            for state in ["out", "stop"] {
                let other = try pixels("\(state)-\(style)")
                let outside = home.indices.filter { i in
                    home[i] != other[i] && hypot(Double(i / 4 % Self.size) - 255.5, Double(i / 4 / Self.size) - 255.5) > 168
                }
                XCTAssertTrue(outside.isEmpty, "\(style) \(state): \(outside.count) differ")
            }
        }
    }

    /// The empty dimple is one even dish: shaded all the way round, no more than gently darker at the top.
    func testTheDimpleIsWhole() throws {
        let p = try pixels("out-Default")
        func light(_ degrees: Double, _ reach: Double) -> Double {
            let a = degrees * .pi / 180, i = (Int(253 + sin(a) * reach) * Self.size + Int(256 + cos(a) * reach)) * 4
            return Double(Int(p[i]) + Int(p[i + 1]) + Int(p[i + 2])) / 765
        }
        let floor = light(45, 80), wall = stride(from: 0.0, to: 360, by: 15).map { light($0, 151) }
        for w in wall { XCTAssertLessThan(w, floor - 0.04, "the wall is shaded here too") }
        XCTAssertLessThan(wall.max()! - wall.min()!, 0.16, "no side much darker than another")
        XCTAssertGreaterThan(wall.min()!, 0.6, "soft, not dark")
    }
}

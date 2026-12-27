import AppKit
import ImageIO
import XCTest
import ClankerCore
@testable import ClankerUI

final class DockFlightTests: XCTestCase {

    /// Two tiles read from a magnifying Dock, with the icon found in the Dock's own pixels: its side by fitting
    /// the artwork to them, its centre to a whole pixel. The orb must land on the icon, not on the padded tile.
    func testTheIconIsWhereTheDockDrewIt() {
        let top: CGFloat = 1169
        for (tile, side, centre) in [
            (CGRect(x: 1223.4144, y: 1061.2594, width: 86.7406, height: 102.7406), 82.77, CGPoint(x: 1266.5, y: 1112.5)),
            (CGRect(x: 1293.3569, y: 1059.3937, width: 88.6063, height: 104.6063), 84.73, CGPoint(x: 1337.5, y: 1111.5)),
        ] {
            let icon = DockGeometry.iconRect(inTile: CGRect(x: tile.minX, y: top - tile.maxY, width: tile.width, height: tile.height))
            XCTAssertEqual(icon.width, side, accuracy: 0.15)
            XCTAssertEqual(icon.midX, centre.x, accuracy: 0.001)
            XCTAssertEqual(top - icon.midY, centre.y, accuracy: 0.001)
        }
    }

    func testSideTilesOnOffsetDisplaysKeepTheirHorizontalCenter() {
        for origin in [CGPoint(x: -1920, y: 200), CGPoint(x: 3200, y: -800)] {
            let icon = DockGeometry.iconRect(inTile: CGRect(origin: origin, size: CGSize(width: 80, height: 64)))
            XCTAssertEqual(icon, CGRect(x: origin.x + 10, y: origin.y + 2, width: 60, height: 60))
        }
    }

    /// The window sits on whole points and the content makes up the rest, so the orb is where the path says.
    func testSnappingLosesNothing() {
        for at in [CGPoint(x: 865.3, y: -511.72), CGPoint(x: -1200.5, y: 88.01)] {
            let s = DockGeometry.snapped(at)
            XCTAssertEqual(s.origin.x + s.rest.width, at.x, accuracy: 1e-9)
            XCTAssertEqual(s.origin.y - s.rest.height, at.y, accuracy: 1e-9)
            XCTAssertEqual(s.origin.x, s.origin.x.rounded())
            XCTAssertLessThanOrEqual(max(abs(s.rest.width), abs(s.rest.height)), 0.5)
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

/// Landing must not show: in every icon style, at Dock sizes from smallest to fully magnified.
@MainActor
final class DockLandingTests: XCTestCase {
    private static let states = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Resources/DockStates").standardizedFileURL
    private static let styles = ["Default", "Dark", "ClearLight", "ClearDark", "TintedLight-0", "TintedDark-5"]

    override func setUp() async throws { DockIcon.folder = Self.states }
    override func tearDown() async throws { DockIcon.forcedStyle = nil }

    private func pixels(_ layers: [CGImage]) -> [UInt8] {
        let px = layers[0].width
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for l in layers { ctx.draw(l, in: CGRect(x: 0, y: 0, width: px, height: px)) }
        return Array(UnsafeRawBufferPointer(start: ctx.data, count: px * px * 4))
    }

    private func worst(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.withUnsafeBytes { ab in
            b.withUnsafeBytes { bb in
                let a32 = ab.bindMemory(to: UInt32.self), b32 = bb.bindMemory(to: UInt32.self)
                var worst = 0
                for p in 0..<a32.count where a32[p] != b32[p] {
                    let base = p * 4
                    for c in 0..<4 {
                        let d = abs(Int(ab[base + c]) - Int(bb[base + c]))
                        if d > worst { worst = d }
                    }
                }
                return worst
            }
        }
    }

    func testTheOrbOverTheEmptyTileIsTheFullTile() throws {
        for style in Self.styles {
            DockIcon.forcedStyle = style
            for side: CGFloat in [16, 80.48] {
                let orb = try XCTUnwrap(DockIcon.orb(side: side, scale: 2)).image
                let home = pixels([try XCTUnwrap(DockIcon.art(.home, side: side, scale: 2)).image])
                for state in [DockIcon.State.out, .stop] {
                    let empty = try XCTUnwrap(DockIcon.art(state, side: side, scale: 2)).image
                    XCTAssertLessThanOrEqual(worst(pixels([empty, orb]), home), state == .out ? 1 : 2, "\(style) \(state) at \(side)")
                }
            }
        }
    }
}

/// The rendered icons (scripts/icons/make.py): one tile and one dimple in every state and style.
final class DockStateTests: XCTestCase {
    private static let size = 256
    private static let styles = ["Default", "Dark", "ClearLight", "ClearDark"]
        + ["Light", "Dark"].flatMap { t in (0..<8).map { "Tinted\(t)-\($0)" } }

    private nonisolated static func drawRGBA(_ name: String) -> CGContext? {
        let n = Self.size, url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/DockStates/\(name).png")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        return ctx
    }

    private func pixels(_ name: String) throws -> [UInt8] {
        let n = Self.size, ctx = try XCTUnwrap(Self.drawRGBA(name))
        return withExtendedLifetime(ctx) {
            Array(UnsafeRawBufferPointer(start: ctx.data, count: n * n * 4))
        }
    }

    /// Leaving or landing, the Dock swaps one of these for another: outside the dimple nothing may change.
    func testStatesDifferOnlyInsideTheDimple() throws {
        let radiusSq = 84.0 * 84.0, n = Self.size, count = n * n, byteCount = count * 4
        let failures = TestBox<[String]>([])
        DispatchQueue.concurrentPerform(iterations: Self.styles.count) { idx in
            let style = Self.styles[idx]
            guard let homeCtx = Self.drawRGBA("home-\(style)"), let homeData = homeCtx.data else {
                failures.mutate { $0.append("\(style): missing home PNG") }
                return
            }
            withExtendedLifetime(homeCtx) {
                let h32 = UnsafeRawBufferPointer(start: homeData, count: byteCount).bindMemory(to: UInt32.self)
                for state in ["out", "stop"] {
                    guard let otherCtx = Self.drawRGBA("\(state)-\(style)"), let otherData = otherCtx.data else {
                        failures.mutate { $0.append("\(style) \(state): missing PNG") }
                        return
                    }
                    let outsideCount = withExtendedLifetime(otherCtx) { () -> Int in
                        let o32 = UnsafeRawBufferPointer(start: otherData, count: byteCount).bindMemory(to: UInt32.self)
                        var diff = 0
                        for px in 0..<count where h32[px] != o32[px] {
                            let dx = Double(px % n) - 127.5
                            let dy = Double(px / n) - 127.5
                            if dx * dx + dy * dy > radiusSq { diff += 1 }
                        }
                        return diff
                    }
                    if outsideCount != 0 {
                        failures.mutate { $0.append("\(style) \(state): \(outsideCount) pixels differ outside dimple") }
                    }
                }
            }
        }
        XCTAssertEqual(failures.get(), [])
    }

    /// The empty dimple is one even dish: shaded all the way round, no more than gently darker at the top.
    func testTheDimpleIsWhole() throws {
        let p = try pixels("out-Default")
        func light(_ degrees: Double, _ reach: Double) -> Double {
            let a = degrees * .pi / 180, i = (Int(126.5 + sin(a) * reach) * Self.size + Int(128 + cos(a) * reach)) * 4
            return Double(Int(p[i]) + Int(p[i + 1]) + Int(p[i + 2])) / 765
        }
        let floor = light(45, 40), wall = stride(from: 0.0, to: 360, by: 15).map { light($0, 75.5) }
        for w in wall { XCTAssertLessThan(w, floor - 0.04, "the wall is shaded here too") }
        XCTAssertLessThan(wall.max()! - wall.min()!, 0.16, "no side much darker than another")
        XCTAssertGreaterThan(wall.min()!, 0.6, "soft, not dark")
    }
}

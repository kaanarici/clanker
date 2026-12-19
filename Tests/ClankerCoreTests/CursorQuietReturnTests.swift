import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// After the grace (or on Stop) the pointer goes home unseen: it is parked once, never shown again, and
/// the orb's mark fades in instead of popping, also under Reduce Motion. Real timers, engine and canvas.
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

    private func scenario(stopped: Bool = false, timing: CursorRetirement.Timing? = nil, seconds: Double,
                          draw: String? = nil) -> (rows: [Row], parks: Int, home: CursorHome) {
        let timing = timing ?? fast
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let engine = stage.cursorEngine
        let home = CursorHome()
        home.orbVisible = true
        home.orbCenterCG = orb
        var parks = 0, rows: [Row] = [], frames: [(Double, CGImage)] = []
        let t0 = LiveClock.monotonicSeconds()
        func sample() {
            let now = LiveClock.monotonicSeconds()
            let snap = stage.tick(nowSec: now)
            let alpha = home.opacity(now: now)
            let mark = home.isHome ? home.markOpacity(age: now - home.landedAt) : 0
            rows.append(Row(t: now - t0, x: snap.cursor.positionCG.x, y: snap.cursor.positionCG.y, alpha: alpha,
                            home: home.isHome, mark: mark, ticks: home.markTicks(animated: false)))
            guard draw != nil else { return }
            let scene = ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.38, green: 0.3, blue: 0.42)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(Color(white: 0.12)).frame(width: 58, height: 58)
                    .overlay { ResidentCursorMark(home: home, orbSize: 58, animated: false) }
                    .position(orb)
                Text("orb body not drawn offscreen (stand-in disc); pointer + mark are production drawing")
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.7)).position(x: 280, y: 288)
                OverlayCanvasView(snapshot: snap, cursorOpacity: alpha, cursorScale: home.flightScale(now: now), reduceMotion: true)
            }.frame(width: 560, height: 300)
            let r = ImageRenderer(content: scene)
            r.scale = 2
            if let img = r.cgImage { frames.append((now - t0, img)) }
        }
        func pump(_ sec: Double) {
            let end = Date().addingTimeInterval(sec)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 240)); sample() }
        }
        pump(0.2)
        let launch = LiveClock.monotonicSeconds()
        home.leave(now: launch)
        _ = engine.moveTo(spot, preset: .balanced, nowSec: launch)
        pump(0.9)
        home.retire(stopped: stopped, timing: timing, idle: { true }, moving: { engine.hasActiveAnimation() }, park: {
            parks += 1
            _ = engine.moveTo(self.rest, preset: .fast, reduceMotion: true)
            engine.hide()
        })
        pump(seconds)
        if let draw, let dir = ProcessInfo.processInfo.environment["CURSOR_QUIET_OUT"] {
            XCTAssertFalse(frames.isEmpty)
            CursorRejoinWriter.write(rows: rows.map { ($0.t, $0.x, $0.y, $0.alpha, $0.home, $0.mark) }, frames: frames,
                                     to: URL(fileURLWithPath: dir).appendingPathComponent(draw))
        }
        return (rows, parks, home)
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
        XCTAssertFalse(home.needsFrames(now: LiveClock.monotonicSeconds()), "the overlay goes idle")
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

    /// Offscreen key frames and a 120 Hz sequence for a quarter-speed video. Only writes when CURSOR_QUIET_OUT is set.
    func testRenderQuietEvidence() throws {
        let record = ProcessInfo.processInfo.environment["CURSOR_QUIET_OUT"] != nil
        let short = CursorRetirement.Timing(grace: 1.2)
        for stopped in [false, true] {
            let name = stopped ? "stop" : "grace"
            let run = scenario(stopped: stopped, timing: short, seconds: stopped ? 1.6 : 2.2, draw: record ? name : nil)
            let left = try XCTUnwrap(run.rows.firstIndex { !$0.home })
            let landed = try XCTUnwrap(run.rows[left...].firstIndex { $0.home })
            XCTAssertEqual(run.parks, 1)
            XCTAssertTrue(run.rows[landed...].allSatisfy { $0.alpha == 0 })
            XCTAssertTrue(run.rows[landed...].contains { $0.mark > 0 && $0.mark < 1 })
            XCTAssertEqual(run.rows.last?.mark, 1)
        }
    }
}

enum CursorRejoinWriter {
    static func write(rows: [(Double, CGFloat, CGFloat, Double, Bool, Double)], frames: [(Double, CGImage)], to dir: URL) {
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("seq"), withIntermediateDirectories: true)
        var csv = "t,x,y,pointer_alpha,home,mark_alpha\n"
        for r in rows { csv += String(format: "%.4f,%.2f,%.2f,%.3f,%d,%.3f\n", r.0, r.1, r.2, r.3, r.4 ? 1 : 0, r.5) }
        try? csv.write(to: dir.appendingPathComponent("path.csv"), atomically: true, encoding: .utf8)
        guard let last = frames.last?.0 else { return }
        var i = 0, t = 0.0
        while t <= last {
            if let f = frames.last(where: { $0.0 <= t }) {
                try? NSBitmapImageRep(cgImage: f.1).representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent(String(format: "seq/%05d.png", i)))
            }
            i += 1; t += 1.0 / 120
        }
        try? "captured \(frames.count) frames over \(String(format: "%.2f", last)) s\n"
            .write(to: dir.appendingPathComponent("capture.txt"), atomically: true, encoding: .utf8)
    }
}

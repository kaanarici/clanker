import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// After the between-turn grace a voice pointer rejoins the orb visibly (fades back in where it acted,
/// flies into the mark), never a silent park with a popping mark. Typed, Stop, reduced motion and
/// another display stay quiet, and the mark fades in. Real timers, real engine, real overlay canvas.
@MainActor
final class CursorRejoinTests: XCTestCase {
    private let fast = CursorRetirement.Timing(hold: 0.08, fade: 0.06, grace: 0.5, stopGrace: 0.2)
    private let orb = CGPoint(x: 70, y: 70)
    private let spot = CGPoint(x: 400, y: 200)
    private var rest: CGPoint {
        let off = AgentCursorRenderer.bodyCentreOffset
        return CGPoint(x: orb.x - off.width, y: orb.y - off.height)
    }

    struct Row { var t: Double; var x: CGFloat; var y: CGFloat; var stretch: CGFloat; var alpha: Double; var scale: CGFloat; var home: Bool; var mark: Double }

    /// Launch from the orb, act at `spot`, end the session, and sample (and optionally draw) every frame.
    private func scenario(stopped: Bool = false, orbShown: Bool = true, reduceMotion: Bool = false,
                          displays: [CGRect] = [], timing: CursorRetirement.Timing? = nil,
                          seconds: Double = 2.2, draw: String? = nil) -> (rows: [Row], parks: Int, home: CursorHome) {
        let timing = timing ?? fast
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let engine = stage.cursorEngine
        let home = CursorHome()
        home.orbVisible = orbShown
        home.orbCenterCG = orbShown ? orb : nil
        var parks = 0, rows: [Row] = [], frames: [(Double, CGImage)] = []
        let t0 = LiveClock.monotonicSeconds()
        func sample() {
            let now = LiveClock.monotonicSeconds()
            let snap = stage.tick(nowSec: now)
            let c = snap.cursor
            let alpha = home.opacity(now: now), scale = home.flightScale(now: now)
            let mark = home.isHome && home.orbVisible ? home.markOpacity(age: now - home.landedAt) : 0
            rows.append(Row(t: now - t0, x: c.positionCG.x, y: c.positionCG.y, stretch: c.stretch, alpha: alpha, scale: scale, home: home.isHome, mark: mark))
            guard draw != nil else { return }
            let scene = ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.38, green: 0.3, blue: 0.42)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if home.orbVisible {
                    LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: 58, animated: false, bare: true)
                        .overlay { ResidentCursorMark(home: home, orbSize: 58) }
                        .frame(width: 58, height: 58).clipShape(Circle())
                        .position(orb)
                }
                OverlayCanvasView(snapshot: snap, cursorOpacity: alpha, cursorScale: scale, reduceMotion: reduceMotion)
            }.frame(width: 560, height: 300)
            let r = ImageRenderer(content: scene)
            r.scale = 2
            if let img = r.cgImage { frames.append((now - t0, img)) }
        }
        func pump(_ sec: Double) {
            let end = Date().addingTimeInterval(sec)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 240)); sample() }
        }
        pump(0.25)
        let launch = LiveClock.monotonicSeconds()
        home.leave(now: launch)
        _ = engine.moveTo(spot, preset: .balanced, nowSec: launch)
        pump(0.9)
        home.retire(stopped: stopped, timing: timing, idle: { true }, moving: { engine.hasActiveAnimation() }, park: {
            parks += 1
            _ = engine.moveTo(self.rest, preset: .fast, reduceMotion: true)
            engine.hide()
        }, rejoin: { now in
            CursorRejoin.start(engine, home: home, reduceMotion: reduceMotion, displays: displays, now: now)
        })
        pump(seconds)
        if let draw, let dir = ProcessInfo.processInfo.environment["CURSOR_REJOIN_OUT"] {
            Self.write(rows: rows, frames: frames, to: URL(fileURLWithPath: dir).appendingPathComponent(draw))
        }
        return (rows, parks, home)
    }

    func testVoiceRejoinsVisiblyAfterTheGraceAndLandsOnTheMark() {
        let (rows, parks, home) = scenario()
        XCTAssertEqual(parks, 0, "a visible flight, not a silent park")
        XCTAssertTrue(home.isHome)
        XCTAssertFalse(home.landedQuietly)
        let launch = rows.first { $0.x > rest.x + 1 }!.t
        let flying = rows.filter { $0.t > launch + 0.9 && !$0.home && $0.alpha > 0 && hypot($0.x - spot.x, $0.y - spot.y) > 2 }
        XCTAssertGreaterThan(flying.count, 5, "seen flying home")
        let pathFromSpot = flying.map { hypot($0.x - rest.x, $0.y - rest.y) }
        XCTAssertEqual(pathFromSpot, pathFromSpot.sorted(by: >), "always closing on the orb")
        let landed = rows.firstIndex { $0.home && $0.t > launch + 0.9 }!
        XCTAssertEqual(rows[landed].mark, 1, "the mark is there the frame it lands")
        XCTAssertLessThan(hypot(rows[landed].x - rest.x, rows[landed].y - rest.y), 1)
        XCTAssertLessThan(abs(rows[landed].stretch), 0.02, "no stretch left when the mark replaces it")
        let faded = rows.firstIndex { $0.t > launch && $0.alpha == 0 && !$0.home }!
        let start = rows[faded...].firstIndex { $0.alpha > 0 }!
        XCTAssertLessThan(rows[start].alpha, 0.5, "it fades back in where it rested rather than popping")
        XCTAssertLessThan(hypot(rows[start].x - spot.x, rows[start].y - spot.y), 12, "starting from where it acted")
        for r in rows[start...] where r.t < rows[landed].t + 0.2 {
            XCTAssert(r.alpha > 0 || r.mark > 0, "never a frame with neither pointer nor mark (blink) at t=\(r.t)")
        }
    }

    func testQuietPathsParkUnseenAndTheMarkFadesIn() {
        let laptop = CGRect(x: 0, y: 0, width: 300, height: 400), monitor = CGRect(x: 300, y: 0, width: 600, height: 400)
        let cases: [(String, (rows: [Row], parks: Int, home: CursorHome))] = [
            ("typed", scenario(orbShown: false, seconds: 1.0)),
            ("stop", scenario(stopped: true, seconds: 0.8)),
            ("reduced", scenario(reduceMotion: true, seconds: 1.0)),
            ("other display", scenario(displays: [laptop, monitor], seconds: 1.0)),
        ]
        for (name, run) in cases {
            XCTAssertEqual(run.parks, 1, "\(name): parked once")
            XCTAssertTrue(run.home.isHome, name)
            let after = run.rows.filter { $0.t > 1.15 + fast.hold + fast.fade + 0.1 }
            XCTAssert(after.allSatisfy { $0.alpha == 0 }, "\(name): the pointer is never seen again")
            if run.home.orbVisible {
                XCTAssertTrue(run.home.landedQuietly, name)
                let marks = after.filter(\.home).map(\.mark)
                XCTAssertEqual(run.home.markOpacity(age: 0), 0, "\(name): the mark starts unseen, no pop")
                XCTAssert(marks.contains { $0 > 0.05 && $0 < 0.95 }, "\(name): and is drawn translucent on its way in")
                XCTAssertEqual(marks.last ?? 0, 1, "\(name): then rests fully drawn")
            }
        }
    }

    func testAFollowUpInsideTheGraceOrMidFlightPicksUpWhereThePointerIs() {
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: spot))
        let engine = stage.cursorEngine
        let home = CursorHome()
        home.orbVisible = true; home.orbCenterCG = orb
        home.leave(now: LiveClock.monotonicSeconds() - 1)
        var flights = 0
        home.retire(stopped: false, timing: fast, idle: { true }, moving: { false }, park: { XCTFail("no park") }, rejoin: { now in
            flights += 1
            return CursorRejoin.start(engine, home: home, reduceMotion: false, displays: [], now: now)
        })
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        home.leave(now: LiveClock.monotonicSeconds())
        RunLoop.main.run(until: Date().addingTimeInterval(fast.grace + 0.3))
        XCTAssertEqual(flights, 0, "a follow-up within the grace keeps its place: no trip home")
        XCTAssertEqual(engine.state.positionCG, spot)

        home.retire(stopped: false, timing: fast, idle: { true }, moving: { false }, park: { XCTFail("no park") }, rejoin: { now in
            flights += 1
            return CursorRejoin.start(engine, home: home, reduceMotion: false, displays: [], now: now)
        })
        RunLoop.main.run(until: Date().addingTimeInterval(fast.grace + 0.08))
        XCTAssertEqual(flights, 1)
        XCTAssertNotNil(home.homing, "flying home")
        home.leave(now: LiveClock.monotonicSeconds())
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertFalse(home.isHome, "a new task mid-flight calls the landing off")
        XCTAssertEqual(home.opacity(now: LiveClock.monotonicSeconds()), 1, "and the pointer stays shown")
    }

    /// Before/after evidence: PNGs of launch, rest, fade, rejoin, landing and mark, a 120 Hz frame
    /// sequence for a quarter-speed video, and the path as CSV. Only writes when CURSOR_REJOIN_OUT is set.
    func testRenderRejoinEvidence() throws {
        guard ProcessInfo.processInfo.environment["CURSOR_REJOIN_OUT"] != nil else { throw XCTSkip("set CURSOR_REJOIN_OUT") }
        let live = CursorRetirement.Timing(grace: 1.2)
        _ = scenario(timing: live, seconds: 2.6, draw: "voice")
        _ = scenario(orbShown: false, timing: live, seconds: 1.8, draw: "typed")
        _ = scenario(stopped: true, timing: live, seconds: 1.4, draw: "stop")
    }

    nonisolated static func write(rows: [Row], frames: [(Double, CGImage)], to dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("seq"), withIntermediateDirectories: true)
        var csv = "t,x,y,stretch,pointer_alpha,scale,home,mark_alpha\n"
        for r in rows { csv += String(format: "%.4f,%.2f,%.2f,%.4f,%.3f,%.4f,%d,%.3f\n", r.t, r.x, r.y, r.stretch, r.alpha, r.scale, r.home ? 1 : 0, r.mark) }
        try? csv.write(to: dir.appendingPathComponent("path.csv"), atomically: true, encoding: .utf8)
        func png(_ img: CGImage, _ url: URL) {
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        guard let last = frames.last?.0 else { return }
        var i = 0, t = 0.0
        while t <= last {   // even 120 Hz steps of real time; played at 30 fps that is quarter speed
            if let f = frames.last(where: { $0.0 <= t }) { png(f.1, dir.appendingPathComponent(String(format: "seq/%05d.png", i))) }
            i += 1; t += 1.0 / 120
        }
        let rate = Double(frames.count) / max(0.001, last - frames[0].0)
        try? "captured \(frames.count) frames over \(String(format: "%.2f", last)) s = \(String(format: "%.1f", rate)) fps\n"
            .write(to: dir.appendingPathComponent("capture.txt"), atomically: true, encoding: .utf8)
    }
}

import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Cursor retirement timeline, quiet return to the orb, and orb-follow behavior.
@MainActor
final class CursorRetirementTests: XCTestCase {
    private let fast = CursorRetirement.Timing(hold: 0.08, fade: 0.06, grace: 0.6, stopGrace: 0.2)
    private let quietFast = CursorRetirement.Timing(hold: 0.08, fade: 0.06, grace: 0.5, stopGrace: 0.2)
    private let spot = CGPoint(x: 120, y: 90)
    private let orb = CGPoint(x: 70, y: 70)
    private let quietSpot = CGPoint(x: 400, y: 200)
    private let time = SteppedClock()

    private var rest: CGPoint {
        let off = AgentCursorRenderer.bodyCentreOffset
        return CGPoint(x: orb.x - off.width, y: orb.y - off.height)
    }

    private func cursorHome() -> CursorHome {
        let home = CursorHome(), time = time
        home.clock = { time.now }
        home.after = { delay, work in time.after(delay) { work() } }
        return home
    }

    private final class Probe { var idle = true, moving = false, parks = 0 }

    private func retiring(_ home: CursorHome, _ p: Probe, stopped: Bool = false) {
        home.retire(stopped: stopped, timing: fast, idle: { p.idle }, moving: { p.moving }, park: { p.parks += 1 })
    }

    private func run(_ home: CursorHome, for seconds: Double, from t0: Double) -> [(t: Double, alpha: Double, home: Bool)] {
        var out: [(Double, Double, Bool)] = []
        time.advance(seconds) { out.append((time.now - t0, home.isHome ? 0 : home.opacity(now: time.now), home.isHome)) }
        return out
    }

    private func firstTime(_ s: [(t: Double, alpha: Double, home: Bool)], _ f: ((t: Double, alpha: Double, home: Bool)) -> Bool) -> Double? {
        s.first(where: f)?.t
    }

    // MARK: Retirement Timeline

    func testLiveScheduleFadesPromptlyButRemembersPlaceForTheGrace() {
        let live = CursorRetirement.Timing.live
        XCTAssert((0.3...0.55).contains(live.hold))
        XCTAssertEqual(live.fade, 0.2, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(live.grace, 6, "follow-ups within the grace pick up where it acted")
        XCTAssertLessThan(live.hold + live.fade, 1, "visible for under a second after work, not 6.5 s")
        XCTAssertLessThanOrEqual(live.stopGrace, 1, "and Stop sends it home soon")
    }

    func testAfterWorkItHoldsFadesInPlaceAndGoesHomeOnlyAfterTheGrace() {
        let home = cursorHome(), p = Probe()
        let t0 = time.now
        home.leave(now: t0 - 1)
        retiring(home, p)
        let s = run(home, for: 0.85, from: t0)
        XCTAssertEqual(s.filter { $0.t < fast.hold - 0.02 }.map(\.alpha).min() ?? 0, 1, accuracy: 0.001, "holds still, fully shown")
        let gone = firstTime(s) { $0.alpha == 0 }!
        XCTAssertLessThan(gone, fast.hold + fast.fade + 0.05, "then fades promptly")
        let parkedUnseen = s.filter { $0.t > gone && $0.t < fast.grace - 0.02 }
        XCTAssertFalse(parkedUnseen.isEmpty)
        XCTAssert(parkedUnseen.allSatisfy { !$0.home && $0.alpha == 0 }, "stays where it acted, unseen, through the grace")
        XCTAssertFalse(home.needsFrames(now: time.now - 0.3), "no frames while parked unseen")
        XCTAssertGreaterThanOrEqual(firstTime(s) { $0.home }!, fast.grace - 0.01, "home only after the grace")
        XCTAssertEqual(p.parks, 1, "jumped into the orb once, already faded: no visible flight")
        XCTAssertTrue(home.isHome)
    }

    func testFollowUpWithinTheGraceRevealsAtTheLastSpotAndOldTimersStayQuiet() {
        let home = cursorHome(), p = Probe()
        let t0 = time.now
        home.leave(now: t0 - 1)
        retiring(home, p)
        _ = run(home, for: 0.25, from: t0)
        XCTAssertEqual(home.opacity(now: time.now), 0, "faded")
        XCTAssertFalse(home.isHome, "but its place is kept")
        let next = time.now
        home.leave(now: next)
        XCTAssertEqual(home.opacity(now: next), 0, accuracy: 0.001, "no pop")
        XCTAssertEqual(home.opacity(now: next + CursorRetirement.revealSec / 2), 0.75, accuracy: 0.01, "fades in there")
        XCTAssertTrue(home.needsFrames(now: next))
        let s = run(home, for: 0.7, from: next)
        XCTAssert(s.filter { $0.t > CursorRetirement.revealSec }.allSatisfy { $0.alpha == 1 && !$0.home },
                  "the first turn's fade and trip home never touch the new work")
        XCTAssertEqual(p.parks, 0)
    }

    func testNoFadeMidMoveOrWhileTheUserSpeaks() {
        let home = cursorHome(), p = Probe()
        let t0 = time.now
        home.leave(now: t0 - 1)
        p.moving = true
        retiring(home, p)
        var s = run(home, for: 0.3, from: t0)
        XCTAssert(s.allSatisfy { $0.alpha == 1 }, "a final move still landing keeps it shown")
        p.moving = false
        s = run(home, for: 0.3, from: t0)
        let gone = firstTime(s) { $0.alpha == 0 }
        XCTAssertNotNil(gone, "fades once it has landed")
        XCTAssertGreaterThan(gone ?? 0, 0.3 + fast.hold - 0.02, "after a full still beat")

        let talk = cursorHome(), q = Probe()
        talk.leave(now: time.now - 1)
        retiring(talk, q)
        q.idle = false
        let t1 = time.now
        XCTAssert(run(talk, for: 0.8, from: t1).allSatisfy { $0.alpha == 1 && !$0.home }, "speech keeps it out and shown")
        XCTAssertEqual(q.parks, 0)
    }

    func testStopFadesAtOnceEvenWhenAlreadyIdle() {
        let home = cursorHome(), p = Probe()
        let action = CursorActivity(revision: 1, retiring: false)
        XCTAssertFalse(action.update(home, from: CursorActivity(revision: 0, retiring: true), now: 0))
        let ended = CursorActivity(revision: 1, retiring: true)
        XCTAssertTrue(ended.update(home, from: action, now: 1))
        XCTAssertFalse(ended.update(home, from: ended, now: 1.1), "nothing new, nothing rescheduled")
        let stopped = CursorActivity(revision: 1, retiring: true, stopped: true)
        XCTAssertTrue(stopped.update(home, from: ended, now: 1.2), "Stop while idle still re-arms retirement")
        let t0 = time.now
        retiring(home, p, stopped: true)
        XCTAssertNotNil(home.fadeStart, "fade starts on the spot")
        let s = run(home, for: 0.4, from: t0)
        XCTAssertLessThan(firstTime(s) { $0.alpha == 0 }!, fast.fade + 0.03)
        XCTAssertLessThan(firstTime(s) { $0.home }!, fast.stopGrace + fast.fade + 0.05)
        XCTAssertEqual(p.parks, 1)
    }

    func testRenderedFramesShowHoldFadeParkAndRevealInPlace() throws {
        let engine = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: spot))
        _ = engine.cursorEngine.moveTo(spot, preset: .fast, nowSec: 0)
        let home = cursorHome(), p = Probe()
        func frame(_ name: String, at moment: Double? = nil) -> Double {
            let now = moment ?? time.now
            let snap = engine.tick(nowSec: now)
            let canvas = OverlayCanvasView(snapshot: snap, cursorOpacity: home.isHome ? 0 : home.opacity(now: now))
                .frame(width: 240, height: 180)
            func ink(_ view: some View) -> Double {
                let measured = ImageRenderer(content: view)
                measured.scale = 1
                guard let img = measured.cgImage, let data = img.dataProvider?.data,
                      let px = CFDataGetBytePtr(data) else {
                    XCTFail("Overlay frame missing")
                    return 0
                }
                var total = 0.0
                for i in stride(from: 3, to: CFDataGetLength(data), by: img.bitsPerPixel / 8) {
                    total += Double(px[i]) / 255
                }
                return total
            }
            let drawn = ink(canvas)
            let reference = ink(OverlayCanvasView(snapshot: snap, cursorOpacity: 1).frame(width: 240, height: 180))
            XCTAssertGreaterThan(reference, 20)
            if let dir = ProcessInfo.processInfo.environment["CURSOR_RETIRE_OUT"] {
                let shown = ImageRenderer(content: ZStack { Color(white: 0.32); canvas }.frame(width: 240, height: 180))
                shown.scale = 2
                if let rep = shown.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
                }
            }
            return drawn / max(1, reference)
        }
        let t0 = time.now
        home.leave(now: t0 - 1)
        let working = frame("1_working")
        retiring(home, p)
        _ = run(home, for: 0.04, from: t0)
        let holding = frame("2_hold")
        _ = run(home, for: 0.07, from: t0)
        let start = try XCTUnwrap(home.fadeStart)
        XCTAssertTrue(start.isFinite)
        let fading = frame("3_fading", at: start + fast.fade / 2)
        _ = run(home, for: 0.15, from: t0)
        let parked = frame("4_parked_unseen")
        let followUp = time.now
        home.leave(now: followUp)
        time.advance(CursorRetirement.revealSec / 3)
        let revealing = frame("5_follow_up_revealing")
        _ = run(home, for: 0.8, from: followUp)
        let back = frame("6_follow_up_shown_past_old_grace")

        XCTAssertEqual(working, 1, accuracy: 0.005, "the pointer is drawn at full opacity")
        XCTAssertEqual(holding, working, accuracy: 0.005, "held fully shown")
        XCTAssertEqual(fading, 0.5, accuracy: 0.04, "the fade must draw a translucent middle frame")
        XCTAssertEqual(parked, 0, accuracy: 0.001, "parked unseen")
        XCTAssert(revealing > 0 && revealing < working, "fading back in at the same spot")
        XCTAssertEqual(back, working, accuracy: 0.005, "shown, and the old grace didn't send it home")
        XCTAssertEqual(engine.cursorEngine.state.positionCG, spot, "never moved toward the orb")
        XCTAssertEqual(p.parks, 0)
    }

    // MARK: Quiet Return & Mark Fade-In

    private struct Row { var t: Double; var x: CGFloat; var y: CGFloat; var alpha: Double; var home: Bool; var mark: Double; var ticks: Bool }

    private func quietScenario(stopped: Bool = false, seconds: Double) -> (rows: [Row], parks: Int, home: CursorHome, end: Double) {
        let localTime = SteppedClock()
        let stage = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let engine = stage.cursorEngine
        let home = CursorHome()
        home.clock = { localTime.now }
        home.after = { delay, work in localTime.after(delay) { work() } }
        home.orbVisible = true
        home.orbCenterCG = orb
        var parks = 0, rows: [Row] = []
        let t0 = localTime.now
        func advance(_ sec: Double) {
            localTime.advance(sec, step: 1.0 / 240) {
                let snap = stage.tick(nowSec: localTime.now)
                rows.append(Row(t: localTime.now - t0, x: snap.cursor.positionCG.x, y: snap.cursor.positionCG.y,
                                alpha: home.opacity(now: localTime.now), home: home.isHome,
                                mark: home.isHome ? home.markOpacity(age: localTime.now - home.landedAt) : 0,
                                ticks: home.markTicks))
            }
        }
        advance(0.2)
        home.leave(now: localTime.now)
        _ = engine.moveTo(quietSpot, preset: .balanced, nowSec: localTime.now)
        advance(0.9)
        home.retire(stopped: stopped, timing: quietFast, idle: { true }, moving: { engine.hasActiveAnimation(at: localTime.now) }, park: {
            parks += 1
            _ = engine.moveTo(self.rest, preset: .fast, reduceMotion: true, nowSec: localTime.now)
            engine.hide()
        })
        advance(seconds)
        return (rows, parks, home, localTime.now)
    }

    func testQuietReturnAndStopFadeTheMarkInWithoutAPop() {
        for (name, run) in [("grace", quietScenario(seconds: 1.4)), ("stop", quietScenario(stopped: true, seconds: 1.2))] {
            XCTAssertEqual(run.parks, 1, "\(name): parked once")
            XCTAssertTrue(run.home.isHome, name)
            let landed = run.rows.firstIndex { $0.home && $0.t > 0.3 }!
            XCTAssertLessThan(run.rows[landed].mark, 0.2, "\(name): the mark starts (nearly) unseen, no pop")
            let after = run.rows[landed...]
            XCTAssert(after.allSatisfy { $0.alpha == 0 }, "\(name): the pointer is not seen again once home")
            XCTAssert(after.contains { $0.mark > 0.05 && $0.mark < 0.95 }, "\(name): drawn translucent on its way in")
            XCTAssertEqual(after.last?.mark, 1, "\(name): then rests fully drawn")
            XCTAssertLessThan(hypot(after.last!.x - rest.x, after.last!.y - rest.y), 1, "\(name): parked under the mark")
        }
    }

    func testTheMarkRedrawsOnlyWhileItFadesIn() {
        let run = quietScenario(seconds: 1.4)
        let landed = run.rows.firstIndex { $0.home && $0.t > 0.3 }!
        XCTAssertTrue(run.rows[landed].ticks, "keeps redrawing while it fades in")
        XCTAssertFalse(run.rows.last!.ticks, "and stops once it rests")
    }

    func testNoDelayedReappearanceAfterTheGrace() {
        let run = quietScenario(seconds: 2.0)
        let tail = run.rows.filter { $0.t > 1.1 + quietFast.grace + quietFast.fade + 0.15 }
        XCTAssertFalse(tail.isEmpty)
        XCTAssert(tail.allSatisfy { $0.alpha == 0 && $0.home }, "no reappearance after parking")
        XCTAssertFalse(run.home.needsFrames(now: run.end), "the overlay goes idle")
    }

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

    // MARK: Orb Follow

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

    func testFollowLeavesAWorkingPointerAlone() {
        let home = CursorHome()
        let e = CursorMotionEngine(initialPositionCG: CGPoint(x: 300, y: 300))
        home.leave(now: 1)
        home.follow(orb: CGPoint(x: 900, y: 500), engine: e)
        XCTAssertEqual(e.state.positionCG, CGPoint(x: 300, y: 300))
    }
}

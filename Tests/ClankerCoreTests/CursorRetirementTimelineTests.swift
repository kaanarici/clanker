import CoreGraphics
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// After work the pointer holds a beat, fades where it acted, and stays parked there unseen through the
/// between-turn grace, so a quick follow-up reveals it in place; only then does it go home, silently.
/// These run the real timers on the main run loop with the live schedule scaled down.
@MainActor
final class CursorRetirementTimelineTests: XCTestCase {
    private let fast = CursorRetirement.Timing(hold: 0.08, fade: 0.06, grace: 0.6, stopGrace: 0.2)
    private let spot = CGPoint(x: 120, y: 90)

    private final class Probe {
        var idle = true, moving = false, parks = 0
    }

    private func retiring(_ home: CursorHome, _ p: Probe, stopped: Bool = false) {
        home.retire(stopped: stopped, timing: fast, idle: { p.idle }, moving: { p.moving }, park: { p.parks += 1 })
    }

    /// Samples the pointer's opacity and home state every ~10 ms for `seconds` of real time.
    private func run(_ home: CursorHome, for seconds: Double, from t0: Double) -> [(t: Double, alpha: Double, home: Bool)] {
        var out: [(Double, Double, Bool)] = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let now = LiveClock.monotonicSeconds()
            out.append((now - t0, home.isHome ? 0 : home.opacity(now: now), home.isHome))
        }
        return out
    }

    private func firstTime(_ s: [(t: Double, alpha: Double, home: Bool)], _ f: ((t: Double, alpha: Double, home: Bool)) -> Bool) -> Double? {
        s.first(where: f)?.t
    }

    func testLiveScheduleFadesPromptlyButRemembersPlaceForTheGrace() {
        let live = CursorRetirement.Timing.live
        XCTAssert((0.3...0.55).contains(live.hold))
        XCTAssertEqual(live.fade, 0.2, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(live.grace, 6, "follow-ups within the grace pick up where it acted")
        XCTAssertLessThan(live.hold + live.fade, 1, "visible for under a second after work, not 6.5 s")
    }

    func testAfterWorkItHoldsFadesInPlaceAndGoesHomeOnlyAfterTheGrace() {
        let home = CursorHome(), p = Probe()
        let t0 = LiveClock.monotonicSeconds()
        home.leave(now: t0 - 1)
        retiring(home, p)
        let s = run(home, for: 0.85, from: t0)
        XCTAssertEqual(s.filter { $0.t < fast.hold - 0.02 }.map(\.alpha).min() ?? 0, 1, accuracy: 0.001, "holds still, fully shown")
        let gone = firstTime(s) { $0.alpha == 0 }!
        XCTAssertLessThan(gone, fast.hold + fast.fade + 0.05, "then fades promptly")
        let parkedUnseen = s.filter { $0.t > gone && $0.t < fast.grace - 0.02 }
        XCTAssertFalse(parkedUnseen.isEmpty)
        XCTAssert(parkedUnseen.allSatisfy { !$0.home && $0.alpha == 0 }, "stays where it acted, unseen, through the grace")
        XCTAssertFalse(home.needsFrames(now: LiveClock.monotonicSeconds() - 0.3), "no frames while parked unseen")
        XCTAssertGreaterThanOrEqual(firstTime(s) { $0.home }!, fast.grace - 0.01, "home only after the grace")
        XCTAssertEqual(p.parks, 1, "jumped into the orb once, already faded: no visible flight")
        XCTAssertTrue(home.isHome)
    }

    func testFollowUpWithinTheGraceRevealsAtTheLastSpotAndOldTimersStayQuiet() {
        let home = CursorHome(), p = Probe()
        let t0 = LiveClock.monotonicSeconds()
        home.leave(now: t0 - 1)
        retiring(home, p)
        _ = run(home, for: 0.25, from: t0)
        XCTAssertEqual(home.opacity(now: LiveClock.monotonicSeconds()), 0, "faded")
        XCTAssertFalse(home.isHome, "but its place is kept")
        let next = LiveClock.monotonicSeconds()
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
        let home = CursorHome(), p = Probe()
        let t0 = LiveClock.monotonicSeconds()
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

        let talk = CursorHome(), q = Probe()
        talk.leave(now: LiveClock.monotonicSeconds() - 1)
        retiring(talk, q)
        q.idle = false
        let t1 = LiveClock.monotonicSeconds()
        XCTAssert(run(talk, for: 0.8, from: t1).allSatisfy { $0.alpha == 1 && !$0.home }, "speech keeps it out and shown")
        XCTAssertEqual(q.parks, 0)
    }

    func testStopFadesAtOnceEvenWhenAlreadyIdle() {
        let home = CursorHome(), p = Probe()
        let action = CursorActivity(revision: 1, retiring: false)
        XCTAssertFalse(action.update(home, from: CursorActivity(revision: 0, retiring: true), now: 0))
        let ended = CursorActivity(revision: 1, retiring: true)
        XCTAssertTrue(ended.update(home, from: action, now: 1))
        XCTAssertFalse(ended.update(home, from: ended, now: 1.1), "nothing new, nothing rescheduled")
        let stopped = CursorActivity(revision: 1, retiring: true, stopped: true)
        XCTAssertTrue(stopped.update(home, from: ended, now: 1.2), "Stop while idle still re-arms retirement")
        let t0 = LiveClock.monotonicSeconds()
        retiring(home, p, stopped: true)
        XCTAssertNotNil(home.fadeStart, "fade starts on the spot")
        let s = run(home, for: 0.4, from: t0)
        XCTAssertLessThan(firstTime(s) { $0.alpha == 0 }!, fast.fade + 0.03)
        XCTAssertLessThan(firstTime(s) { $0.home }!, fast.stopGrace + fast.fade + 0.05)
        XCTAssertEqual(p.parks, 1)
    }

    // MARK: Offscreen renders of the real overlay canvas

    /// Renders the pointer through `OverlayCanvasView` at moments of a real, timed retirement and a
    /// quick follow-up, measures how much of it is drawn, and writes the frames when CURSOR_RETIRE_OUT is set.
    func testRenderedFramesShowHoldFadeParkAndRevealInPlace() throws {
        let engine = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: spot))
        _ = engine.cursorEngine.moveTo(spot, preset: .fast, nowSec: 0)
        let home = CursorHome(), p = Probe()
        func frame(_ name: String, at now: Double = LiveClock.monotonicSeconds()) -> Double {
            let snap = engine.tick(nowSec: now)
            let canvas = OverlayCanvasView(snapshot: snap, cursorOpacity: home.isHome ? 0 : home.opacity(now: now))
                .frame(width: 240, height: 180)
            // The resting pointer breathes. Compare with its fully opaque twin at the very
            // same engine time so the changing area cannot be mistaken for a change in opacity.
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
        let t0 = LiveClock.monotonicSeconds()
        home.leave(now: t0 - 1)
        let working = frame("1_working")
        retiring(home, p)
        _ = run(home, for: 0.04, from: t0)
        let holding = frame("2_hold")
        _ = run(home, for: 0.07, from: t0)
        // Rendering the reference can consume the rest of a short fade on a busy Mac.
        // Sample its actual start plus half its duration, never an already invisible frame.
        let start = try XCTUnwrap(home.fadeStart)
        XCTAssertTrue(start.isFinite)
        let fading = frame("3_fading", at: start + fast.fade / 2)
        _ = run(home, for: 0.15, from: t0)
        let parked = frame("4_parked_unseen")
        let followUp = LiveClock.monotonicSeconds()
        home.leave(now: followUp)
        RunLoop.main.run(until: Date().addingTimeInterval(CursorRetirement.revealSec / 3))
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
}

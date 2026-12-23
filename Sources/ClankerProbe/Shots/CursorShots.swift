import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

@MainActor
extension Shots {
    static func cursor(in dir: URL) throws {
        // A real 900 pt flight at actual size, sampled through it: it speeds up, stretches with a
        // short trail at its fastest, then settles onto the target.
        do {
            let fractions: [Double] = [0.08, 0.2, 0.35, 0.5, 0.7, 0.95]
            let strip = VStack(spacing: 0) {
                ForEach(fractions, id: \.self) { f in
                    ZStack(alignment: .topLeading) {
                        night
                        Canvas { ctx, _ in
                            let st = cursorFlightState(at: f, place: nil)
                            AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: st.positionCG.x + 60, y: 30), state: st, time: 0)
                        }
                        Text(String(format: "%.0f%%", f * 100)).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.7)).padding(6)
                    }
                    .frame(width: 1040, height: 70).clipped()
                }
            }
            try draw(strip, "cursor_motion", CGSize(width: 1040, height: 420), in: dir)
        }
        // Cursor filmstrips from the real engine at real size: consecutive actions, a cross-display
        // hop, scrolling, typing, and the end of a task.
        do {
            typealias Frame = (label: String, state: CursorState, time: Double, ripples: [ClickRipple])
            func run(_ script: (CursorMotionEngine) -> [Double], displays: [CGRect]) -> (CursorMotionEngine, [Double]) {
                let stage = OverlayStageEngine()
                stage.displayBoundsCG = displays
                return (stage.cursorEngine, script(stage.cursorEngine))
            }
            func sample(_ engine: CursorMotionEngine, at times: [Double], from t0: Double) -> [Frame] {
                var t = t0, out: [Frame] = []
                for target in times {
                    while t < target { t += 1.0 / 120; _ = engine.tick(nowSec: t) }
                    let tick = engine.tick(nowSec: t)
                    out.append((String(format: "%.2fs", target - t0), tick.cursor, t, tick.ripples))
                }
                return out
            }
            func strip(_ name: String, _ frames: [Frame], size: CGSize, orb: CGPoint? = nil, screens: [CGRect] = []) throws {
                let row = VStack(spacing: 0) {
                    ForEach(Array(frames.enumerated()), id: \.offset) { _, f in
                        ZStack(alignment: .topLeading) {
                            night
                            Canvas { ctx, _ in
                                for r in screens { ctx.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [4, 4])) }
                                if let orb {
                                    ctx.fill(Path(ellipseIn: CGRect(x: orb.x - 22, y: orb.y - 22, width: 44, height: 44)),
                                             with: .color(Color(red: 0.4, green: 0.6, blue: 1).opacity(0.55)))
                                    ctx.stroke(Path(ellipseIn: CGRect(x: orb.x - 22, y: orb.y - 22, width: 44, height: 44)), with: .color(.white.opacity(0.7)), lineWidth: 1)
                                }
                                for r in f.ripples {
                                    AgentCursorRenderer.drawClickPulse(in: &ctx, at: r.centerCG, progress: Double(r.progress(at: f.time)))
                                }
                                AgentCursorRenderer.draw(in: &ctx, at: f.state.positionCG, state: f.state, time: f.time)
                            }
                            Text(f.label).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.75)).padding(6)
                        }
                        .frame(width: size.width, height: size.height).clipped()
                    }
                }
                try draw(row, "cursor_\(name)", CGSize(width: size.width, height: size.height * CGFloat(frames.count)), in: dir)
            }
            let wide = CGRect(x: 0, y: 0, width: 900, height: 150)
            // 1. Three actions in a row on one display: it goes straight from target to target and rests
            //    there; the orb (top left) is never visited.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 120, y: 60), preset: .balanced, nowSec: 0)
                var f = sample(e, at: [0.5], from: 0).map { (label: "action 1", state: $0.state, time: $0.time, ripples: $0.ripples) }
                _ = e.moveTo(CGPoint(x: 500, y: 100), preset: .balanced, nowSec: 0.6)
                f += sample(e, at: [0.75, 0.9, 1.3], from: 0.6).map { (label: "→ action 2  " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                _ = e.moveTo(CGPoint(x: 800, y: 50), preset: .balanced, nowSec: 1.4)
                f += sample(e, at: [1.55, 2.2, 5.0], from: 1.4).map { (label: "→ action 3  " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                try strip("consecutive", f, size: wide.size, orb: CGPoint(x: 40, y: 30))
            }
            // 2. Across displays: it fades and shrinks out on one screen and grows in on the other.
            do {
                let left = CGRect(x: 10, y: 10, width: 430, height: 130), right = CGRect(x: 460, y: 10, width: 430, height: 130)
                let (e, _) = run({ _ in [] }, displays: [left, right])
                _ = e.moveTo(CGPoint(x: 200, y: 70), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                _ = e.moveTo(CGPoint(x: 700, y: 70), preset: .balanced, nowSec: 1)
                let f = sample(e, at: [1.0, 1.04, 1.08, 1.11, 1.14, 1.18, 1.24], from: 1.0)
                try strip("hop", f, size: wide.size, screens: [left, right])
            }
            // 3. Scrolling down, then up: the pointer stays put; chevrons drift the way the page moves.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 300, y: 50), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                e.emitGesture(.scroll(dx: 0, dy: 1), durationSec: 0.7, nowSec: 1)
                var f = sample(e, at: [1.1, 1.3, 1.6], from: 1.0).map { (label: "scroll down " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                e.emitGesture(.scroll(dx: 0, dy: -1), durationSec: 0.7, nowSec: 2)
                f += sample(e, at: [2.1, 2.3, 2.6], from: 2.0).map { (label: "scroll up " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                try strip("scroll", f, size: CGSize(width: 900, height: 120))
            }
            // 4. Typing: the pointer stays at the field while a caret breathes beside it.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 300, y: 50), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 1)
                e.emitGesture(.typing, durationSec: 1.6, nowSec: 1)
                let f = sample(e, at: [1.1, 1.4, 1.75, 2.1, 2.5, 2.7], from: 1.0)
                try strip("typing", f, size: CGSize(width: 900, height: 120))
            }
            // 5. The end of a task: it rests where it finished, then after the beat flies into the orb.
            do {
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 620, y: 90), preset: .balanced, nowSec: 0)
                var f = sample(e, at: [1.0, 2.5, 4.0], from: 0).map { (label: "done, resting " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                let off = AgentCursorRenderer.bodyCentreOffset
                let d = e.moveTo(CGPoint(x: 40 - off.width, y: 30 - off.height), preset: .balanced, nowSec: 4.0)
                f += sample(e, at: [4.0 + d * 0.3, 4.0 + d * 0.65, 4.0 + d + 0.05], from: 4.0).map { (label: "home " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                try strip("task_end", f, size: wide.size, orb: CGPoint(x: 40, y: 30))
            }
            // 6. Pace: one click on its own flies calmly; eight clicks and keys in one second keep up,
            //    each landing (and its pulse fading) before the next fires.
            func paceStrip(_ name: String, gap: Double, count: Int) throws {
                let marks = count == 1 ? [CGPoint(x: 820, y: 75)]
                    : (0..<count).map { CGPoint(x: 80 + Double($0) * 105, y: $0.isMultiple(of: 2) ? 45 : 105) }
                let (e, _) = run({ _ in [] }, displays: [wide])
                _ = e.moveTo(CGPoint(x: 40, y: 75), preset: .balanced, nowSec: 0)
                _ = e.tick(nowSec: 2)
                var f: [Frame] = []
                for i in 0..<count {
                    let at = 2 + Double(i) * gap
                    if i > 0 { f += sample(e, at: [at - 0.001], from: 2).map { (label: "before \(i + 1)  " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) } }
                    _ = e.moveTo(marks[i], preset: .balanced, nowSec: at)
                    if i.isMultiple(of: 2) { e.emitClickRipple(at: marks[i], nowSec: at) } else { e.emitGesture(.key, durationSec: 0.45, nowSec: at) }
                    if count == 1 {
                        f += sample(e, at: [2.05, 2.12, 2.2, 2.3, 2.45, 2.7], from: 2).map { (label: "single  " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) }
                    }
                }
                if count > 1 { f += sample(e, at: [2 + Double(count) * gap], from: 2).map { (label: "after 8  " + $0.label, state: $0.state, time: $0.time, ripples: $0.ripples) } }
                try strip(name, f, size: wide.size, screens: marks.map { CGRect(x: $0.x - 12, y: $0.y - 12, width: 24, height: 24) })
            }
            try paceStrip("pace_single", gap: 1, count: 1)
            try paceStrip("pace_burst", gap: 1.0 / 8, count: 8)
        }
        // Agent cursor close-up: rest, moving, pressed with its click pulse, on light and dark.
        do {
            let states: [(String, CursorState, Double?)] = [
                ("rest", CursorState(positionCG: CGPoint(x: 40, y: 30), visible: true), nil),
                ("moving fast", cursorFlightState(at: 0.32, place: CGPoint(x: 60, y: 40)), nil),
                ("click", { var c = CursorState(positionCG: CGPoint(x: 40, y: 30), visible: true); c.pressedAtSec = -0.05; return c }(), 0.35)
            ]
            let board = VStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    HStack(spacing: 0) {
                        ForEach(Array(states.enumerated()), id: \.offset) { _, item in
                            ZStack {
                                if light { day } else { night }
                                Canvas { ctx, _ in
                                    if let p = item.2 {
                                        AgentCursorRenderer.drawClickPulse(in: &ctx, at: item.1.positionCG, progress: p)
                                    }
                                    AgentCursorRenderer.draw(in: &ctx, at: item.1.positionCG, state: item.1, time: 0)
                                }
                                .frame(width: 100, height: 80)
                                .scaleEffect(3)
                                .frame(width: 300, height: 240)
                                .overlay(alignment: .bottomTrailing) {
                                    // Actual size, as it appears on screen.
                                    Canvas { ctx, _ in AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: 10, y: 8), state: item.1, time: 0) }
                                        .frame(width: 40, height: 36).padding(10)
                                }
                                Text(item.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                                    .padding(4).background(.black.opacity(0.4)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(6)
                            }
                            .frame(width: 300, height: 240)
                            .clipped()
                        }
                    }
                }
            }
            try draw(board, "cursor", CGSize(width: 900, height: 480), in: dir)
        }
    }
}
/// The cursor engine's real state partway through a 900 pt flight, optionally moved to `place`.
private func cursorFlightState(at fraction: Double, place: CGPoint?) -> CursorState {
    let engine = CursorMotionEngine(initialPositionCG: .zero)
    let t0 = 100.0
    let duration = engine.moveTo(CGPoint(x: 900, y: 0), preset: .balanced, nowSec: t0)
    var t = t0
    var state = engine.tick(nowSec: t).cursor
    while t < t0 + duration * fraction { t += 1.0 / 120; state = engine.tick(nowSec: t).cursor }
    guard let place else { return state }
    let d = CGPoint(x: place.x - state.positionCG.x, y: place.y - state.positionCG.y)
    state.trail = state.trail.map { CGPoint(x: $0.x + d.x, y: $0.y + d.y) }
    state.positionCG = place
    return state
}

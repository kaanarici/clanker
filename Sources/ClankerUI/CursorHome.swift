import ClankerCore
import SwiftUI

/// The agent cursor's home is inside the orb. While the agent works the cursor is out on screen and
/// the orb is plain; when the task ends it flies back into the orb and becomes its mark again.
@MainActor
final class CursorHome: ObservableObject {
    static let shared = CursorHome()

    /// The cursor is resting inside the orb (the orb shows it as its mark).
    /// Bumped whenever the cursor's plans change, to cancel a pending trip home.
    var homeGeneration = 0
    @Published var isHome = true
    /// The composer is showing the orb (docked or listening), so there is somewhere to fly home to.
    @Published var orbVisible = false
    /// Where the orb's centre is, in global CG points, while it is on screen.
    var orbCenterCG: CGPoint?
    /// When the on-screen cursor starts fading (engine time). -inf means already gone.
    @Published var fadeStart: Double? = -.infinity
    var fadeDuration: Double = CursorRetirement.fadeSec
    /// Engine times of the last departure from the orb, the flight home, and the landing.
    var leftAt = -Double.infinity
    var homing: ClosedRange<Double>?
    var landedAt = -Double.infinity
    /// True for ~0.7 s right after landing so the orb-cursor bounce animates, then pauses to save CPU.
    @Published var settling = false
    /// It came home unseen (typed, Stop, reduced motion, other display): the mark fades in, no bounce.
    var landedQuietly = false
    /// Wakes the overlay stage's display link whenever cursor visibility/homing/fade changes.
    var onActivity: (() -> Void)?
    /// A pointer that was faded (parked where it last acted, or home with no orb on screen) comes back
    /// by fading in from `revealFrom` at `revealAt` rather than popping.
    var revealFrom = 1.0
    var revealAt = -Double.infinity

    /// Keeps the hidden, resting pointer under the orb's mark wherever the orb now is, so the next task
    /// lifts off from the mark instead of from wherever the orb used to be.
    func follow(orb center: CGPoint, engine: CursorMotionEngine) {
        guard isHome else { return }
        let off = AgentCursorRenderer.bodyCentreOffset
        _ = engine.moveTo(CGPoint(x: center.x - off.width, y: center.y - off.height), preset: .fast, reduceMotion: true)
        engine.hide()
    }

    /// Out of the orb to act: it lifts off the glass and the trip home, if any, is called off.
    func leave(now: Double) {
        let shown = isHome && orbVisible ? 1 : opacity(now: now)
        homeGeneration &+= 1
        if isHome { leftAt = now }
        isHome = false
        settling = false
        homing = nil
        fadeStart = nil
        revealFrom = shown
        revealAt = now
        onActivity?()
    }

    /// How opaque the on-screen pointer is: fading out after work, or fading back in for the next action.
    func opacity(now: Double) -> Double {
        let out = CursorRetirement.opacity(fadeStart: fadeStart, now: now, duration: fadeDuration)
        let t = min(1, max(0, (now - revealAt) / CursorRetirement.revealSec))
        return min(out, revealFrom + (1 - revealFrom) * t * (2 - t))
    }

    /// The overlay needs frames only while the pointer is out and visible, flying home, fading or revealing.
    func needsFrames(now: Double) -> Bool {
        if homing != nil || now - revealAt <= CursorRetirement.revealSec + 0.05 { return true }
        guard let fade = fadeStart else { return !isHome }
        return fade.isFinite && now - fade <= fadeDuration + 0.05
    }

    /// Work has ended. The pointer holds still where it acted for a beat once it has settled, fades out
    /// there, and stays parked (unseen) through the grace period, so a follow-up picks up at the same
    /// spot. Still idle after that, it goes back into the orb with no flight. Stop skips the beat and
    /// shortens the grace. Every step re-checks `idle`, and any newer plan (an action, a re-arm, a
    /// landing) bumps `homeGeneration`, which calls off whatever is still pending from this one.
    /// After the grace, `rejoin` may start a flight home and return its length: the parked pointer then
    /// fades back in where it acted and flies into the orb visibly (voice, same display, motion allowed).
    /// Returning nil keeps the quiet path: it is parked unseen and the orb's mark fades in.
    func retire(stopped: Bool, timing: CursorRetirement.Timing = .live,
                idle: @escaping () -> Bool, moving: @escaping () -> Bool, park: @escaping () -> Void,
                rejoin: @escaping (Double) -> Double? = { _ in nil }) {
        let generation = homeGeneration
        let giveUpAt = LiveClock.monotonicSeconds() + timing.hold + 3
        fadeOut(generation, after: 0, settling: !stopped, timing: timing, giveUpAt: giveUpAt,
                idle: idle, moving: stopped ? { false } : moving)
        DispatchQueue.main.asyncAfter(deadline: .now() + (stopped ? timing.stopGrace : timing.grace)) { [self] in
            guard homeGeneration == generation, !isHome, idle() else { return }
            let now = LiveClock.monotonicSeconds()
            if !stopped, let flight = rejoin(now) {
                revealFrom = opacity(now: now)
                revealAt = now
                return flyHome(now: now, flight: flight)
            }
            if fadeStart == nil { startFade(now: now, timing: timing) }
            let left = max(0, (fadeStart ?? now) + fadeDuration - now)
            DispatchQueue.main.asyncAfter(deadline: .now() + left) { [self] in
                guard homeGeneration == generation, !isHome, idle() else { return }
                park()
                homing = nil
                fadeStart = -.infinity
                landedAt = LiveClock.monotonicSeconds()
                landedQuietly = true
                settling = true
                isHome = true
                onActivity?()
                DispatchQueue.main.asyncAfter(deadline: .now() + CursorRetirement.fadeSec + 0.05) { [self] in
                    guard homeGeneration == generation else { return }
                    settling = false
                }
            }
        }
    }

    /// Fades the pointer once it has held still for a full beat after its last move landed (`settling`
    /// means that beat is still owed), so it never fades mid-motion (up to `giveUpAt`).
    private func fadeOut(_ generation: Int, after delay: Double, settling: Bool, timing: CursorRetirement.Timing,
                         giveUpAt: Double, idle: @escaping () -> Bool, moving: @escaping () -> Bool) {
        let step: @MainActor @Sendable () -> Void = { [self] in
            guard homeGeneration == generation, !isHome, fadeStart == nil, idle() else { return }
            let now = LiveClock.monotonicSeconds()
            if now < giveUpAt, moving() || settling {
                let still = !moving()
                return fadeOut(generation, after: still ? timing.hold : 0.05, settling: !still, timing: timing,
                               giveUpAt: giveUpAt, idle: idle, moving: moving)
            }
            startFade(now: now, timing: timing)
        }
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: step) } else { step() }
    }

    private func startFade(now: Double, timing: CursorRetirement.Timing) {
        fadeDuration = timing.fade
        fadeStart = now
        onActivity?()
    }

    /// Flying home, visible all the way in. On arrival the resting mark appears first and the flying
    /// pointer goes a frame later: both sit at the same spot, so the overlap can't be seen, whereas a
    /// frame with neither reads as a blink. A new task meanwhile (`leave`) calls the landing off.
    func flyHome(now: Double, flight: Double) {
        let generation = homeGeneration
        homing = now...(now + flight)
        fadeStart = nil
        onActivity?()
        DispatchQueue.main.asyncAfter(deadline: .now() + flight) { [self] in
            guard homeGeneration == generation else { return }
            landedAt = LiveClock.monotonicSeconds()
            landedQuietly = false
            isHome = true
            settling = true
            onActivity?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [self] in
                guard homeGeneration == generation else { return }
                homing = nil
                fadeDuration = 0.0001
                fadeStart = -.infinity
                onActivity?()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [self] in
                guard homeGeneration == generation else { return }
                settling = false
            }
        }
    }

    /// The orb's resting mark: fades in after a quiet return, otherwise fully drawn.
    func markOpacity(age: Double) -> Double {
        landedQuietly ? min(1, max(0, age / CursorRetirement.fadeSec)) : 1
    }

    /// Size of the on-screen pointer, about its body's centre, as it leaves or comes home.
    func flightScale(now: Double) -> CGFloat {
        if let h = homing, h.contains(now) { return CursorLift.homing((now - h.lowerBound) / max(0.001, h.upperBound - h.lowerBound)) }
        return CursorLift.leaving(age: now - leftAt)
    }
}

/// The pointer is a sheet resting on the orb's glass: it lifts off toward you as it leaves, arcs up
/// and comes back down on its way home, and presses into the glass for a beat as it lands.
enum CursorLift {
    static func leaving(age: Double) -> CGFloat {
        guard age >= 0, age < 0.6 else { return 1 }
        let rise = 1 - pow(1 - min(1, age / 0.07), 3)
        return 1 + 0.16 * CGFloat(rise * exp(-max(0, age - 0.07) * 9))
    }

    static func homing(_ p: Double) -> CGFloat {
        let x = min(1, max(0, p))
        return 1 + 0.12 * CGFloat(sin(.pi * pow(x, 0.8)))
    }

    static func landed(age: Double) -> CGFloat {
        guard age >= 0, age < 0.6 else { return 1 }
        return 1 - 0.08 * CGFloat(exp(-age * 8) * sin(age * 20))
    }
}

/// The cursor resting on the orb: the same pointer at the same size, lying on the glass with its body
/// centred and a soft shadow on the surface. The on-screen cursor lands exactly here, so swapping
/// between them is instant and seamless: no crossfade, never two cursors at once.
struct ResidentCursorMark: View {
    @ObservedObject var home = CursorHome.shared
    let orbSize: CGFloat
    var animated = true

    var body: some View {
        // Always mounted, so the mark is drawn in the very frame it comes home.
        // Only ticks during the ~0.7 s landing bounce; at rest it stays static so the 720x600 composer
        // never re-renders SwiftUI/RenderBox at 20-30 Hz while idle.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !animated || !home.isHome || !home.orbVisible || !home.settling)) { _ in
            Canvas { ctx, size in
                guard home.isHome else { return }
                let age = LiveClock.monotonicSeconds() - home.landedAt
                ctx.opacity = home.markOpacity(age: age)
                let k = orbSize / 58 * (animated && home.settling && !home.landedQuietly ? CursorLift.landed(age: age) : 1)
                let off = AgentCursorRenderer.bodyCentreOffset
                ctx.translateBy(x: size.width / 2 - off.width * k, y: size.height / 2 - off.height * k)
                ctx.scaleBy(x: k, y: k)
                let rest = CursorState(positionCG: .zero, visible: true)
                AgentCursorRenderer.draw(in: &ctx, at: .zero, state: rest, time: 0, wave: 0)
            }
        }
        .frame(width: orbSize, height: orbSize)
        .allowsHitTesting(false)
    }
}

/// How long a pointer has stood still, and so how far it turns about its pinned tip. Any motion, press,
/// drag, gesture or gap in drawing restarts the count, and the turn eases back to rest in ~0.1 s
/// rather than snapping.
final class CursorIdle {
    private var last: CGPoint?
    private var lastSeen = -Double.infinity
    private var since = 0.0
    private var busyAt = -Double.infinity
    private var angleAtBusy: CGFloat = 0
    private var angle: CGFloat = 0
    private var wasBusy = true

    func wave(_ s: CursorState, now: Double, reduceMotion: Bool) -> CGFloat {
        defer { last = s.positionCG; lastSeen = now }
        guard !reduceMotion else { since = now; angle = 0; return 0 }
        let moved = last.map { hypot($0.x - s.positionCG.x, $0.y - s.positionCG.y) > 0.25 } ?? true
        let pressed = s.pressedAtSec.map { now - $0 < 0.6 } ?? false
        let busy = moved || now - lastSeen > 0.25 || hypot(s.velocityCG.x, s.velocityCG.y) > 1
            || pressed || s.holding || s.hop != nil || !s.gestures.isEmpty
        if busy {
            if !wasBusy { busyAt = now; angleAtBusy = angle }
            since = now
        }
        angle = AgentCursorRenderer.waveAngle(stillFor: now - since) + angleAtBusy * CGFloat(exp(-(now - busyAt) * 30))
        wasBusy = busy
        return angle
    }
}

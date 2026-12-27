import ClankerCore
import SwiftUI

/// The agent cursor's home is inside the orb. While the agent works the cursor is out on screen and
/// the orb is plain; a while after the task ends it is back in the orb, unseen, and its mark fades in.
@MainActor
package final class CursorHome: ObservableObject {
    package static let shared = CursorHome()

    /// Bumped whenever the cursor's plans change, to cancel a pending trip home.
    var homeGeneration = 0
    /// The cursor is resting inside the orb (the orb shows it as its mark).
    @Published package var isHome = true
    /// The composer is on screen, so there is an orb to rest in.
    @Published package var orbVisible = false
    /// Where the orb's centre is, in global CG points, while it is on screen.
    var orbCenterCG: CGPoint?
    /// When the on-screen cursor starts fading (engine time). -inf means already gone.
    @Published var fadeStart: Double? = -.infinity
    var fadeDuration: Double = CursorRetirement.fadeSec
    /// Engine times of the last departure from the orb and the last return to it.
    private var leftAt = -Double.infinity
    private(set) var landedAt = -Double.infinity
    /// While the mark fades in after a return; it is still, and costs nothing, the rest of the time.
    @Published var settling = false
    /// Wakes the overlay stage's display link whenever the pointer comes, goes or fades.
    var onActivity: (() -> Void)?
    /// A pointer that was faded (parked where it last acted, or home with no orb on screen) comes back
    /// by fading in from `revealFrom` at `revealAt` rather than popping.
    var revealFrom = 1.0
    var revealAt = -Double.infinity

    /// Engine time, and work done after a delay in it (tests step both by hand).
    var clock: () -> Double = { LiveClock.monotonicSeconds() }
    var after: (Double, @escaping @MainActor @Sendable () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Keeps the hidden, resting pointer under the orb's mark wherever the orb now is, so the next task
    /// lifts off from the mark instead of from wherever the orb used to be. A working pointer is left alone.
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

    /// The overlay needs frames only while the pointer is out and visible, fading or revealing.
    func needsFrames(now: Double) -> Bool {
        if now - revealAt <= CursorRetirement.revealSec + 0.05 { return true }
        guard let fade = fadeStart else { return !isHome }
        return fade.isFinite && now - fade <= fadeDuration + 0.05
    }

    /// Work has ended. The pointer holds still where it acted for a beat once it has settled, fades out
    /// there, and stays parked (unseen) through the grace period, so a follow-up picks up at the same
    /// spot. Still idle after that, it goes back into the orb unseen, with no flight, and the orb's mark
    /// fades in. Stop skips the beat and
    /// shortens the grace. Every step re-checks `idle`, and any newer plan (an action, a re-arm, a
    /// landing) bumps `homeGeneration`, which calls off whatever is still pending from this one.
    func retire(stopped: Bool, timing: CursorRetirement.Timing = .live,
                idle: @escaping () -> Bool, moving: @escaping () -> Bool, park: @escaping () -> Void) {
        homeGeneration &+= 1
        let generation = homeGeneration
        let giveUpAt = clock() + timing.hold + 3
        fadeOut(generation, after: 0, settling: !stopped, timing: timing, giveUpAt: giveUpAt,
                idle: idle, moving: stopped ? { false } : moving)
        self.after(stopped ? timing.stopGrace : timing.grace) { [self] in
            guard homeGeneration == generation, !isHome, idle() else { return }
            let now = clock()
            if fadeStart == nil { startFade(now: now, timing: timing) }
            let left = max(0, (fadeStart ?? now) + fadeDuration - now)
            self.after(left) { [self] in
                guard homeGeneration == generation, !isHome, idle() else { return }
                park()
                fadeStart = -.infinity
                landedAt = clock()
                settling = true
                isHome = true
                onActivity?()
                self.after(CursorRetirement.fadeSec + 0.05) { [self] in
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
            let now = clock()
            if now < giveUpAt, moving() || settling {
                let still = !moving()
                return fadeOut(generation, after: still ? timing.hold : 0.05, settling: !still, timing: timing,
                               giveUpAt: giveUpAt, idle: idle, moving: moving)
            }
            startFade(now: now, timing: timing)
        }
        if delay > 0 { self.after(delay, step) } else { step() }
    }

    private func startFade(now: Double, timing: CursorRetirement.Timing) {
        fadeDuration = timing.fade
        fadeStart = now
        onActivity?()
    }

    /// The orb's resting mark fades in after a return.
    func markOpacity(age: Double) -> Double { min(1, max(0, age / CursorRetirement.fadeSec)) }

    /// The mark needs frames only while it fades in, with Reduce Motion too: that moves nothing.
    var markTicks: Bool { isHome && orbVisible && settling }

    /// Size of the on-screen pointer, about its body's centre: it lifts off the glass toward you as it leaves.
    func flightScale(now: Double) -> CGFloat {
        let age = now - leftAt
        guard age >= 0, age < 0.6 else { return 1 }
        let rise = 1 - pow(1 - min(1, age / 0.07), 3)
        return 1 + 0.16 * CGFloat(rise * exp(-max(0, age - 0.07) * 9))
    }
}

/// The cursor resting on the orb: the same pointer at the same size, lying on the glass with its body
/// centred and a soft shadow on the surface. The on-screen cursor lifts off from exactly here.
struct ResidentCursorMark: View {
    @ObservedObject var home = CursorHome.shared
    let orbSize: CGFloat

    var body: some View {
        // Always mounted, so the mark is drawn in the very frame it comes home.
        // Ticks only while it fades in; at rest the composer redraws nothing.
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !home.markTicks)) { _ in
            Canvas { ctx, size in
                guard home.isHome else { return }
                ctx.opacity = home.markOpacity(age: LiveClock.monotonicSeconds() - home.landedAt)
                let k = orbSize / 58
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

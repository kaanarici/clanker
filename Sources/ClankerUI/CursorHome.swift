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
    /// Wakes the overlay stage's display link whenever cursor visibility/homing/fade changes.
    var onActivity: (() -> Void)?

    /// Out of the orb to act: it lifts off the glass and the trip home, if any, is called off.
    func leave(now: Double) {
        homeGeneration &+= 1
        if isHome { leftAt = now }
        isHome = false
        settling = false
        homing = nil
        fadeStart = nil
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
                let k = orbSize / 58 * (animated && home.settling ? CursorLift.landed(age: LiveClock.monotonicSeconds() - home.landedAt) : 1)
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

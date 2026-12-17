import CoreGraphics
import Foundation

/// The agent cursor: eased hops between targets, click ripples, gestures and a short trail.
public struct CursorState: Equatable, Sendable {
    public var positionCG: CGPoint
    public var velocityCG: CGPoint
    public var leanRadians: CGFloat
    public var motionState: CursorMotionState
    public var visible: Bool
    public var isPressed: Bool
    public var isDrawing: Bool
    public var treatment: CursorTreatment
    /// Recent hotspot positions, oldest first, covering the last ~0.085 s of motion (for the trail).
    public var trail: [CGPoint] = []
    /// When the last click went down, for the press squish.
    public var pressedAtSec: Double?
    /// A move too far to fly (another display, or a parked cursor): it softly leaves `from` and
    /// arrives at the position, never a hard pop.
    public var hop: CursorHop?
    /// Held down while carrying something (a drag).
    public var holding = false
    /// Calm cues for actions without a click: scroll, typing, key presses.
    public var gestures: [CursorGesture] = []

    public init(
        positionCG: CGPoint = CGPoint(x: 400, y: 300),
        velocityCG: CGPoint = .zero,
        leanRadians: CGFloat = 0,
        motionState: CursorMotionState = .stationary,
        visible: Bool = false,
        isPressed: Bool = false,
        isDrawing: Bool = false,
        treatment: CursorTreatment = .live
    ) {
        self.positionCG = positionCG
        self.velocityCG = velocityCG
        self.leanRadians = leanRadians
        self.motionState = motionState
        self.visible = visible
        self.isPressed = isPressed
        self.isDrawing = isDrawing
        self.treatment = treatment
    }
}

/// A soft hop: fade and shrink out at `from`, then fade and grow in at the cursor's position,
/// slightly overlapped. With Reduce Motion it only fades.
public struct CursorHop: Equatable, Sendable {
    public var from: CGPoint
    public var startSec: Double
    public var fadeOnly: Bool
    public static let outSec = 0.12, inSec = 0.12, overlapSec = 0.06
    public static var totalSec: Double { outSec + inSec - overlapSec }

    /// Opacity and scale of the leaving cursor (at `from`) and the arriving one, at `now`.
    public func phases(at now: Double) -> (leaving: (opacity: Double, scale: Double), arriving: (opacity: Double, scale: Double)) {
        let t = now - startSec
        let o = min(1, max(0, t / Self.outSec)), i = min(1, max(0, (t - (Self.outSec - Self.overlapSec)) / Self.inSec))
        let eo = o * o * (3 - 2 * o), ei = i * i * (3 - 2 * i)
        return ((1 - eo, fadeOnly ? 1 : 1 - 0.35 * eo), (ei, fadeOnly ? 1 : 0.65 + 0.35 * ei))
    }

    public func isDone(at now: Double) -> Bool { now - startSec >= Self.totalSec }
}

/// A small cue drawn at the cursor for an action that has no click.
public struct CursorGesture: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Unit direction of the scroll (y down is positive, as on screen).
        case scroll(dx: CGFloat, dy: CGFloat)
        case typing
        case key
    }
    public let id: UUID
    public let kind: Kind
    public let createdAtSec: Double
    public let durationSec: Double

    public func progress(at now: Double) -> Double { min(1, max(0, (now - createdAtSec) / durationSec)) }
}

public final class CursorMotionEngine: @unchecked Sendable {
    /// Display bounds in global CG points; set by the overlay stage.
    var displays: [CGRect] = []
    private let lock = NSLock()

    public private(set) var state: CursorState
    private var startPointCG: CGPoint
    private var targetPointCG: CGPoint
    private var moveStartSec: Double = 0
    private var moveDurationSec: Double = 0
    private var activeAnimation: Bool = false
    public private(set) var ripples: [ClickRipple] = []
    private var lastTickSec: Double?
    private var legs: [CGPoint] = []
    private var legReduceMotion = false
    private var trailSamples: [(point: CGPoint, at: Double)] = []
    static let trailSec = 0.085

    public init(initialPositionCG: CGPoint = CGPoint(x: 400, y: 300), treatment: CursorTreatment = .live) {
        self.state = CursorState(positionCG: initialPositionCG, treatment: treatment)
        self.startPointCG = initialPositionCG
        self.targetPointCG = initialPositionCG
    }

    public static let maxExplicitMoveSec = 1.2

    /// Computes move duration with a logarithmic timing model:
    /// - Fast preset or speeds >= 4500 pt/s: immediate (0s, or 0.016s smooth snap).
    /// - Explicit SPEED override: `distance / speed`.
    /// - Ordinary Balanced / Deliberate moves: logarithmic timing calibrated at 600 desktop points.
    public static func computeMoveDuration(
        distancePoints: Double,
        preset: CursorSpeedPreset,
        explicitSpeedPtsPerSec: Double? = nil,
        reduceMotion: Bool = false
    ) -> Double {
        guard distancePoints > 0.5 else { return 0 }
        if reduceMotion { return 0 }

        if let explicit = explicitSpeedPtsPerSec, explicit.isFinite, explicit >= 1.0 {
            if explicit >= 4500.0 { return 0 }
            return min(maxExplicitMoveSec, max(0.016, distancePoints / explicit))
        }

        switch preset {
        case .fast:
            return 0
        case .balanced, .deliberate:
            let baseDurationAt600 = 600.0 / preset.calibratedPointsPerSecond
            // Logarithmic calibration: equals `baseDurationAt600` when distance == 600pt
            let scale = log2(1.0 + distancePoints / 120.0) / log2(1.0 + 600.0 / 120.0)
            // Long hops (often across displays) are capped so they never feel slow.
            return min(preset == .deliberate ? 0.95 : 0.7, max(0.06, baseDurationAt600 * scale))
        }
    }

    /// A hand's reach: it picks up speed quickly, peaks before the middle, then settles gently onto
    /// the target. (Minimum-jerk motion on slightly front-loaded time.)
    static func flightCurve(_ t: Double) -> Double {
        let u = pow(min(1, max(0, t)), 0.8)
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    public func setTreatment(_ treatment: CursorTreatment) {
        lock.lock()
        state.treatment = treatment
        lock.unlock()
    }

    func setDisplays(_ rects: [CGRect]) { lock.withLock { displays = rects } }

    public func moveTo(
        _ targetCG: CGPoint,
        preset: CursorSpeedPreset,
        explicitSpeedPtsPerSec: Double? = nil,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) -> Double {
        lock.lock()
        defer { lock.unlock() }

        legs.removeAll()
        state.holding = false
        let dist = Double(hypot(targetCG.x - state.positionCG.x, targetCG.y - state.positionCG.y))
        // Across displays, far from a hidden or parked cursor, or with Reduce Motion: a soft hop
        // (fade out here, fade in there), never a flight across the desktop and never a pop.
        let flight = Self.computeMoveDuration(distancePoints: dist, preset: preset,
                                              explicitSpeedPtsPerSec: explicitSpeedPtsPerSec, reduceMotion: false)
        // A visible pointer never pops: a move too quick to fly hops too.
        let instant = flight < 0.05 && state.visible && dist > 2
        if (Self.hops(from: state.positionCG, to: targetCG, visible: state.visible, displays: displays, reduceMotion: reduceMotion) || instant),
           dist > 0.5 {
            state.hop = CursorHop(from: state.positionCG, startSec: nowSec, fadeOnly: reduceMotion)
            state.positionCG = targetCG
            state.velocityCG = .zero
            state.leanRadians = 0
            state.motionState = .stationary
            state.visible = true
            activeAnimation = false
            startPointCG = targetCG
            targetPointCG = targetCG
            trailSamples.removeAll()   // no streak across the hop
            return CursorHop.totalSec
        }
        let duration = Self.computeMoveDuration(
            distancePoints: dist,
            preset: preset,
            explicitSpeedPtsPerSec: explicitSpeedPtsPerSec,
            reduceMotion: reduceMotion
        )
        state.visible = true
        startPointCG = state.positionCG
        targetPointCG = targetCG
        moveStartSec = nowSec
        moveDurationSec = duration

        if duration <= 0.001 {
            state.positionCG = targetCG
            state.velocityCG = .zero
            state.leanRadians = 0
            state.motionState = .stationary
            activeAnimation = false
        } else {
            activeAnimation = true
            state.motionState = dist > 260 ? .flight : .approach
        }
        return duration
    }

    /// Whether a move hops (fades across) instead of flying.
    static func hops(from: CGPoint, to: CGPoint, visible: Bool, displays: [CGRect], reduceMotion: Bool) -> Bool {
        if reduceMotion { return true }
        let crossesDisplays = !displays.isEmpty && displays.firstIndex { $0.contains(from) } != displays.firstIndex { $0.contains(to) }
        return crossesDisplays || (!visible && hypot(to.x - from.x, to.y - from.y) > 900)
    }

    /// A drag: after reaching the start, the pointer presses and carries the item to `end` at an even
    /// pace, then lets go.
    public func carry(to end: CGPoint, reduceMotion: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        legs.append(end)
        legReduceMotion = reduceMotion
    }

    /// A calm cue at the cursor for scrolling, typing or a key press.
    public func emitGesture(_ kind: CursorGesture.Kind, durationSec: Double, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock()
        defer { lock.unlock() }
        state.visible = true
        state.gestures.append(CursorGesture(id: UUID(), kind: kind, createdAtSec: nowSec, durationSec: durationSec))
    }

    public func snapToDrawingPoint(_ pointCG: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        let dx = pointCG.x - state.positionCG.x
        let dy = pointCG.y - state.positionCG.y
        state.positionCG = pointCG
        state.velocityCG = CGPoint(x: dx * 60, y: dy * 60)
        state.leanRadians = max(-0.18, min(0.18, dx * 0.008))
        state.visible = true
        state.isDrawing = true
        state.motionState = .tracking
        activeAnimation = false
    }

    public func emitClickRipple(at pointCG: CGPoint, isRightClick: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock()
        defer { lock.unlock() }
        state.positionCG = pointCG
        state.visible = true
        state.isPressed = true
        state.pressedAtSec = nowSec
        ripples.append(
            ClickRipple(
                id: UUID(),
                centerCG: pointCG,
                createdAtSec: nowSec,
                durationSec: 0.42,
                isRightClick: isRightClick
            )
        )
    }

    public func haltImmediately() {
        lock.lock()
        defer { lock.unlock() }
        activeAnimation = false
        targetPointCG = state.positionCG
        state.velocityCG = .zero
        state.leanRadians = 0
        state.isPressed = false
        state.isDrawing = false
        state.motionState = .stationary
    }

    public func hide() {
        lock.lock()
        defer { lock.unlock() }
        activeAnimation = false
        state.visible = false
        state.isDrawing = false
        state.isPressed = false
        ripples.removeAll()
    }

    /// Advances pointer interpolation and click ripples at display refresh rate (60Hz / 120Hz / ProMotion).
    @discardableResult
    public func tick(nowSec: Double = LiveClock.monotonicSeconds()) -> (cursor: CursorState, ripples: [ClickRipple]) {
        lock.lock()
        defer { lock.unlock() }

        let dt = max(1.0 / 240.0, min(0.1, nowSec - (lastTickSec ?? nowSec - 1.0 / 60.0)))
        lastTickSec = nowSec

        if activeAnimation {
            let elapsed = max(0, nowSec - moveStartSec)
            let rawT = moveDurationSec > 0 ? min(1.0, elapsed / moveDurationSec) : 1.0
            let eased = Self.flightCurve(rawT)
            let prev = state.positionCG
            let nx = startPointCG.x + (targetPointCG.x - startPointCG.x) * CGFloat(eased)
            let ny = startPointCG.y + (targetPointCG.y - startPointCG.y) * CGFloat(eased)
            state.positionCG = CGPoint(x: nx, y: ny)
            state.velocityCG = CGPoint(x: (nx - prev.x) / dt, y: (ny - prev.y) / dt)
            state.leanRadians = max(-0.22, min(0.22, (nx - prev.x) * 0.012))

            if rawT >= 1.0 {
                activeAnimation = false
                state.positionCG = targetPointCG
                state.velocityCG = .zero
                state.leanRadians = 0
                state.motionState = .stationary
                state.holding = false
            } else if rawT > 0.72 {
                state.motionState = .approach
            }
        } else {
            // Smoothly decay lean and press feedback
            state.leanRadians *= 0.80
            if abs(state.leanRadians) < 0.002 { state.leanRadians = 0 }
            if state.isPressed {
                state.isPressed = false
            }
        }

        // The next drag leg starts once the pointer has arrived: press, then carry at an even pace.
        if !activeAnimation, !legs.isEmpty {
            let end = legs.removeFirst()
            let dist = Double(hypot(end.x - state.positionCG.x, end.y - state.positionCG.y))
            startPointCG = state.positionCG
            targetPointCG = end
            moveStartSec = nowSec
            moveDurationSec = legReduceMotion ? 0.001 : min(1.0, max(0.25, dist / 900))
            activeAnimation = true
            state.holding = true
            state.pressedAtSec = nowSec
        }
        if let hop = state.hop, hop.isDone(at: nowSec) { state.hop = nil }
        state.gestures.removeAll { nowSec - $0.createdAtSec > $0.durationSec }
        ripples.removeAll { $0.isExpired(at: nowSec) }
        // Trail: where the pointer was over the last moment; it drains away once it stops.
        if state.visible { trailSamples.append((state.positionCG, nowSec)) }
        trailSamples.removeAll { nowSec - $0.at > Self.trailSec }
        state.trail = trailSamples.map(\.point)
        return (state, ripples)
    }
}

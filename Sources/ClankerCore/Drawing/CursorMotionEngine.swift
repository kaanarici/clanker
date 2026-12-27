import CoreGraphics
import Foundation

/// The agent cursor: eased hops between targets, click ripples, gestures and a short trail.
public struct CursorState: Equatable, Sendable {
    public var positionCG: CGPoint
    public var velocityCG: CGPoint
    public var visible: Bool
    public var isPressed: Bool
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
    /// The body's liquid give, pinned at the tip: it stretches along `stretchAngle` (the direction of
    /// travel) with speed, up to `CursorMotionEngine.maxStretch`, lags a beat behind and squashes a
    /// touch (negative) as the pointer stops before settling. Zero at rest.
    public var stretch: CGFloat = 0
    public var stretchAngle: CGFloat = 0

    public init(
        positionCG: CGPoint = CGPoint(x: 400, y: 300),
        velocityCG: CGPoint = .zero,
        visible: Bool = false,
        isPressed: Bool = false
    ) {
        self.positionCG = positionCG
        self.velocityCG = velocityCG
        self.visible = visible
        self.isPressed = isPressed
    }
}

/// A quick transition. On one screen the pointer travels continuously. Across displays
/// the two ends crossfade, and Reduce Motion also suppresses scaling.
public struct CursorHop: Equatable, Sendable {
    public var from: CGPoint
    public var startSec: Double
    public var fadeOnly: Bool
    var travelSec: Double? = nil
    public var isCrossfade: Bool { travelSec == nil }
    public static let outSec = 0.12, inSec = 0.12, overlapSec = 0.06
    public static var totalSec: Double { outSec + inSec - overlapSec }

    /// Opacity and scale of the leaving cursor (at `from`) and the arriving one, at `now`.
    public func phases(at now: Double) -> (leaving: (opacity: Double, scale: Double), arriving: (opacity: Double, scale: Double)) {
        // A moving hop has just one body, drawn at the interpolated hotspot.
        if !isCrossfade { return ((0, 1), (1, 1)) }
        let t = now - startSec
        let o = min(1, max(0, t / Self.outSec)), i = min(1, max(0, (t - (Self.outSec - Self.overlapSec)) / Self.inSec))
        let eo = o * o * (3 - 2 * o), ei = i * i * (3 - 2 * i)
        return ((1 - eo, fadeOnly ? 1 : 1 - 0.35 * eo), (ei, fadeOnly ? 1 : 0.65 + 0.35 * ei))
    }

    public func isDone(at now: Double) -> Bool { now - startSec >= (travelSec ?? Self.totalSec) }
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
    private var _displays: [CGRect] = []
    var displays: [CGRect] {
        get { lock.withLock { _displays } }
        set { lock.withLock { _displays = newValue } }
    }
    private let lock = NSLock()

    private var _state: CursorState
    public var state: CursorState { lock.withLock { _state } }
    private var startPointCG: CGPoint
    private var targetPointCG: CGPoint
    private var moveStartSec: Double = 0
    private var moveDurationSec: Double = 0
    private var activeAnimation: Bool = false
    /// The pen moved the pointer since the last frame; once it lifts, the pointer comes to rest.
    private var drewSinceTick = false
    /// When the flight was shortened to keep pace with quick actions, its speed ramp (share of the
    /// flight) for a near-linear cruise (see `cruiseCurve`); nil for a calm flight.
    private var flightRamp: Double?
    private var _ripples: [ClickRipple] = []
    public var ripples: [ClickRipple] { lock.withLock { _ripples } }
    private var lastTickSec: Double?
    private var legs: [CGPoint] = []
    private var legReduceMotion = false
    private var trailSamples: [(point: CGPoint, at: Double)] = []
    static let trailSec = 0.085
    private var lastActionSec: Double?
    private var paceGapSec: Double?
    /// Velocity carried into a flight that interrupted another, so a new target bends the path
    /// instead of stopping the pointer dead (points over the whole flight; see `tick`).
    private var carryCG: CGPoint = .zero
    private var stretchVelocity: CGFloat = 0
    /// Most the body stretches, and the farthest an interrupted flight keeps drifting its old way.
    static let maxStretch: CGFloat = 0.22, maxCarryBulge: CGFloat = 36

    /// Actions further apart than this get the calm pace.
    static let calmGapSec = 1.0
    /// A move or drag leg lands within this share of the gap between actions, and a cue (ripple,
    /// key tick, scroll chevrons, caret) ends within `cueShare`, so the next action never meets a
    /// cursor still busy with the last one.
    static let moveShare = 0.6, cueShare = 0.8
    /// The shortest paced flight: still a visible flight, never a hop or a pop.
    static let minPacedMoveSec = 0.045
    /// A rushed flight's top speed (55 pt a frame at 120 Hz): a long move takes the time it needs to
    /// stay a readable glide, as long as it still lands within `landShare` of the gap.
    static let cruiseSpeed = 6600.0, maxCruiseRamp = 0.3, minCruiseRamp = 0.12, landShare = 0.9

    /// The longest ease in and out that keeps the cruise's peak under `cruiseSpeed`.
    static func cruiseRamp(distance: Double, duration: Double) -> Double {
        min(maxCruiseRamp, max(minCruiseRamp, 1 - distance / (cruiseSpeed * max(duration, 1e-3))))
    }

    /// A move's time when actions come quickly: its share of the gap, or longer if the distance needs
    /// it to stay under `cruiseSpeed`, but never past `landShare` of the gap or the calm time.
    static func pacedFlight(_ calm: Double, distance: Double, gap: Double?) -> Double {
        guard let gap else { return calm }
        let reach = min(distance / (cruiseSpeed * (1 - maxCruiseRamp)), gap * landShare)
        return min(calm, max(minPacedMoveSec, gap * moveShare, reach))
    }

    /// Notes an action at `now` (a click's move and ripple count once) and returns the gap the
    /// cursor has before the next one, judged by the last gap; nil when actions are calm.
    private func notePace(_ now: Double) -> Double? {
        if let last = lastActionSec, now - last < 0.02 { return paceGapSec }
        paceGapSec = lastActionSec.map { now - $0 }.flatMap { $0 < Self.calmGapSec ? $0 : nil }
        lastActionSec = now
        // Cues still playing from earlier actions wind down within the new gap too.
        if let gap = paceGapSec {
            let end = now + gap * Self.cueShare
            _ripples = _ripples.map { r in
                ClickRipple(id: r.id, centerCG: r.centerCG, createdAtSec: r.createdAtSec,
                            durationSec: min(r.durationSec, max(0, end - r.createdAtSec)), isRightClick: r.isRightClick)
            }
            _state.gestures = _state.gestures.map { g in
                CursorGesture(id: g.id, kind: g.kind, createdAtSec: g.createdAtSec, durationSec: min(g.durationSec, max(0, end - g.createdAtSec)))
            }
        }
        return paceGapSec
    }

    private static func paced(_ duration: Double, share: Double, gap: Double?, floor: Double) -> Double {
        guard let gap else { return duration }
        return min(duration, max(floor, gap * share))
    }

    public init(initialPositionCG: CGPoint = CGPoint(x: 400, y: 300)) {
        self._state = CursorState(positionCG: initialPositionCG)
        self.startPointCG = initialPositionCG
        self.targetPointCG = initialPositionCG
    }

    /// Computes move duration with a logarithmic timing model:
    /// - Fast has no requested duration; a visible cursor still travels smoothly.
    /// - Balanced / Deliberate moves use logarithmic timing calibrated at 600 desktop points.
    public static func computeMoveDuration(
        distancePoints: Double,
        preset: CursorSpeedPreset,
        reduceMotion: Bool = false
    ) -> Double {
        guard distancePoints > 0.5 else { return 0 }
        if reduceMotion { return 0 }

        switch preset {
        case .fast:
            return 0
        case .balanced, .deliberate:
            let baseDurationAt600 = 600.0 / preset.calibratedPointsPerSecond
            // Logarithmic calibration: equals `baseDurationAt600` when distance == 600pt
            let scale = log2(1.0 + distancePoints / 120.0) / log2(1.0 + 600.0 / 120.0)
            // Long hops (often across displays) are capped so they never feel slow.
            return min(preset == .deliberate ? 0.95 : 0.48, max(0.045, baseDurationAt600 * scale))
        }
    }

    /// A hand's reach: it picks up speed quickly, peaks before the middle, then settles gently onto
    /// the target. (Minimum-jerk motion on slightly front-loaded time.)
    static func flightCurve(_ t: Double) -> Double {
        let u = pow(min(1, max(0, t)), 0.8)
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    func setDisplays(_ rects: [CGRect]) { lock.withLock { _displays = rects } }

    public func moveTo(
        _ targetCG: CGPoint,
        preset: CursorSpeedPreset,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) -> Double {
        lock.lock()
        defer { lock.unlock() }

        // Streamed arguments preview a target before the final command arrives. Restarting
        // that flight also treats the token gap as the pace of the next physical action.
        if activeAnimation, !reduceMotion, !_state.holding, legs.isEmpty, targetCG == targetPointCG {
            return max(0, moveStartSec + moveDurationSec - nowSec)
        }
        legs.removeAll()
        _state.holding = false
        let gap = notePace(nowSec)
        let dist = Double(hypot(targetCG.x - _state.positionCG.x, targetCG.y - _state.positionCG.y))
        if Self.hops(from: _state.positionCG, to: targetCG, visible: _state.visible,
                     displays: _displays, reduceMotion: reduceMotion), dist > 0.5 {
            _state.hop = CursorHop(from: _state.positionCG, startSec: nowSec, fadeOnly: reduceMotion)
            _state.positionCG = targetCG
            _state.velocityCG = .zero
            _state.visible = true
            activeAnimation = false
            startPointCG = targetCG
            targetPointCG = targetCG
            trailSamples.removeAll()   // no streak across the hop
            carryCG = .zero
            _state.stretch = 0
            stretchVelocity = 0
            return CursorHop.totalSec
        }
        let requested = Self.computeMoveDuration(distancePoints: dist, preset: preset, reduceMotion: reduceMotion)
        // Fast still dispatches immediately. Let the visual hop use enough frames to
        // cover the distance, with the same acceleration budget as a paced flight.
        let quick = requested == 0 && dist > 0.5
        let calm = quick ? max(0.075, dist / (Self.cruiseSpeed * (1 - Self.maxCruiseRamp))) : requested
        let duration = Self.pacedFlight(calm, distance: dist, gap: gap)
        _state.hop = quick ? CursorHop(from: _state.positionCG, startSec: nowSec, fadeOnly: false, travelSec: duration) : nil
        // Mid-flight, the pointer keeps its momentum and curves onto the new target.
        let v = activeAnimation ? _state.velocityCG : .zero
        _state.visible = true
        startPointCG = _state.positionCG
        targetPointCG = targetCG
        moveStartSec = nowSec
        moveDurationSec = duration
        flightRamp = quick || duration < calm - 1e-9 ? Self.cruiseRamp(distance: dist, duration: duration) : nil
        carryCG = Self.carry(velocity: v, duration: duration)

        if duration <= 0.001 {
            _state.positionCG = targetCG
            _state.velocityCG = .zero
            activeAnimation = false
        } else {
            activeAnimation = true
        }
        return duration
    }

    /// The momentum term for a flight that cuts into another: `carry * bend(u)` leaves the start with
    /// the old velocity and fades out by the landing, its drift capped at `maxCarryBulge`.
    static func carry(velocity v: CGPoint, duration: Double) -> CGPoint {
        guard duration > 0.001 else { return .zero }
        let c = CGPoint(x: v.x * duration, y: v.y * duration)
        let peak = hypot(c.x, c.y) * bend(0.25)
        guard peak > maxCarryBulge else { return c }
        return CGPoint(x: c.x * maxCarryBulge / peak, y: c.y * maxCarryBulge / peak)
    }

    /// Near-linear: speed eases up over the first `r` of the flight, holds, and eases down over the
    /// last, so a quick long move peaks at only 1/(1 - r) of its average speed.
    static func cruiseCurve(_ t: Double, ramp r: Double) -> Double {
        let x = min(1, max(0, t)), peak = 1 / (1 - r)
        func ramp(_ s: Double) -> Double { let u = s / r; return peak * r * (u * u * u - u * u * u * u / 2) }
        if x < r { return ramp(x) }
        if x > 1 - r { return 1 - ramp(1 - x) }
        return peak * (x - r / 2)
    }

    static func minimumJerk(_ t: Double) -> Double {
        let u = min(1, max(0, t))
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    /// Zero at both ends with unit slope at the start and a flat landing: u(1-u)^3.
    static func bend(_ u: Double) -> CGFloat { CGFloat(u * pow(1 - u, 3)) }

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
        _state.visible = true
        // Quickly fade out older cues from earlier steps so rapid state changes stay crisp,
        // while allowing cues emitted together at the same instant to coexist.
        _state.gestures = _state.gestures.map { g in
            let elapsed = nowSec - g.createdAtSec
            guard elapsed >= 0.05 else { return g }
            return CursorGesture(id: g.id, kind: g.kind, createdAtSec: g.createdAtSec,
                                 durationSec: min(g.durationSec, elapsed + 0.08))
        }
        let d = Self.paced(durationSec, share: Self.cueShare, gap: notePace(nowSec), floor: 0.12)
        _state.gestures.append(CursorGesture(id: UUID(), kind: kind, createdAtSec: nowSec, durationSec: d))
    }

    public func snapToDrawingPoint(_ pointCG: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        let dx = pointCG.x - _state.positionCG.x
        let dy = pointCG.y - _state.positionCG.y
        _state.positionCG = pointCG
        _state.velocityCG = CGPoint(x: dx * 60, y: dy * 60)
        drewSinceTick = true
        _state.visible = true
        activeAnimation = false
    }

    public func emitClickRipple(at pointCG: CGPoint, isRightClick: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock()
        defer { lock.unlock() }
        // Mid-flight the pointer lands on its own; snapping it to the click would jump it for a frame.
        if !activeAnimation { _state.positionCG = pointCG }
        _state.visible = true
        _state.isPressed = true
        _state.pressedAtSec = nowSec
        _ripples.append(
            ClickRipple(
                id: UUID(),
                centerCG: pointCG,
                createdAtSec: nowSec,
                durationSec: Self.paced(0.42, share: Self.cueShare, gap: notePace(nowSec), floor: 0),
                isRightClick: isRightClick
            )
        )
    }

    public func haltImmediately() {
        lock.lock()
        defer { lock.unlock() }
        activeAnimation = false
        legs.removeAll()
        _state.holding = false
        targetPointCG = _state.positionCG
        _state.velocityCG = .zero
        _state.isPressed = false
        carryCG = .zero
    }

    /// True while pointer motion, ripples, gestures, hops, trails or press squish still need frame ticks.
    public func hasActiveAnimation(at nowSec: Double = LiveClock.monotonicSeconds()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if activeAnimation || !legs.isEmpty || _state.hop != nil || !_ripples.isEmpty
            || !_state.gestures.isEmpty || !trailSamples.isEmpty || _state.isPressed {
            return true
        }
        if _state.stretch != 0 { return true }
        if let pressed = _state.pressedAtSec, nowSec >= pressed, nowSec - pressed < 0.65 { return true }
        return false
    }

    public func hide() {
        lock.lock()
        defer { lock.unlock() }
        activeAnimation = false
        legs.removeAll()
        _state.visible = false
        _state.isPressed = false
        _state.holding = false
        _state.hop = nil
        _state.gestures.removeAll()
        trailSamples.removeAll()
        _state.trail.removeAll()
        _ripples.removeAll()
        carryCG = .zero
        _state.stretch = 0
        stretchVelocity = 0
    }

    /// Advances pointer interpolation and click ripples at display refresh rate (60Hz / 120Hz / ProMotion).
    @discardableResult
    public func tick(nowSec: Double = LiveClock.monotonicSeconds()) -> (cursor: CursorState, ripples: [ClickRipple]) {
        lock.lock()
        defer { lock.unlock() }

        let rawDT = nowSec - (lastTickSec ?? nowSec - 1.0 / 60.0)
        let dt = rawDT > 0.25 ? (1.0 / 60.0) : max(1.0 / 240.0, min(0.1, rawDT))
        lastTickSec = nowSec

        if activeAnimation {
            let elapsed = max(0, nowSec - moveStartSec)
            let rawT = moveDurationSec > 0 ? min(1.0, elapsed / moveDurationSec) : 1.0
            // From rest a hand's reach; already moving, an even ease so the carried momentum leads.
            // Keeping pace with quick actions, a near-linear cruise so speed never spikes.
            let eased = flightRamp.map { Self.cruiseCurve(rawT, ramp: $0) }
                ?? (carryCG == .zero ? Self.flightCurve(rawT) : Self.minimumJerk(rawT))
            let prev = _state.positionCG
            let b = Self.bend(rawT)
            let nx = startPointCG.x + (targetPointCG.x - startPointCG.x) * CGFloat(eased) + carryCG.x * b
            let ny = startPointCG.y + (targetPointCG.y - startPointCG.y) * CGFloat(eased) + carryCG.y * b
            _state.positionCG = CGPoint(x: nx, y: ny)
            _state.velocityCG = CGPoint(x: (nx - prev.x) / dt, y: (ny - prev.y) / dt)

            if rawT >= 1.0 {
                activeAnimation = false
                _state.positionCG = targetPointCG
                _state.velocityCG = .zero
                _state.holding = false
                carryCG = .zero
            }
        } else {
            _state.isPressed = false
            if drewSinceTick { drewSinceTick = false } else { _state.velocityCG = .zero }
        }

        // The next drag leg starts once the pointer has arrived: press, then carry at an even pace.
        if !activeAnimation, !legs.isEmpty {
            let end = legs.removeFirst()
            let dist = Double(hypot(end.x - _state.positionCG.x, end.y - _state.positionCG.y))
            startPointCG = _state.positionCG
            targetPointCG = end
            moveStartSec = nowSec
            moveDurationSec = legReduceMotion ? 0.001
                : Self.paced(min(1.0, max(0.25, dist / 900)), share: Self.moveShare, gap: paceGapSec, floor: Self.minPacedMoveSec)
            activeAnimation = true
            flightRamp = nil
            carryCG = .zero
            _state.holding = true
            _state.pressedAtSec = nowSec
        }
        stepStretch(dt: dt)
        if let hop = _state.hop, hop.isDone(at: nowSec) { _state.hop = nil }
        _state.gestures.removeAll { nowSec - $0.createdAtSec > $0.durationSec }
        _ripples.removeAll { $0.isExpired(at: nowSec) }
        // Trail: only sample while the pointer is actually moving so the trail drains to empty at rest.
        if _state.visible && (activeAnimation || hypot(_state.velocityCG.x, _state.velocityCG.y) > 1) {
            trailSamples.append((_state.positionCG, nowSec))
        }
        trailSamples.removeAll { nowSec - $0.at > Self.trailSec }
        _state.trail = trailSamples.map(\.point)
        return (_state, _ripples)
    }

    /// Speed at which the body starts to stretch, and the speed past it that reaches `maxStretch`.
    static let stretchOnset = 500.0, stretchSpan = 7000.0

    static func stretchGoal(speed: Double) -> CGFloat {
        CGFloat(min(Double(maxStretch), max(0, (speed - stretchOnset) / stretchSpan)))
    }

    /// A soft spring (about 5 Hz, damping 0.6) toward the goal, integrated in small steps so 60 and
    /// 120 Hz look the same: the body lags the pointer's speed and squashes once as it settles. The
    /// axis follows the travel and holds once the pointer slows, so the squash lands along it.
    private func stepStretch(dt: Double) {
        let v = _state.velocityCG, speed = Double(hypot(v.x, v.y))
        if speed > 200 { _state.stretchAngle = atan2(v.y, v.x) }
        let goal = Self.stretchGoal(speed: speed)
        let w = 2 * Double.pi * 5.0, z = 0.6
        let steps = max(1, Int((dt / (1.0 / 480)).rounded(.up))), h = CGFloat(dt / Double(steps))
        var s = _state.stretch, sv = stretchVelocity
        for _ in 0..<steps {
            sv += (CGFloat(w * w) * (goal - s) - CGFloat(2 * z * w) * sv) * h
            s += sv * h
        }
        s = min(Self.maxStretch * 1.1, max(-Self.maxStretch * 0.5, s))
        if goal == 0, abs(s) < 0.002, abs(sv) < 0.02 { s = 0; sv = 0 }
        _state.stretch = s
        stretchVelocity = sv
    }
}

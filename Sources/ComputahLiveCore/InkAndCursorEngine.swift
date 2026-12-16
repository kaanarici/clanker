import CoreGraphics
import Foundation

// MARK: - Ink Pen Physics & Dynamics

public struct InkRibbonSample: Equatable, Sendable {
    public let point: CGPoint
    public let width: CGFloat
    public let opacity: CGFloat
    public let pressure: CGFloat
    public let distanceTravelled: CGFloat
}

public struct RenderedInkStroke: Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: InkPrimitiveKind
    public var style: InkStyle
    public var rawControlPoints: [CGPoint]
    public var resampledPoints: [CGPoint]
    public var samples: [InkRibbonSample]
    public var revealedCount: Int
    public var isFinalized: Bool
    public var isCancelled: Bool
    public var cancelFade: CGFloat
    public var createdAtSec: Double
    public var completedAtSec: Double?
    /// Fractional samples carried between ticks so drawing speed is independent of frame rate.
    public var revealCarry: Double = 0
    /// Interior colour for closed shapes (circle, rect, box, fill), "#RRGGBB" or "#RRGGBBAA".
    public var fillHex: String? = nil
    /// Highlighter: a wide translucent marker drawn beneath text and ink.
    public var highlighter: Bool = false
    /// Sample indices removed by the eraser; segments touching them are not drawn.
    public var erasedSamples: Set<Int> = []
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    public var visibleSamples: ArraySlice<InkRibbonSample> {
        let count = min(revealedCount, samples.count)
        return samples[0..<max(0, count)]
    }
}

/// Computah's own windows that the agent should see and act on (onboarding practice, practice
/// studio). Everything else Computah shows stays hidden from the model.
public enum PracticeSurfaces {
    nonisolated(unsafe) private static var numbers: Set<UInt32> = []
    private static let lock = NSLock()

    public static var windowNumbers: Set<UInt32> { lock.withLock { numbers } }
    public static func add(_ windowNumber: Int) { lock.withLock { _ = numbers.insert(UInt32(windowNumber)) } }
    public static func remove(_ windowNumber: Int) { lock.withLock { _ = numbers.remove(UInt32(windowNumber)) } }
}

/// Named text sizes for labels (font size; headline is emphasized).
public enum LabelTextStyle: String, CaseIterable, Sendable {
    case caption, body, headline, title, largeTitle

    public var fontSize: CGFloat {
        switch self {
        case .caption: return 13
        case .body: return 17
        case .headline: return 17
        case .title: return 22
        case .largeTitle: return 30
        }
    }

    public var emphasized: Bool { self == .headline || self == .title || self == .largeTitle }
}

/// How a label is drawn: light text with a dark halo, dark text with a light halo, or plain text.
public enum LabelStyle: String, Codable, Sendable, CaseIterable {
    case light, dark, plain
}

public struct CalloutLabelState: Equatable, Identifiable, Sendable {
    public let id: String
    public var anchorCG: CGPoint
    public var fullText: String
    public var revealedCharacters: Int
    public var createdAtSec: Double
    public var opacity: CGFloat
    public var isCancelled: Bool
    public var colorHex: String = "#FFFFFF"
    public var fontSize: CGFloat = 15
    public var emphasized: Bool = false
    /// Set for platter annotations: a glass panel behind the text, in desktop CG points.
    public var platterRect: CGRect? = nil
    public var platterTintHex: String? = nil
    /// Shown whole without the pen (Reduce Motion).
    public var writtenInstantly: Bool = false
    /// Font family or PostScript name; nil uses the system font.
    public var fontName: String? = nil
    /// Corner radius for platters; nil means fully rounded up to 22 pt.
    public var platterCornerRadius: CGFloat? = nil
    public var style: LabelStyle = .light
    /// Set when an edit changes the label's size, color, style or position, with the values before it,
    /// so the change can animate from them.
    public var restyledAtSec: Double? = nil
    public var previousFontSize: CGFloat? = nil
    public var previousColorHex: String? = nil
    public var previousAnchorCG: CGPoint? = nil
    /// Exact target point the glass label tethers back to (nil when the label sits directly on its anchor).
    public var tetherAnchorCG: CGPoint? = nil
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    public var visibleText: String {
        guard revealedCharacters > 0 else { return "" }
        if revealedCharacters >= fullText.count { return fullText }
        return String(fullText.prefix(revealedCharacters))
    }
}

public struct ClickRipple: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let centerCG: CGPoint
    public let createdAtSec: Double
    public let durationSec: Double
    public let isRightClick: Bool

    public func progress(at nowSec: Double) -> CGFloat {
        let elapsed = nowSec - createdAtSec
        guard durationSec > 0 else { return 1 }
        return CGFloat(min(1.0, max(0.0, elapsed / durationSec)))
    }

    public func isExpired(at nowSec: Double) -> Bool {
        (nowSec - createdAtSec) >= durationSec
    }
}

/// Original stroke resampling, tangent smoothing, velocity/pressure modulation, and lift-off tapering.
public enum InkPenPhysics {
    /// Generates a hand-drawn-feeling ellipse path around a bounding rect (with subtle organic closure overshoot).
    public static func ellipseControlPoints(in rect: CGRect, segments: Int = 44) -> [CGPoint] {
        guard rect.width > 1e-4, rect.height > 1e-4 else { return [rect.origin] }
        let cx = rect.midX
        let cy = rect.midY
        let rx = rect.width * 0.5
        let ry = rect.height * 0.5
        // Start near upper-left (~215 deg) and sweep slightly past 360 deg like a natural hand circle.
        let startAngle = -CGFloat.pi * 0.78
        let totalSweep = CGFloat.pi * 2.08
        var pts: [CGPoint] = []
        pts.reserveCapacity(segments + 1)
        for i in 0...segments {
            let t = CGFloat(i) / CGFloat(segments)
            let theta = startAngle + totalSweep * t
            // Subtle organic radius breathing (~2%) so circles feel human, never robotic CAD
            let wobble = 1.0 + 0.022 * sin(theta * 2.0 + 0.6) + 0.012 * cos(theta * 3.0)
            let x = cx + cos(theta) * rx * wobble
            let y = cy + sin(theta) * ry * wobble
            pts.append(CGPoint(x: x, y: y))
        }
        return pts
    }

    /// Generates a rounded-rectangle outline path for `.box` / `.rect` annotations.
    public static func rectControlPoints(in rect: CGRect) -> [CGPoint] {
        guard rect.width > 1e-4, rect.height > 1e-4 else { return [rect.origin] }
        return [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.minY)
        ]
    }

    /// Resamples a polyline at uniform arc-length spacing (default 4 pt) so rendering is independent
    /// of display refresh rate and model point density.
    public static func resampleByDistance(_ points: [CGPoint], step: CGFloat = 4.0) -> [CGPoint] {
        guard points.count >= 2, step > 0.25 else { return points }
        var out: [CGPoint] = [points[0]]
        var carry: CGFloat = 0

        for i in 1..<points.count {
            let a = points[i - 1]
            let b = points[i]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let segLen = hypot(dx, dy)
            guard segLen > 0.001 else { continue }

            var d = step - carry
            while d <= segLen {
                let t = d / segLen
                out.append(CGPoint(x: a.x + dx * t, y: a.y + dy * t))
                d += step
            }
            carry = segLen - (d - step)
        }

        if let last = points.last, let outLast = out.last, hypot(last.x - outLast.x, last.y - outLast.y) > 0.5 {
            out.append(last)
        }
        return out
    }

    /// Smooths tangents via weighted Laplacian / exponential blend while preserving endpoints.
    public static func smoothPoints(_ points: [CGPoint], smoothing: CGFloat) -> [CGPoint] {
        guard points.count >= 3, smoothing > 0.01 else { return points }
        let alpha = min(0.65, max(0.0, smoothing))
        var smoothed = points
        for _ in 0..<2 {
            var next = smoothed
            for i in 1..<(smoothed.count - 1) {
                let prev = smoothed[i - 1]
                let curr = smoothed[i]
                let nxt = smoothed[i + 1]
                let avgX = (prev.x + nxt.x) * 0.5
                let avgY = (prev.y + nxt.y) * 0.5
                next[i] = CGPoint(
                    x: curr.x * (1 - alpha) + avgX * alpha,
                    y: curr.y * (1 - alpha) + avgY * alpha
                )
            }
            smoothed = next
        }
        return smoothed
    }

    /// Builds velocity/pressure-modulated ink ribbon samples with smooth lead-in and lift-off taper.
    public static func buildRibbonSamples(
        from resampled: [CGPoint],
        baseWidth: CGFloat,
        baseOpacity: CGFloat,
        liftOff: Bool
    ) -> [InkRibbonSample] {
        guard !resampled.isEmpty else { return [] }
        let count = resampled.count
        var samples: [InkRibbonSample] = []
        samples.reserveCapacity(count)

        var totalDist: CGFloat = 0
        for i in 0..<count {
            let pt = resampled[i]
            let prev = i > 0 ? resampled[i - 1] : pt
            let next = i + 1 < count ? resampled[i + 1] : pt
            let stepDist = hypot(pt.x - prev.x, pt.y - prev.y)
            totalDist += stepDist

            // Approximate local curvature to slow down & deepen ink slightly at tight corners
            let v1 = CGPoint(x: pt.x - prev.x, y: pt.y - prev.y)
            let v2 = CGPoint(x: next.x - pt.x, y: next.y - pt.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            var curvatureBoost: CGFloat = 0
            if len1 > 0.01, len2 > 0.01 {
                let cosTheta = max(-1, min(1, (v1.x * v2.x + v1.y * v2.y) / (len1 * len2)))
                curvatureBoost = (1.0 - cosTheta) * 0.18
            }

            let progress = count > 1 ? CGFloat(i) / CGFloat(count - 1) : 1.0
            // Soft entry over first 8%
            let entryTaper = min(1.0, progress / 0.08)
            // Natural lift-off taper over final 16% once stroke lifts off
            let exitTaper: CGFloat = liftOff
                ? min(1.0, max(0.18, (1.0 - progress) / 0.16))
                : 1.0

            let pressure = max(0.22, min(1.18, (0.88 + curvatureBoost) * (0.45 + 0.55 * entryTaper) * exitTaper))
            let width = max(1.1, baseWidth * pressure)
            let opacity = baseOpacity * (liftOff ? (0.45 + 0.55 * exitTaper) : 1.0)

            samples.append(
                InkRibbonSample(
                    point: pt,
                    width: width,
                    opacity: opacity,
                    pressure: pressure,
                    distanceTravelled: totalDist
                )
            )
        }
        return samples
    }
}

// MARK: - Cursor Motion Engine (Logarithmic 600pt Calibration)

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

// MARK: - Overlay Stage State Engine (Independent of Inference)

/// A pause before a consequential action: a pill on the target ("Tab to post") with a countdown
/// ring. Pressing Tab approves; Stop or Esc cancels. If the time runs out nothing happens: only an
/// explicit approval lets the action through.
public struct ConfirmPromptState: Equatable, Identifiable, Sendable {
    public enum Outcome: Equatable, Sendable { case waiting, approved, elapsed, cancelled }

    public let id: String
    public let anchorCG: CGPoint
    public let text: String
    public let createdAtSec: Double
    public let durationSec: Double
    public var outcome: Outcome
    public var resolvedAtSec: Double?
    /// Optional target button rect in CG desktop coordinates for the recessed pressed-well frame.
    public var targetRectCG: CGRect? = nil
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    /// 0 at presentation, 1 at the deadline.
    public func progress(at now: Double) -> Double {
        guard durationSec > 0 else { return 1 }
        let end = resolvedAtSec ?? now
        return min(1, max(0, (end - createdAtSec) / durationSec))
    }

    /// The action may proceed only after an explicit approval.
    public var allowsAction: Bool { outcome == .approved }
}

public struct OverlayRenderSnapshot: Equatable, Sendable {
    public let cursor: CursorState
    public let ripples: [ClickRipple]
    public let strokes: [RenderedInkStroke]
    public let labels: [CalloutLabelState]
    public let timestampSec: Double
    public var confirms: [ConfirmPromptState] = []
    public var frosts: [FrostSpotlightState] = []
    public var helpers: [HelperCursorState] = []
}

/// Manages local ink playback, label reveal clocks, frost spotlights, helper shards, and pointer motion.
public final class OverlayStageEngine: @unchecked Sendable {
    public static let labelPenLandingSec: Double = 0.25
    public static let labelCharactersPerSec: Double = 60

    private struct HelperRecord {
        let id: String
        var name: String
        var color: AgentColor
        var phase: HelperPhase
        let engine: CursorMotionEngine
        let spawnedAtSec: Double
        var phaseChangedAtSec: Double
        var orbOriginCG: CGPoint?
        var returningToOrb: Bool = false
        var returnStartedAtSec: Double? = nil
    }

    private let lock = NSLock()
    public let cursorEngine: CursorMotionEngine

    private var strokes: [RenderedInkStroke] = []
    private var labels: [CalloutLabelState] = []
    private var confirms: [ConfirmPromptState] = []
    private var frosts: [FrostSpotlightState] = []
    private var helperRecords: [HelperRecord] = []
    /// Display bounds in global CG points, provided by the overlay, so moved labels stay on their display.
    public var displayBoundsCG: [CGRect] {
        get { lock.withLock { displays } }
        set {
            lock.withLock {
                displays = newValue
                for h in helperRecords { h.engine.setDisplays(newValue) }
            }
            cursorEngine.setDisplays(newValue)
        }
    }
    private var displays: [CGRect] = []

    /// Approximate on-screen size of a label pill (matches the renderer's padding and wrap width).
    public static func estimatedLabelSize(_ text: String, fontSize: CGFloat) -> CGSize {
        let lineWidth = min(420, CGFloat(text.count) * fontSize * 0.56)
        let lines = max(1, ceil(CGFloat(text.count) * fontSize * 0.56 / 420))
        return CGSize(width: lineWidth + fontSize * 1.9, height: lines * (fontSize * 1.32).rounded() + fontSize * 0.6)
    }

    /// Centre-anchored rect of a label.
    static func labelRect(anchor: CGPoint, size: CGSize) -> CGRect {
        CGRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2, width: size.width, height: size.height)
    }

    /// Where a new label goes: its own spot if free, else the nearest free spot just below, above,
    /// right or left (then a little further), on the same display and on screen.
    public static func freeAnchor(for anchor: CGPoint, size: CGSize, avoiding taken: [CGRect], displays: [CGRect]) -> CGPoint {
        let gap: CGFloat = 8
        let home = displays.first { $0.contains(anchor) }
        func fits(_ a: CGPoint) -> Bool {
            let r = labelRect(anchor: a, size: size)
            if let home, !home.contains(r) { return false }
            return !taken.contains { $0.insetBy(dx: -gap / 2, dy: -gap / 2).intersects(r) }
        }
        if fits(anchor) { return anchor }
        let dy = size.height + gap, dx = size.width / 2 + gap
        for step in 1...4 {
            let k = CGFloat(step)
            for c in [CGPoint(x: anchor.x, y: anchor.y + dy * k), CGPoint(x: anchor.x, y: anchor.y - dy * k),
                      CGPoint(x: anchor.x + dx * k, y: anchor.y), CGPoint(x: anchor.x - dx * k, y: anchor.y)] where fits(c) {
                return c
            }
        }
        return anchor
    }

    /// Rects of visible labels and platters (caller holds the lock).
    private func occupiedLabelRects() -> [CGRect] {
        labels.filter { !$0.isCancelled }.map { label in
            label.platterRect ?? Self.labelRect(anchor: label.anchorCG,
                                                size: Self.estimatedLabelSize(label.fullText, fontSize: label.fontSize))
        }
    }

    private func insidePlatter(_ point: CGPoint) -> Bool {
        labels.contains { !$0.isCancelled && ($0.platterRect?.contains(point) ?? false) }
    }
    /// How long a resolved prompt lingers to show its outcome before it is removed.
    public static let confirmLingerSec: Double = 0.6

    /// Present a confirmation on a target. Replaces any prompt with the same id.
    public func presentConfirm(id: String, anchorCG: CGPoint, text: String, durationMS: Int,
                               targetRectCG: CGRect? = nil, ownerID: String? = nil,
                               accentColor: AgentColor = .cobalt,
                               nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        confirms.removeAll { $0.id == id }
        confirms.append(ConfirmPromptState(id: id, anchorCG: anchorCG, text: text, createdAtSec: nowSec,
                                           durationSec: max(0.2, Double(durationMS) / 1000), outcome: .waiting,
                                           resolvedAtSec: nil, targetRectCG: targetRectCG,
                                           ownerID: ownerID, accentColor: accentColor))
    }

    /// Approve (click or Tab) or cancel (Stop, Esc) a waiting prompt. Returns the outcome, or nil if none waits.
    @discardableResult
    public func resolveConfirm(id: String? = nil, approved: Bool, nowSec: Double = LiveClock.monotonicSeconds()) -> ConfirmPromptState.Outcome? {
        lock.lock(); defer { lock.unlock() }
        guard let i = confirms.lastIndex(where: { $0.outcome == .waiting && (id == nil || $0.id == id) }) else { return nil }
        confirms[i].outcome = approved ? .approved : .cancelled
        confirms[i].resolvedAtSec = nowSec
        return confirms[i].outcome
    }

    /// Stop or clearing never leaves a prompt that could continue on its own. Caller holds the lock.
    private func cancelWaitingConfirms(nowSec: Double = LiveClock.monotonicSeconds()) {
        for i in confirms.indices where confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
        }
    }

    /// The current state of a prompt, for the controller to gate its action on.
    public func confirmState(id: String) -> ConfirmPromptState? {
        lock.lock(); defer { lock.unlock() }
        return confirms.first { $0.id == id }
    }
    private var lastTickSec: Double = LiveClock.monotonicSeconds()

    public init(cursorEngine: CursorMotionEngine = CursorMotionEngine()) {
        self.cursorEngine = cursorEngine
    }

    public func upsertStroke(
        id: String,
        kind: InkPrimitiveKind,
        pointsCG: [CGPoint],
        style: InkStyle,
        isFinalized: Bool,
        fillHex: String? = nil,
        highlighter: Bool = false,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock()
        defer { lock.unlock() }

        let expanded: [CGPoint]
        switch kind {
        case .circle where pointsCG.count == 2:
            let rect = CGRect(
                x: min(pointsCG[0].x, pointsCG[1].x),
                y: min(pointsCG[0].y, pointsCG[1].y),
                width: abs(pointsCG[1].x - pointsCG[0].x),
                height: abs(pointsCG[1].y - pointsCG[0].y)
            )
            expanded = InkPenPhysics.ellipseControlPoints(in: rect)
        case .rect where pointsCG.count == 2, .box where pointsCG.count == 2:
            let rect = CGRect(
                x: min(pointsCG[0].x, pointsCG[1].x),
                y: min(pointsCG[0].y, pointsCG[1].y),
                width: abs(pointsCG[1].x - pointsCG[0].x),
                height: abs(pointsCG[1].y - pointsCG[0].y)
            )
            expanded = InkPenPhysics.rectControlPoints(in: rect)
        default:
            expanded = pointsCG
        }

        let resampled = InkPenPhysics.resampleByDistance(expanded, step: 4.0)
        let smoothed = InkPenPhysics.smoothPoints(resampled, smoothing: style.smoothing)
        let samples = InkPenPhysics.buildRibbonSamples(
            from: smoothed,
            baseWidth: style.strokeWidth,
            baseOpacity: style.opacity,
            liftOff: isFinalized
        )

        if let idx = strokes.firstIndex(where: { $0.id == id }) {
            let prevRevealed = strokes[idx].revealedCount
            if strokes[idx].rawControlPoints != pointsCG || strokes[idx].kind != kind {
                strokes[idx].erasedSamples.removeAll()
            }
            strokes[idx].kind = kind
            strokes[idx].style = style
            strokes[idx].rawControlPoints = pointsCG
            strokes[idx].resampledPoints = smoothed
            strokes[idx].samples = samples
            strokes[idx].isFinalized = isFinalized
            strokes[idx].fillHex = fillHex
            strokes[idx].highlighter = highlighter
            if strokes[idx].samples.count != samples.count { strokes[idx].erasedSamples = [] }
            if reduceMotion {
                strokes[idx].revealedCount = samples.count
            } else {
                strokes[idx].revealedCount = min(samples.count, max(prevRevealed, 1))
            }
            if isFinalized && strokes[idx].completedAtSec == nil {
                strokes[idx].completedAtSec = nowSec
            }
        } else {
            let initialReveal = reduceMotion ? samples.count : min(samples.count, 2)
            strokes.append(
                RenderedInkStroke(
                    id: id,
                    kind: kind,
                    style: style,
                    rawControlPoints: pointsCG,
                    resampledPoints: smoothed,
                    samples: samples,
                    revealedCount: initialReveal,
                    isFinalized: isFinalized,
                    isCancelled: false,
                    cancelFade: 1.0,
                    createdAtSec: nowSec,
                    completedAtSec: isFinalized ? nowSec : nil,
                    fillHex: fillHex,
                    highlighter: highlighter,
                    ownerID: ownerID,
                    accentColor: accentColor
                )
            )
        }
    }

    // MARK: - Frost Spotlights

    public func upsertFrost(
        id: String,
        targetRectCG: CGRect,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock(); defer { lock.unlock() }
        let normalized = targetRectCG.standardized
        guard normalized.width >= 4, normalized.height >= 4 else { return }
        if let idx = frosts.firstIndex(where: { $0.id == id }) {
            frosts[idx].targetRectCG = normalized
            frosts[idx].isCancelled = false
            frosts[idx].cancelFade = 1.0
            frosts[idx].accentColor = accentColor
        } else {
            frosts.append(FrostSpotlightState(
                id: id,
                targetRectCG: normalized,
                createdAtSec: nowSec,
                isCancelled: false,
                cancelFade: 1.0,
                ownerID: ownerID,
                accentColor: accentColor
            ))
        }
    }

    public func dismissFrost(id: String) {
        lock.lock(); defer { lock.unlock() }
        for i in frosts.indices where frosts[i].id == id { frosts[i].isCancelled = true }
    }

    // MARK: - Helper Shard Cursors

    public func registerHelper(
        id: String,
        name: String,
        color: AgentColor,
        orbOriginCG: CGPoint?,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock(); defer { lock.unlock() }
        helperRecords.removeAll { $0.id == id }
        let start = orbOriginCG ?? displays.first.map { CGPoint(x: $0.midX, y: $0.maxY - 96) } ?? CGPoint(x: 640, y: 640)
        let engine = CursorMotionEngine(initialPositionCG: start)
        engine.setDisplays(displays)
        engine.snapToDrawingPoint(start)
        helperRecords.append(HelperRecord(
            id: id,
            name: name,
            color: color,
            phase: .spawning,
            engine: engine,
            spawnedAtSec: nowSec,
            phaseChangedAtSec: nowSec,
            orbOriginCG: orbOriginCG
        ))
    }

    public func setHelperPhase(id: String, phase: HelperPhase, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        guard let idx = helperRecords.firstIndex(where: { $0.id == id }) else { return }
        if helperRecords[idx].phase != phase {
            helperRecords[idx].phase = phase
            helperRecords[idx].phaseChangedAtSec = nowSec
        }
    }

    public func moveHelperCursor(
        id: String,
        to targetCG: CGPoint,
        preset: CursorSpeedPreset = .balanced,
        reduceMotion: Bool = false
    ) {
        let engine: CursorMotionEngine? = lock.withLock { helperRecords.first(where: { $0.id == id })?.engine }
        _ = engine?.moveTo(targetCG, preset: preset, reduceMotion: reduceMotion)
    }

    public func emitHelperClickRipple(id: String, at pointCG: CGPoint, isRightClick: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        let engine: CursorMotionEngine? = lock.withLock { helperRecords.first(where: { $0.id == id })?.engine }
        engine?.emitClickRipple(at: pointCG, isRightClick: isRightClick, nowSec: nowSec)
    }

    public func emitHelperGesture(id: String, kind: CursorGesture.Kind, durationSec: Double, nowSec: Double = LiveClock.monotonicSeconds()) {
        let engine: CursorMotionEngine? = lock.withLock { helperRecords.first(where: { $0.id == id })?.engine }
        engine?.emitGesture(kind, durationSec: durationSec, nowSec: nowSec)
    }

    public func retireHelper(id: String, toOrbCG: CGPoint? = nil, reduceMotion: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        let target: (CursorMotionEngine, CGPoint?)? = lock.withLock {
            guard let idx = helperRecords.firstIndex(where: { $0.id == id }) else { return nil }
            helperRecords[idx].returningToOrb = true
            helperRecords[idx].returnStartedAtSec = nowSec
            helperRecords[idx].phase = .stopping
            helperRecords[idx].phaseChangedAtSec = nowSec
            let dest = toOrbCG ?? helperRecords[idx].orbOriginCG
            return (helperRecords[idx].engine, dest)
        }
        if let (engine, dest) = target, let dest {
            _ = engine.moveTo(dest, preset: .fast, reduceMotion: reduceMotion)
        }
    }

    public func removeHelper(id: String) {
        lock.lock(); defer { lock.unlock() }
        helperRecords.removeAll { $0.id == id }
    }

    /// Cancels every visual owned by one helper (its strokes, labels, frosts, waiting confirms, and cursor).
    public func cancelOwner(_ ownerID: String, toOrbCG: CGPoint? = nil, reduceMotion: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock()
        for i in strokes.indices where strokes[i].ownerID == ownerID { strokes[i].isCancelled = true }
        for i in labels.indices where labels[i].ownerID == ownerID { labels[i].isCancelled = true }
        for i in frosts.indices where frosts[i].ownerID == ownerID { frosts[i].isCancelled = true }
        for i in confirms.indices where confirms[i].ownerID == ownerID && confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
        }
        lock.unlock()
        retireHelper(id: ownerID, toOrbCG: toOrbCG, reduceMotion: reduceMotion, nowSec: nowSec)
    }

    /// Eraser: removes ink under a path (`radius` around each point) and fades labels anchored there.
    /// Returns how many strokes or labels it touched.
    @discardableResult
    public func erase(alongCG path: [CGPoint], radius: CGFloat) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !path.isEmpty, radius > 0 else { return 0 }
        // Model paths often contain just the endpoints of a long swipe.
        func hit(_ p: CGPoint) -> Bool {
            var a = path[0]
            if hypot(p.x - a.x, p.y - a.y) <= radius { return true }
            for b in path.dropFirst() {
                let dx = b.x - a.x, dy = b.y - a.y
                let lengthSquared = dx * dx + dy * dy
                guard lengthSquared > 0 else { continue }
                let projection = ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared
                let t = min(1, max(0, projection))
                if hypot(p.x - a.x - t * dx, p.y - a.y - t * dy) <= radius { return true }
                a = b
            }
            return false
        }
        var touched = 0
        for i in strokes.indices {
            var removed = false
            for (j, sample) in strokes[i].samples.enumerated() where !strokes[i].erasedSamples.contains(j) && hit(sample.point) {
                strokes[i].erasedSamples.insert(j)
                removed = true
            }
            if removed { touched += 1 }
            if strokes[i].erasedSamples.count >= strokes[i].samples.count { strokes[i].isCancelled = true }
        }
        for i in labels.indices where !labels[i].isCancelled && hit(labels[i].anchorCG) {
            labels[i].isCancelled = true
            touched += 1
        }
        return touched
    }

    public func upsertLabel(
        id: String,
        anchorCG: CGPoint,
        text: String,
        colorHex: String = "#FFFFFF",
        fontSize: CGFloat = 15,
        emphasized: Bool = false,
        platterRect: CGRect? = nil,
        platterTintHex: String? = nil,
        fontName: String? = nil,
        platterCornerRadius: CGFloat? = nil,
        style: LabelStyle? = nil,
        moveTo: CGPoint? = nil,
        tetherAnchorCG: CGPoint? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock()
        defer { lock.unlock() }
        if let idx = labels.firstIndex(where: { $0.id == id }) {
            let old = labels[idx]
            let newStyle = style ?? old.style
            let newAnchor = moveTo ?? old.anchorCG
            if old.fontSize != fontSize || old.colorHex != colorHex || old.style != newStyle || old.anchorCG != newAnchor {
                labels[idx].restyledAtSec = nowSec
                labels[idx].previousFontSize = old.fontSize
                labels[idx].previousColorHex = old.colorHex
                labels[idx].previousAnchorCG = old.anchorCG
            }
            labels[idx].style = newStyle
            labels[idx].anchorCG = newAnchor
            if moveTo != nil || tetherAnchorCG != nil || newStyle == .plain || platterRect != nil {
                labels[idx].tetherAnchorCG = tetherAnchorCG
            }
            labels[idx].fullText = text
            labels[idx].colorHex = colorHex
            labels[idx].fontSize = fontSize
            labels[idx].emphasized = emphasized
            labels[idx].platterRect = platterRect
            labels[idx].platterTintHex = platterTintHex
            labels[idx].fontName = fontName
            labels[idx].platterCornerRadius = platterCornerRadius
            if reduceMotion {
                labels[idx].revealedCharacters = text.count
                labels[idx].writtenInstantly = true
            }
        } else {
            // Unasked overlap: a new label moves to the nearest free spot. Labels placed inside a
            // panel (deliberate stacking) and platters keep the position they were given.
            let placedAnchor = platterRect != nil || insidePlatter(anchorCG)
                ? anchorCG
                : Self.freeAnchor(for: anchorCG, size: Self.estimatedLabelSize(text, fontSize: fontSize),
                                  avoiding: occupiedLabelRects(), displays: displays)
            labels.append(
                CalloutLabelState(
                    id: id,
                    anchorCG: placedAnchor,
                    fullText: text,
                    revealedCharacters: reduceMotion ? text.count : 0,
                    createdAtSec: nowSec,
                    opacity: 1.0,
                    isCancelled: false,
                    colorHex: colorHex,
                    fontSize: fontSize,
                    emphasized: emphasized,
                    platterRect: platterRect,
                    platterTintHex: platterTintHex,
                    writtenInstantly: reduceMotion,
                    fontName: fontName,
                    platterCornerRadius: platterCornerRadius,
                    style: style ?? .light,
                    tetherAnchorCG: tetherAnchorCG,
                    ownerID: ownerID,
                    accentColor: accentColor
                )
            )
        }
    }

    public func label(id: String) -> CalloutLabelState? {
        lock.lock()
        defer { lock.unlock() }
        return labels.first { $0.id == id && !$0.isCancelled }
    }

    /// Moves an existing label directly to `anchorCG` (used when the user drags a label on screen).
    public func moveLabel(id: String, toCG anchorCG: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = labels.firstIndex(where: { $0.id == id && !$0.isCancelled }) else { return }
        labels[idx].anchorCG = anchorCG
        labels[idx].previousAnchorCG = nil
    }

    /// The person closed a label with its ×: it fades out like any cancelled label.
    public func dismissLabel(id: String) {
        lock.lock()
        defer { lock.unlock() }
        for i in labels.indices where labels[i].id == id { labels[i].isCancelled = true }
    }

    /// Immediately halts active strokes and marks them cancelled (zero additional points are drawn).
    public func cancelActiveInProgress(immediateRemove: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        cursorEngine.haltImmediately()
        cancelWaitingConfirms()
        if immediateRemove {
            strokes.removeAll { !$0.isFinalized || $0.revealedCount < $0.samples.count }
            labels.removeAll()
        } else {
            for i in strokes.indices where !strokes[i].isFinalized || strokes[i].revealedCount < strokes[i].samples.count {
                strokes[i].isCancelled = true
                // Truncate sample buffer at current revealedCount so not a single extra dot renders!
                let cut = min(strokes[i].revealedCount, strokes[i].samples.count)
                strokes[i].samples = Array(strokes[i].samples.prefix(cut))
                strokes[i].isFinalized = true
            }
            // Finished labels stay; only text still being written is cancelled.
            for i in labels.indices where labels[i].revealedCharacters < labels[i].fullText.count {
                labels[i].isCancelled = true
            }
        }
    }

    /// One line per visible drawing, for the agent: engine id, shape, text and center in desktop points.
    public func annotationSummaries() -> [(id: String, kind: String, text: String?, centerCG: CGPoint)] {
        lock.lock()
        defer { lock.unlock() }
        let center = { (pts: [CGPoint]) -> CGPoint in
            guard !pts.isEmpty else { return .zero }
            return CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
        }
        let ink = strokes.filter { !$0.isCancelled }.map { ($0.id, $0.kind.rawValue, String?.none, center($0.rawControlPoints)) }
        let text = labels.filter { !$0.isCancelled }.map { ($0.id, $0.platterRect == nil ? "label" : "panel", Optional($0.fullText), $0.anchorCG) }
        let spots = frosts.filter { !$0.isCancelled }.map { ($0.id, "frost", String?.none, CGPoint(x: $0.targetRectCG.midX, y: $0.targetRectCG.midY)) }
        return ink + text + spots
    }

    /// Removes the drawings whose id or center matches; everything else stays.
    @discardableResult
    public func removeAnnotations(where match: (_ id: String, _ centerCG: CGPoint) -> Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let before = strokes.count + labels.count + frosts.count
        strokes.removeAll { stroke in
            let pts = stroke.rawControlPoints
            let c = pts.isEmpty ? CGPoint.zero : CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
            return match(stroke.id, c)
        }
        labels.removeAll { match($0.id, $0.anchorCG) }
        frosts.removeAll { match($0.id, CGPoint(x: $0.targetRectCG.midX, y: $0.targetRectCG.midY)) }
        return before - strokes.count - labels.count - frosts.count
    }

    /// Smoothly fades out annotations whose center sits inside `displayRectCG` (used when the user
    /// slides over to another monitor and settles there). In-flight strokes/labels stay intact.
    @discardableResult
    public func fadeAnnotations(in displayRectCG: CGRect, keepingInFlight: Bool = true) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var faded = 0
        for i in strokes.indices where !strokes[i].isCancelled {
            if keepingInFlight && (!strokes[i].isFinalized || strokes[i].revealedCount < strokes[i].samples.count) {
                continue
            }
            let pts = strokes[i].rawControlPoints
            let center: CGPoint = pts.isEmpty
                ? (strokes[i].samples.first?.point ?? .zero)
                : CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count),
                          y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
            if displayRectCG.contains(center) {
                strokes[i].isCancelled = true
                faded += 1
            }
        }
        for i in labels.indices where !labels[i].isCancelled {
            if keepingInFlight && labels[i].revealedCharacters < labels[i].fullText.count {
                continue
            }
            if displayRectCG.contains(labels[i].anchorCG) {
                labels[i].isCancelled = true
                faded += 1
            }
        }
        for i in frosts.indices where !frosts[i].isCancelled {
            let center = CGPoint(x: frosts[i].targetRectCG.midX, y: frosts[i].targetRectCG.midY)
            if displayRectCG.contains(center) {
                frosts[i].isCancelled = true
                faded += 1
            }
        }
        return faded
    }

    /// Fades out finished one-off answer labels and frost spotlights from a completed previous turn
    /// when the user starts a brand-new turn, while keeping explicitly named (`named-…`) drawings/panels.
    @discardableResult
    public func fadeTransientPastTurnMarks() -> Int {
        lock.lock()
        defer { lock.unlock() }
        var faded = 0
        for i in labels.indices where !labels[i].isCancelled {
            guard labels[i].platterRect == nil,
                  !labels[i].id.hasPrefix("named-"),
                  labels[i].revealedCharacters >= labels[i].fullText.count else { continue }
            labels[i].isCancelled = true
            faded += 1
        }
        for i in frosts.indices where !frosts[i].isCancelled && !frosts[i].id.hasPrefix("named-") {
            frosts[i].isCancelled = true
            faded += 1
        }
        return faded
    }

    public func clearAllAnnotations() {
        lock.lock()
        defer { lock.unlock() }
        strokes.removeAll()
        labels.removeAll()
        frosts.removeAll()
        cancelWaitingConfirms()
        cursorEngine.haltImmediately()
    }

    /// Advances ink playback, label reveal clocks, cancel dissolves, and cursor interpolation.
    public func tick(
        nowSec: Double = LiveClock.monotonicSeconds(),
        reduceMotion: Bool = false
    ) -> OverlayRenderSnapshot {
        lock.lock()
        let dt = max(1.0 / 240.0, min(0.1, nowSec - lastTickSec))
        lastTickSec = nowSec

        var drawingTipCG: CGPoint?
        for i in strokes.indices {
            if strokes[i].isCancelled {
                strokes[i].cancelFade = max(0, strokes[i].cancelFade - CGFloat(dt * 8.5))
                continue
            }
            if strokes[i].revealedCount < strokes[i].samples.count {
                if reduceMotion {
                    strokes[i].revealedCount = strokes[i].samples.count
                } else {
                    // ~140 samples/sec (~560 pt/sec) scaled by rasterSpeedMultiplier
                    let rate = 145.0 * Double(max(0.3, strokes[i].style.speedMultiplier))
                    strokes[i].revealCarry += rate * dt
                    let advance = Int(strokes[i].revealCarry)
                    strokes[i].revealCarry -= Double(advance)
                    strokes[i].revealedCount = min(strokes[i].samples.count, strokes[i].revealedCount + advance)
                }
                if strokes[i].revealedCount > 0 {
                    drawingTipCG = strokes[i].samples[strokes[i].revealedCount - 1].point
                }
            }
        }
        strokes.removeAll { $0.isCancelled && $0.cancelFade <= 0.02 }

        for i in labels.indices {
            if labels[i].isCancelled {
                labels[i].opacity = max(0, labels[i].opacity - CGFloat(dt * 9.0))
            } else if labels[i].revealedCharacters < labels[i].fullText.count {
                if reduceMotion {
                    labels[i].revealedCharacters = labels[i].fullText.count
                    labels[i].writtenInstantly = true
                } else {
                    // The pen lands for a beat, then writes ~60 characters per second, independent of frame rate.
                    let writing = nowSec - labels[i].createdAtSec - Self.labelPenLandingSec
                    let written = Int(max(0, writing) * Self.labelCharactersPerSec)
                    labels[i].revealedCharacters = min(labels[i].fullText.count, max(labels[i].revealedCharacters, written))
                }
            }
        }
        labels.removeAll { $0.isCancelled && $0.opacity <= 0.02 }

        for i in confirms.indices where confirms[i].outcome == .waiting
            && nowSec >= confirms[i].createdAtSec + confirms[i].durationSec {
            confirms[i].outcome = .elapsed
            confirms[i].resolvedAtSec = confirms[i].createdAtSec + confirms[i].durationSec
        }
        confirms.removeAll { ($0.resolvedAtSec.map { nowSec - $0 > Self.confirmLingerSec }) ?? false }

        for i in frosts.indices where frosts[i].isCancelled {
            frosts[i].cancelFade = max(0, frosts[i].cancelFade - CGFloat(dt * 4.5))
        }
        frosts.removeAll { $0.isCancelled && $0.cancelFade <= 0.02 }

        helperRecords.removeAll { rec in
            rec.returningToOrb && (rec.returnStartedAtSec.map { nowSec - $0 > 0.35 } ?? true)
        }

        let strokesCopy = strokes
        let labelsCopy = labels
        let confirmsCopy = confirms
        let frostsCopy = frosts
        let helpersCopy = helperRecords
        lock.unlock()

        if let tip = drawingTipCG {
            cursorEngine.snapToDrawingPoint(tip)
        }
        let cursorTick = cursorEngine.tick(nowSec: nowSec)
        let helperStates = helpersCopy.map { rec -> HelperCursorState in
            let tick = rec.engine.tick(nowSec: nowSec)
            return HelperCursorState(
                id: rec.id,
                name: rec.name,
                color: rec.color,
                phase: rec.phase,
                cursor: tick.cursor,
                ripples: tick.ripples,
                spawnedAtSec: rec.spawnedAtSec,
                phaseChangedAtSec: rec.phaseChangedAtSec,
                orbOriginCG: rec.orbOriginCG,
                returningToOrb: rec.returningToOrb,
                returnStartedAtSec: rec.returnStartedAtSec
            )
        }
        return OverlayRenderSnapshot(
            cursor: cursorTick.cursor,
            ripples: cursorTick.ripples,
            strokes: strokesCopy,
            labels: labelsCopy,
            timestampSec: nowSec,
            confirms: confirmsCopy,
            frosts: frostsCopy,
            helpers: helperStates
        )
    }
}

import CoreGraphics
import Foundation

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

extension CGRect {
    /// The rectangle with corners `a` and `b`, in either order.
    init(spanning a: CGPoint, _ b: CGPoint) {
        self = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
    }
}

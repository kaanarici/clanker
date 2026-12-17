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

/// How a label is drawn: light text with a dark halo, dark text with a light halo, or plain text.
public enum LabelStyle: String, Codable, Sendable, CaseIterable {
    case light, dark, plain
}

public enum LabelWeight: String, Codable, Sendable {
    case regular, medium, semibold, bold, heavy
}

/// What a label looks like, so an edit can animate from the old look to the new one.
public struct LabelLook: Equatable, Sendable {
    public var anchorCG: CGPoint
    public var text: String
    public var colorHex: String?
    public var fillHex: String?
    public var fontSize: CGFloat
    public var weight: LabelWeight
    public var fontName: String?
    public var style: LabelStyle
    public var baseOpacity: CGFloat
    public var cornerRadius: CGFloat?
    public var tetherAnchorCG: CGPoint?
}

public struct CalloutLabelState: Equatable, Identifiable, Sendable {
    public let id: String
    public var anchorCG: CGPoint
    public var fullText: String
    public var revealedCharacters: Int
    public var createdAtSec: Double
    /// 1 while shown; falls to 0 as the label is dismissed.
    public var opacity: CGFloat
    public var isCancelled: Bool
    /// Text colour; nil picks whichever reads best on the pill.
    public var colorHex: String? = nil
    /// Pill (or panel) colour; nil uses the style's own.
    public var fillHex: String? = nil
    public var fontSize: CGFloat = 15
    public var weight: LabelWeight = .regular
    /// The opacity the agent asked for, apart from the dismiss fade.
    public var baseOpacity: CGFloat = 1
    /// Set for panels: a glass panel behind the text, in desktop CG points.
    public var platterRect: CGRect? = nil
    /// Shown whole at once (Reduce Motion).
    public var writtenInstantly: Bool = false
    /// Font family or PostScript name; nil uses the system font.
    public var fontName: String? = nil
    /// Corner radius of the pill or panel; nil means fully rounded (panels up to 22 pt).
    public var cornerRadius: CGFloat? = nil
    public var style: LabelStyle = .light
    /// Set when an edit changes how the label looks or where it sits, with the look before it.
    public var restyledAtSec: Double? = nil
    public var previousLook: LabelLook? = nil
    /// The point the label's connector line runs to; nil draws no line.
    public var tetherAnchorCG: CGPoint? = nil
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    public var visibleText: String {
        guard revealedCharacters > 0 else { return "" }
        if revealedCharacters >= fullText.count { return fullText }
        return String(fullText.prefix(revealedCharacters))
    }

    public var look: LabelLook {
        get {
            LabelLook(anchorCG: anchorCG, text: fullText, colorHex: colorHex, fillHex: fillHex, fontSize: fontSize,
                      weight: weight, fontName: fontName, style: style, baseOpacity: baseOpacity,
                      cornerRadius: cornerRadius, tetherAnchorCG: tetherAnchorCG)
        }
        set {
            anchorCG = newValue.anchorCG; fullText = newValue.text; colorHex = newValue.colorHex; fillHex = newValue.fillHex
            fontSize = newValue.fontSize; weight = newValue.weight; fontName = newValue.fontName; style = newValue.style
            baseOpacity = newValue.baseOpacity; cornerRadius = newValue.cornerRadius; tetherAnchorCG = newValue.tetherAnchorCG
        }
    }
}

/// Colours as the agent writes them: #RGB, #RGBA, #RRGGBB, #RRGGBBAA (with or without #) or a
/// common name, normalised to upper-case "#RRGGBB" or "#RRGGBBAA".
public enum InkColor {
    /// The system palette, so "red" looks like the red used everywhere else on the Mac.
    public static let named: [String: String] = [
        "red": "#FF3B30", "orange": "#FF9500", "yellow": "#FFD60A", "green": "#34C759", "mint": "#00C7BE",
        "teal": "#30B0C7", "cyan": "#32ADE6", "blue": "#007AFF", "indigo": "#5856D6", "purple": "#AF52DE",
        "pink": "#FF2D55", "magenta": "#FF00FF", "brown": "#A2845E", "white": "#FFFFFF", "black": "#000000",
        "gray": "#8E8E93", "grey": "#8E8E93", "clear": "#00000000", "transparent": "#00000000"
    ]

    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hex = named[s] { return hex }
        var digits = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard !digits.isEmpty, digits.allSatisfy(\.isHexDigit) else { return nil }
        if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8 else { return nil }
        return "#" + digits.uppercased()
    }

    /// WCAG relative luminance (alpha ignored); nil for an unreadable colour.
    public static func relativeLuminance(_ hex: String) -> Double? {
        guard let c = rgba(hex) else { return nil }
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    /// WCAG contrast ratio between two colours, 1...21.
    public static func contrast(_ a: String, _ b: String) -> Double {
        let la = relativeLuminance(a) ?? 1, lb = relativeLuminance(b) ?? 1
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Red, green, blue and alpha, each 0...1.
    public static func rgba(_ hex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        guard let n = normalize(hex), let v = UInt64(n.dropFirst(), radix: 16) else { return nil }
        let hasAlpha = n.count == 9
        let rgb = hasAlpha ? v >> 8 : v
        return (Double((rgb >> 16) & 0xFF) / 255, Double((rgb >> 8) & 0xFF) / 255, Double(rgb & 0xFF) / 255,
                hasAlpha ? Double(v & 0xFF) / 255 : 1)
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

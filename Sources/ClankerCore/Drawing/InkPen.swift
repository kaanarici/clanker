import CoreGraphics
import Foundation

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
        // However long the line, no more samples than can be drawn.
        guard let length = zip(points, points.dropFirst()).reduce(0, { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }).within(1e9) else { return [] }
        let step = max(step, length / 20_000)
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

        for i in 0..<count {
            let pt = resampled[i]
            let prev = i > 0 ? resampled[i - 1] : pt
            let next = i + 1 < count ? resampled[i + 1] : pt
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

            samples.append(InkRibbonSample(point: pt, width: width, opacity: opacity))
        }
        return samples
    }
}

public struct InkRibbonSample: Equatable, Sendable {
    public let point: CGPoint
    public let width: CGFloat
    public let opacity: CGFloat
}

extension CGRect {
    /// The rectangle with corners `a` and `b`, in either order.
    init(spanning a: CGPoint, _ b: CGPoint) {
        self = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
    }
}

import AppKit
import ClankerCore
import SwiftUI

// MARK: - Overlay Stage Canvas View (Renders Ink, Click Ripples, Callout Labels, Agent Cursor)

/// Draws the current `OverlayRenderSnapshot` into local top-left view coordinates,
/// mapping CoreGraphics desktop points by subtracting `stageOriginCG`.
public struct OverlayCanvasView: View {
    public let snapshot: OverlayRenderSnapshot
    public let stageOriginCG: CGPoint
    public let showHUD: Bool
    public let telemetry: LiveTelemetrySnapshot?
    public let epoch: UInt64
    public let steeringRevision: UInt64
    public let displayGeneration: UInt64
    /// 1 while the agent is working; fades to 0 after the task ends (see `CursorRetirement`).
    public let cursorOpacity: Double
    /// Leaving and coming home to the orb, the pointer grows a little about its body's centre.
    public let cursorScale: CGFloat
    public let reduceMotion: Bool
    /// The label or drawing whose × shows. It's drawn here, in the same pass as what it closes, so it
    /// moves with it in the same frame.
    public let closeMarkFor: String?
    @Environment(\.colorScheme) private var colorScheme
    @State private var idle = CursorIdle()

    public init(
        snapshot: OverlayRenderSnapshot,
        stageOriginCG: CGPoint = .zero,
        showHUD: Bool = false,
        telemetry: LiveTelemetrySnapshot? = nil,
        epoch: UInt64 = 0,
        steeringRevision: UInt64 = 0,
        displayGeneration: UInt64 = 0,
        cursorOpacity: Double = 1,
        cursorScale: CGFloat = 1,
        reduceMotion: Bool = false,
        closeMarkFor: String? = nil
    ) {
        self.closeMarkFor = closeMarkFor
        self.cursorOpacity = cursorOpacity
        self.cursorScale = reduceMotion ? 1 : cursorScale
        self.reduceMotion = reduceMotion
        self.snapshot = snapshot
        self.stageOriginCG = stageOriginCG
        self.showHUD = showHUD
        self.telemetry = telemetry
        self.epoch = epoch
        self.steeringRevision = steeringRevision
        self.displayGeneration = displayGeneration
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Frost spotlights: real behind-window blur with crystal-clear cutouts over target controls.
            if !snapshot.frosts.isEmpty {
                FrostSpotlightLayer(
                    frosts: snapshot.frosts,
                    stageOriginCG: stageOriginCG,
                    timestampSec: snapshot.timestampSec,
                    reduceMotion: reduceMotion
                )
            }

            // Platters: real glass panels under the ink and text.
            ZStack(alignment: .topLeading) {
                ForEach(snapshot.labels.filter { $0.platterRect != nil }) { label in
                    let r = label.platterRect!
                    let shape = RoundedRectangle(cornerRadius: label.cornerRadius ?? min(22, r.height / 2), style: .continuous)
                    shape
                        .fill(.clear)
                        .frame(width: r.width, height: r.height)
                        .liveGlass(shape, tint: label.fillHex.map { LiveVisualTokens.color(fromHex: $0) })
                        .opacity(Double(label.opacity * label.baseOpacity))
                        .position(x: r.midX - stageOriginCG.x, y: r.midY - stageOriginCG.y)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)

            Canvas { context, size in
                drawStrokes(in: &context)
                drawRipples(in: &context)
                drawPlatterTexts(in: &context)
                let pills = LabelPen.draw(snapshot.labels, now: snapshot.timestampSec, canvas: size,
                                          toLocal: localPoint(fromCG:), context: &context)
                let shown = CGRect(origin: stageOriginCG, size: size)
                let hits = snapshot.strokes.compactMap(LabelHits.hit(for:)).filter { shown.intersects($0.rect) }
                    + pills.map { p in
                        let r = p.rect.offsetBy(dx: stageOriginCG.x, dy: stageOriginCG.y)
                        return LabelHits.Hit(id: p.id, rect: r, isLabel: true, closeAt: CGPoint(x: r.minX + 4, y: r.minY + 4))
                    }
                LabelHits.set(display: stageOriginCG, hits)
                if let id = closeMarkFor, let hit = hits.last(where: { $0.id == id }) {
                    LabelHits.drawCloseMark(at: localPoint(fromCG: hit.closeAt), context: &context)
                }
                ConfirmPill.draw(snapshot.confirms, now: snapshot.timestampSec, canvas: size, dark: colorScheme == .dark,
                                 reduceMotion: reduceMotion, toLocal: localPoint(fromCG:), context: &context)
                let confirmRects = ConfirmPill.occupiedRects(snapshot.confirms, canvas: size, toLocal: localPoint(fromCG:))
                HelperShardsRenderer.draw(snapshot.helpers, now: snapshot.timestampSec, canvas: size,
                                          toLocal: localPoint(fromCG:), avoiding: pills.map(\.rect) + confirmRects,
                                          reduceMotion: reduceMotion, context: &context)
                drawCursor(in: &context)
            }
            .allowsHitTesting(false)

            if showHUD, let telemetry {
                OverlayTelemetryHUD(
                    telemetry: telemetry,
                    epoch: epoch,
                    steeringRevision: steeringRevision,
                    displayGeneration: displayGeneration
                )
                .padding(14)
                .allowsHitTesting(false)
            }
        }
        .background(Color.clear)
    }

    private func localPoint(fromCG cg: CGPoint) -> CGPoint {
        CGPoint(x: cg.x - stageOriginCG.x, y: cg.y - stageOriginCG.y)
    }

    private func drawStrokes(in context: inout GraphicsContext) {
        // Highlighter first so it sits beneath ink and text, then shape fills, then ink.
        for stroke in snapshot.strokes where stroke.highlighter { drawHighlighter(stroke, in: &context) }
        for stroke in snapshot.strokes where !stroke.highlighter { drawFill(stroke, in: &context) }
        for stroke in snapshot.strokes where !stroke.highlighter { drawInk(stroke, in: &context) }
    }

    /// Consecutive visible segments, skipping anything the eraser removed.
    private func segments(_ stroke: RenderedInkStroke) -> [(InkRibbonSample, InkRibbonSample)] {
        let visible = stroke.visibleSamples
        guard visible.count >= 2 else { return [] }
        var out: [(InkRibbonSample, InkRibbonSample)] = []
        for i in (visible.startIndex + 1)..<visible.endIndex
        where !stroke.erasedSamples.contains(i - 1) && !stroke.erasedSamples.contains(i) {
            out.append((visible[i - 1], visible[i]))
        }
        return out
    }

    /// A highlight is one clean marker swipe, not the raw path: the points are fitted to a straight
    /// band (first to last, along their main direction) with softly rounded ends, multiplied so
    /// the text underneath stays dark. Erased parts split the band.
    private func drawHighlighter(_ stroke: RenderedInkStroke, in context: inout GraphicsContext) {
        let pieces = runs(stroke)
        guard !pieces.isEmpty else { return }
        let height = stroke.style.strokeWidth
        var bands = Path()
        for pts in pieces {
            guard let band = Self.highlightBand(pts, height: height) else { continue }
            bands.addPath(band)
        }
        context.drawLayer { marker in
            marker.blendMode = .multiply
            marker.opacity = Double(min(1, max(0, stroke.style.opacity)) * stroke.cancelFade)
            marker.fill(bands, with: .color(LiveVisualTokens.color(fromHex: stroke.style.colorHex)))
        }
    }

    /// A rounded band of `height` along the best-fit line through the points (principal direction),
    /// spanning from the first to the last point along that line.
    static func highlightBand(_ pts: [CGPoint], height: CGFloat) -> Path? {
        guard pts.count >= 2 else { return nil }
        let n = CGFloat(pts.count)
        let mx = pts.reduce(0) { $0 + $1.x } / n, my = pts.reduce(0) { $0 + $1.y } / n
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for p in pts { sxx += (p.x - mx) * (p.x - mx); syy += (p.y - my) * (p.y - my); sxy += (p.x - mx) * (p.y - my) }
        var angle = 0.5 * atan2(2 * sxy, sxx - syy)
        // Keep the swipe's own direction (first point to last).
        if cos(angle) * (pts.last!.x - pts.first!.x) + sin(angle) * (pts.last!.y - pts.first!.y) < 0 { angle += .pi }
        let ux = cos(angle), uy = sin(angle)
        let ts = pts.map { ($0.x - mx) * ux + ($0.y - my) * uy }
        guard let tMin = ts.min(), let tMax = ts.max(), tMax - tMin > 2 else { return nil }
        let rect = CGRect(x: tMin, y: -height / 2, width: tMax - tMin, height: height)
        let transform = CGAffineTransform(translationX: mx, y: my).rotated(by: angle)
        return Path(roundedRect: rect, cornerRadius: min(5, height / 3), style: .continuous).applying(transform)
    }

    /// Closed shapes with a fill colour (or the `fill` shape) get their interior painted once drawn.
    private func drawFill(_ stroke: RenderedInkStroke, in context: inout GraphicsContext) {
        let closed: Set<InkPrimitiveKind> = [.circle, .rect, .box, .fill]
        guard closed.contains(stroke.kind), stroke.fillHex != nil || stroke.kind == .fill,
              stroke.revealedCount >= stroke.samples.count, stroke.samples.count > 2 else { return }
        let shape = Self.smoothClosedPath(stroke.samples.map { localPoint(fromCG: $0.point) })
        let fill = stroke.fillHex.map { LiveVisualTokens.color(fromHex: $0) }
            ?? LiveVisualTokens.color(fromHex: stroke.style.colorHex, opacity: 0.35)
        let age = stroke.completedAtSec.map { snapshot.timestampSec - $0 } ?? 1
        context.drawLayer { layer in
            layer.opacity = Double(stroke.cancelFade) * min(1, max(0, age / 0.18))
            layer.fill(shape, with: .color(fill))
        }
    }

    /// Visible, un-erased runs of points, each drawn as one continuous curve.
    private func runs(_ stroke: RenderedInkStroke) -> [[CGPoint]] {
        var out: [[CGPoint]] = []
        var current: [CGPoint] = []
        let visible = stroke.visibleSamples
        for i in visible.indices {
            if stroke.erasedSamples.contains(i) {
                if current.count > 1 { out.append(current) }
                current = []
            } else {
                current.append(localPoint(fromCG: visible[i].point))
            }
        }
        if current.count > 1 { out.append(current) }
        return out
    }

    /// The same smoothing as a loop: no start or end, so a closed shape has no sharp seam, and its fill
    /// and outline follow exactly the same edge.
    static func smoothClosedPath(_ pts: [CGPoint]) -> Path {
        var p = pts
        if p.count > 2, let f = p.first, let l = p.last, hypot(f.x - l.x, f.y - l.y) < 0.5 { p.removeLast() }
        var path = Path()
        guard p.count > 2 else { path.addLines(p); path.closeSubpath(); return path }
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        path.move(to: mid(p[p.count - 1], p[0]))
        for i in p.indices { path.addQuadCurve(to: mid(p[i], p[(i + 1) % p.count]), control: p[i]) }
        path.closeSubpath()
        return path
    }

    /// A smooth curve through points: quadratic segments between midpoints, so there are no kinks.
    static func smoothPath(_ pts: [CGPoint]) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count == 2 { path.addLine(to: pts[1]); return path }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.addLine(to: pts[pts.count - 1])
        return path
    }

    /// Pen ink: one smooth, solid, constant-width line with round ends, stroked once (no beads, no
    /// texture). Light ink gets a faint shadow so it still reads on a white background.
    private func drawInk(_ stroke: RenderedInkStroke, in context: inout GraphicsContext) {
        let runs = runs(stroke)
        guard !runs.isEmpty else { return }
        let color = LiveVisualTokens.color(fromHex: stroke.style.colorHex)
        let width = stroke.style.strokeWidth
        let dash: [CGFloat] = switch stroke.style.dash {
        case .solid: []
        case .dashed: [width * 3, width * 2.2]
        case .dotted: [0.001, width * 2]
        }
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash)
        var path = Path()
        // A finished closed shape joins back to its start, so its outline has no open corner.
        let closed: Set<InkPrimitiveKind> = [.circle, .rect, .box, .fill]
        let joins = closed.contains(stroke.kind) && stroke.revealedCount >= stroke.samples.count
            && stroke.erasedSamples.isEmpty && runs.count == 1
        for run in runs { path.addPath(joins ? Self.smoothClosedPath(run) : Self.smoothPath(run)) }
        if stroke.kind == .arrow, stroke.revealedCount >= stroke.samples.count,
           !stroke.erasedSamples.contains(stroke.samples.count - 1),
           let barbs = Self.arrowBarbs(stroke.visibleSamples.map { localPoint(fromCG: $0.point) }, width: width) {
            path.addPath(barbs)
        }
        let light = LabelInk.isLight(stroke.style.colorHex)
        context.drawLayer { ink in
            ink.opacity = Double(min(1, max(0, stroke.style.opacity)) * stroke.cancelFade)
            if light { ink.addFilter(.shadow(color: .black.opacity(0.2), radius: 1.5, x: 0, y: 0.5)) }
            ink.stroke(path, with: .color(color), style: style)
        }
    }

    /// Two barbs at the end of `points`, angled back ±42° from the direction of the last stretch.
    static func arrowBarbs(_ points: [CGPoint], width: CGFloat) -> Path? {
        guard let head = points.last else { return nil }
        // Look back a little so a wobbly last sample doesn't skew the head.
        let back = points.reversed().first { hypot($0.x - head.x, $0.y - head.y) > max(8, width * 3) } ?? points.first!
        let dx = head.x - back.x, dy = head.y - back.y
        let len = hypot(dx, dy)
        guard len > 0.5 else { return nil }
        let ux = dx / len, uy = dy / len
        let barb = max(12, width * 4.5)
        var path = Path()
        for angle in [CGFloat.pi * 42 / 180, -CGFloat.pi * 42 / 180] {
            let c = cos(angle), s = sin(angle)
            let bx = -(ux * c - uy * s), by = -(ux * s + uy * c)
            path.move(to: head)
            path.addLine(to: CGPoint(x: head.x + bx * barb, y: head.y + by * barb))
        }
        return path
    }

    private func drawRipples(in context: inout GraphicsContext) {
        for ripple in snapshot.ripples {
            AgentCursorRenderer.drawClickPulse(in: &context, at: localPoint(fromCG: ripple.centerCG),
                                               progress: Double(ripple.progress(at: snapshot.timestampSec)))
        }
    }

    private func drawPlatterTexts(in context: inout GraphicsContext) {
        for label in snapshot.labels where label.platterRect != nil { drawPlatterText(label, in: &context) }
    }

    /// Text on a glass panel stays inside it: wrapped to the panel's width with padding, and
    /// shrunk (down to 11 pt) until it fits the height.
    private func drawPlatterText(_ label: CalloutLabelState, in context: inout GraphicsContext) {
        guard !label.visibleText.isEmpty, let rectCG = label.platterRect else { return }
        let origin = localPoint(fromCG: rectCG.origin)
        let box = CGRect(origin: origin, size: rectCG.size).insetBy(dx: 14, dy: 8)
        guard box.width > 10, box.height > 6 else { return }
        var sized = label
        let ink = label.colorHex.map { LiveVisualTokens.color(fromHex: $0) } ?? .white
        func resolve() -> GraphicsContext.ResolvedText {
            context.resolve(Text(label.visibleText).font(LabelPen.font(sized)).foregroundColor(ink))
        }
        var resolved = resolve()
        var measured = resolved.measure(in: CGSize(width: box.width, height: .greatestFiniteMagnitude))
        while measured.height > box.height, sized.fontSize > 11 {
            sized.fontSize -= 1
            resolved = resolve()
            measured = resolved.measure(in: CGSize(width: box.width, height: .greatestFiniteMagnitude))
        }
        let textRect = CGRect(x: box.midX - measured.width / 2, y: box.midY - min(measured.height, box.height) / 2,
                              width: measured.width, height: min(measured.height, box.height))
        context.drawLayer { layer in
            layer.opacity = Double(label.opacity * label.baseOpacity)
            layer.clip(to: Path(box.insetBy(dx: -4, dy: -2)))
            layer.draw(resolved, in: textRect)
        }
    }

    private func drawCursor(in context: inout GraphicsContext) {
        guard cursorOpacity > 0.001 else { return }
        let localHotspot = localPoint(fromCG: snapshot.cursor.positionCG)
        context.drawLayer { layer in
            layer.opacity = cursorOpacity
            if cursorScale != 1 {
                let off = AgentCursorRenderer.bodyCentreOffset
                layer.translateBy(x: localHotspot.x + off.width, y: localHotspot.y + off.height)
                layer.scaleBy(x: cursorScale, y: cursorScale)
                layer.translateBy(x: -localHotspot.x - off.width, y: -localHotspot.y - off.height)
            }
            var cursor = snapshot.cursor
            if reduceMotion { cursor.stretch = 0 }   // Reduce Motion: no liquid give
            AgentCursorRenderer.draw(in: &layer, at: localHotspot, state: cursor, time: snapshot.timestampSec,
                                     wave: idle.wave(cursor, now: snapshot.timestampSec, reduceMotion: reduceMotion))
        }
    }
}

public struct OverlayTelemetryHUD: View {
    public let telemetry: LiveTelemetrySnapshot
    public let epoch: UInt64
    public let steeringRevision: UInt64
    public let displayGeneration: UInt64

    public var body: some View {
        HStack(spacing: 10) {
            Label(String(format: "%.0f Hz", telemetry.renderFPS), systemImage: "waveform.path.ecg")
            Divider().frame(height: 11).overlay(Color.white.opacity(0.25))
            Text(String(format: "Age %.1fms", telemetry.lastPictureAgeMS))
            Divider().frame(height: 11).overlay(Color.white.opacity(0.25))
            Text(String(format: "Cancel %.2fms", telemetry.lastSteeringCancelMS))
            Divider().frame(height: 11).overlay(Color.white.opacity(0.25))
            Text("E\(epoch) · S\(steeringRevision) · D\(displayGeneration)")
            if telemetry.droppedFrames > 0 {
                Divider().frame(height: 11).overlay(Color.white.opacity(0.25))
                Text("Drop \(telemetry.droppedFrames)")
                    .foregroundColor(.orange)
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .foregroundColor(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule(style: .continuous).fill(.black.opacity(0.45)))
    }
}

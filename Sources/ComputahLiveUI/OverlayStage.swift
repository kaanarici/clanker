import AppKit
import ComputahLiveCore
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
        reduceMotion: Bool = false
    ) {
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
                    RoundedRectangle(cornerRadius: label.platterCornerRadius ?? min(22, r.height / 2), style: .continuous)
                        .fill(.clear)
                        .frame(width: r.width, height: r.height)
                        .liveGlass(
                            RoundedRectangle(cornerRadius: label.platterCornerRadius ?? min(22, r.height / 2), style: .continuous),
                            tint: label.platterTintHex.map { LiveVisualTokens.color(fromHex: $0, opacity: 0.35) }
                        )
                        .opacity(Double(label.opacity))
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
                LabelHits.set(display: stageOriginCG,
                              snapshot.strokes.compactMap(LabelHits.hit(for:)).filter { shown.intersects($0.rect) }
                              + pills.map { p in
                                  let r = p.rect.offsetBy(dx: stageOriginCG.x, dy: stageOriginCG.y)
                                  return LabelHits.Hit(id: p.id, rect: r, isLabel: true, closeAt: CGPoint(x: r.minX + 4, y: r.minY + 4))
                              })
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
        let height = max(18, stroke.style.strokeWidth * 3.5)
        var bands = Path()
        for pts in pieces {
            guard let band = Self.highlightBand(pts, height: height) else { continue }
            bands.addPath(band)
        }
        context.drawLayer { marker in
            marker.blendMode = .multiply
            marker.opacity = 0.55 * Double(stroke.cancelFade)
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
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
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
            ink.opacity = Double(stroke.style.opacity > 0 ? min(1, stroke.style.opacity) : 1) * Double(stroke.cancelFade)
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

    /// Text on a glass platter stays inside it: wrapped to the platter's width with padding, and
    /// shrunk (down to 11 pt) until it fits the height.
    private func drawPlatterText(_ label: CalloutLabelState, in context: inout GraphicsContext) {
        guard !label.visibleText.isEmpty, let rectCG = label.platterRect else { return }
        let origin = localPoint(fromCG: rectCG.origin)
        let box = CGRect(origin: origin, size: rectCG.size).insetBy(dx: 14, dy: 8)
        guard box.width > 10, box.height > 6 else { return }
        var size = label.fontSize
        var resolved = context.resolve(Text(label.visibleText)
            .font(.system(size: size, weight: label.emphasized ? .semibold : .medium)).foregroundColor(.white))
        var measured = resolved.measure(in: CGSize(width: box.width, height: .greatestFiniteMagnitude))
        while measured.height > box.height, size > 11 {
            size -= 1
            resolved = context.resolve(Text(label.visibleText)
                .font(.system(size: size, weight: label.emphasized ? .semibold : .medium)).foregroundColor(.white))
            measured = resolved.measure(in: CGSize(width: box.width, height: .greatestFiniteMagnitude))
        }
        let textRect = CGRect(x: box.midX - measured.width / 2, y: box.midY - min(measured.height, box.height) / 2,
                              width: measured.width, height: min(measured.height, box.height))
        context.drawLayer { layer in
            layer.opacity = Double(label.opacity)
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
            AgentCursorRenderer.draw(in: &layer, at: localHotspot, state: snapshot.cursor, time: snapshot.timestampSec,
                                     wave: idle.wave(snapshot.cursor, now: snapshot.timestampSec, reduceMotion: reduceMotion))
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

// MARK: - Per-Display Transparent Click-Through Overlay Panel Manager

/// Creates one transparent, click-through, capture-excluded `NSPanel` per active `NSScreen`,
/// keeping drawing independent of model inference and invalidating on display reconfiguration.
@MainActor
public final class OverlayStageManager {
    private let controller: LiveCompanionController
    private var panelsByDisplayID: [CGDirectDisplayID: NSPanel] = [:]
    private var ticker: FrameTicker?
    private var screenObserver: NSObjectProtocol?
    private var recordingObserver: NSObjectProtocol?

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    public func start() {
        controller.orbHomeCG = { CursorHome.shared.orbCenterCG }
        rebuildDisplayPanels()
        observeRecordingVisibility()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.controller.coordinator.registerDisplayReconfiguration()
                self?.rebuildDisplayPanels()
            }
        }

        startFrameTicker()
    }

    /// The render loop runs on the display's own refresh (120 Hz on ProMotion), stepping each frame at
    /// the time it will be shown; everything that moves is computed from time, so it stays smooth.
    private func startFrameTicker() {
        ticker?.stop()
        guard let view = panelsByDisplayID.values.first?.contentView else { return }
        ticker = FrameTicker(view: view) { [weak self] presentAt in
            guard let self else { return }
            self.controller.stepRenderClock(nowSec: LiveClock.monotonicSeconds() + presentAt)
            self.updateLabelHover()
        }
    }

    /// Frames the display wanted but we missed (for checking smoothness during a flight).
    public var missedFrames: Int { ticker?.missed ?? 0 }

    /// Overlays let clicks through except while the pointer is over a finished label or dragging one,
    /// so its × can be clicked or the label dragged. Checked every frame; nothing else on screen is blocked.
    private func updateLabelHover() {
        let hover = LabelHover.shared
        if hover.isDragging {
            for panel in panelsByDisplayID.values where panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            }
            return
        }
        let m = NSEvent.mouseLocation
        let hit = LabelHits.hit(CGPoint(x: m.x, y: controller.primaryDisplayHeight - m.y))
        if hover.hit != hit { hover.hit = hit }
        for panel in panelsByDisplayID.values where panel.ignoresMouseEvents != (hit == nil) {
            panel.ignoresMouseEvents = hit == nil
        }
    }

    /// Current sharing type of each overlay panel (for tests).
    var panelSharingTypes: [NSWindow.SharingType] { panelsByDisplayID.values.map(\.sharingType) }

    /// Apply "Show in Screen Recordings" to every overlay panel right away.
    private func observeRecordingVisibility() {
        guard recordingObserver == nil else { return }
        recordingObserver = NotificationCenter.default.addObserver(
            forName: RecordingVisibility.changed, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for panel in self.panelsByDisplayID.values { panel.sharingType = RecordingVisibility.sharingType }
            }
        }
    }

    public func stop() {
        if let recordingObserver { NotificationCenter.default.removeObserver(recordingObserver) }
        recordingObserver = nil
        ticker?.stop()
        ticker = nil
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        for (_, panel) in panelsByDisplayID {
            panel.orderOut(nil)
        }
        panelsByDisplayID.removeAll()
    }

    public var additionalExcludedWindowNumbers: (() -> Set<CGWindowID>)?

    public func syncExcludedWindows() {
        let extra = additionalExcludedWindowNumbers?() ?? []
        controller.capturePipeline.setExcludedWindowNumbers(overlayWindowNumbers.union(extra))
    }

    public var overlayWindowNumbers: Set<CGWindowID> {
        Set(panelsByDisplayID.values.compactMap { panel in
            panel.windowNumber > 0 ? CGWindowID(panel.windowNumber) : nil
        })
    }

    /// Top-left of a display in global CG coordinates (origin at the primary display's top-left,
    /// y down) from its AppKit frame (origin bottom-left, y up). Works for any arrangement:
    /// displays above, below, left (negative x) and rotated portrait ones.
    nonisolated static func cgOrigin(ofScreenFrame frame: CGRect, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: frame.origin.x, y: primaryHeight - frame.maxY)
    }

    public func rebuildDisplayPanels() {
        for (_, panel) in panelsByDisplayID {
            panel.orderOut(nil)
        }
        panelsByDisplayID.removeAll()

        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 1080
        controller.primaryDisplayHeight = primaryHeight

        for screen in screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let frame = screen.frame
            // Convert AppKit bottom-left screen origin to CG top-left origin (single flip!)
            let cgOrigin = Self.cgOrigin(ofScreenFrame: frame, primaryHeight: primaryHeight)

            let panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.sharingType = RecordingVisibility.sharingType

            let hostView = FirstMouseHostingView(
                rootView: LiveDisplayOverlayHost(
                    controller: controller,
                    frame: controller.frame,
                    stageOriginCG: cgOrigin,
                    isPrimaryDisplay: screen == screens.first
                )
            )
            hostView.frame = CGRect(origin: .zero, size: frame.size)
            // Invisible to accessibility so hit tests at a point reach the app underneath.
            hostView.setAccessibilityElement(false)
            hostView.setAccessibilityChildren([])
            panel.setAccessibilityElement(false)
            panel.contentView = hostView
            panel.orderFrontRegardless()
            panelsByDisplayID[displayID] = panel
        }

        syncExcludedWindows()
        if ticker != nil { startFrameTicker() }   // follow the (new) primary display's refresh
        // Labels that move out of each other's way stay on their own display.
        controller.overlayEngine.displayBoundsCG = screens.map {
            CGRect(origin: Self.cgOrigin(ofScreenFrame: $0.frame, primaryHeight: primaryHeight), size: $0.frame.size)
        }
    }
}

/// When the agent's cursor goes away: once the session has ended (done, Stop or takeover) and any
/// queued pen strokes have finished drawing, it fades out over 0.3 s with no bounce. The next
/// action brings it back. Drawings stay.
enum CursorRetirement {
    static let fadeSec = 0.3

    static func shouldRetire(sessionRunning: Bool, strokes: [RenderedInkStroke]) -> Bool {
        !sessionRunning && !strokes.contains { !$0.isCancelled && $0.revealedCount < $0.samples.count }
    }

    /// How long the cursor rests where it last acted before going home: long enough that the next
    /// turn picks up right there, short after Stop.
    static func restBeforeHome(stoppedByUser: Bool) -> Double { stoppedByUser ? 0.6 : 4.0 }

    static func opacity(fadeStart: Double?, now: Double, duration: Double = fadeSec) -> Double {
        guard let fadeStart else { return 1 }
        return 1 - min(1, max(0, (now - fadeStart) / duration))
    }
}

/// Finished label pills in global CG coordinates, per display, as last drawn.
/// Finished labels and drawings in global CG coordinates, per display, as last drawn, so each can be
/// closed with its own ×. Labels and filled shapes count as hovered anywhere on them; an outline only
/// near its line, so a circle drawn round a button never blocks clicking that button.
enum LabelHits {
    struct Hit: Equatable {
        var id: String
        var rect: CGRect
        var isLabel: Bool
        /// Set for outlines: hovering counts within `reach` of this line.
        var outline: [CGPoint]? = nil
        var reach: CGFloat = 10
        /// Where the × sits; the spot around it always counts, so the × stays reachable.
        var closeAt: CGPoint

        func contains(_ p: CGPoint) -> Bool {
            if hypot(p.x - closeAt.x, p.y - closeAt.y) <= 14 { return true }
            guard let line = outline, line.count > 1 else { return rect.insetBy(dx: -LabelHits.slop, dy: -LabelHits.slop).contains(p) }
            return zip(line, line.dropFirst()).contains { LabelHits.distance(p, $0, $1) <= reach }
        }
    }

    nonisolated(unsafe) private static var byDisplay: [String: [Hit]] = [:]
    private static let lock = NSLock()
    /// Room around a pill that still counts as on it, so the × at its corner is reachable.
    static let slop: CGFloat = 12

    static func set(display origin: CGPoint, _ hits: [Hit]) {
        lock.withLock { byDisplay["\(origin.x),\(origin.y)"] = hits }
    }

    /// The topmost thing under the point (labels draw above drawings).
    static func hit(_ p: CGPoint) -> Hit? {
        lock.withLock {
            let all = byDisplay.values.flatMap { $0 }
            return all.last { $0.isLabel && $0.contains(p) } ?? all.last { !$0.isLabel && $0.contains(p) }
        }
    }

    static func reset() { lock.withLock { byDisplay.removeAll() } }

    static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
        let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// A finished, visible drawing as something that can be closed.
    static func hit(for stroke: RenderedInkStroke) -> Hit? {
        guard !stroke.isCancelled, stroke.revealedCount >= stroke.samples.count else { return nil }
        let pts = stroke.visibleSamples.map(\.point)
        guard pts.count > 1, let top = pts.min(by: { $0.y < $1.y }) else { return nil }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let rect = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let solid = stroke.fillHex != nil || stroke.kind == .fill || stroke.highlighter
        return Hit(id: stroke.id, rect: rect, isLabel: false, outline: solid ? nil : pts,
                   reach: max(10, stroke.style.strokeWidth / 2 + 8), closeAt: top)
    }
}

final class LabelHover: ObservableObject {
    @MainActor static let shared = LabelHover()
    @Published var hit: LabelHits.Hit?
    @Published var isDragging = false
}

/// The × and drag handle on the label or drawing under the pointer: clicking × removes just that one,
/// and dragging a label pill moves it freely anywhere on screen.
private struct LabelCloseButton: View {
    @ObservedObject var controller: LiveCompanionController
    let stageOriginCG: CGPoint
    @ObservedObject private var hover = LabelHover.shared
    @State private var dragStartAnchorCG: CGPoint?

    var body: some View {
        GeometryReader { geo in
            if let hit = hover.hit,
               CGRect(origin: stageOriginCG, size: geo.size).intersects(hit.rect) || CGRect(origin: stageOriginCG, size: geo.size).contains(hit.closeAt) {
                ZStack(alignment: .topLeading) {
                    if hit.isLabel {
                        Color.clear
                            .frame(width: max(28, hit.rect.width), height: max(24, hit.rect.height))
                            .contentShape(Rectangle())
                            .position(x: hit.rect.midX - stageOriginCG.x, y: hit.rect.midY - stageOriginCG.y)
                            .gesture(
                                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                                    .onChanged { value in
                                        if dragStartAnchorCG == nil {
                                            dragStartAnchorCG = controller.overlayEngine.label(id: hit.id)?.anchorCG
                                                ?? CGPoint(x: hit.rect.midX, y: hit.rect.midY)
                                            LabelHover.shared.isDragging = true
                                        }
                                        guard let start = dragStartAnchorCG else { return }
                                        let next = CGPoint(
                                            x: start.x + value.translation.width,
                                            y: start.y + value.translation.height
                                        )
                                        controller.overlayEngine.moveLabel(id: hit.id, toCG: next)
                                        controller.renderSnapshot = controller.overlayEngine.tick(reduceMotion: controller.effectiveReduceMotion)
                                    }
                                    .onEnded { _ in
                                        dragStartAnchorCG = nil
                                        LabelHover.shared.isDragging = false
                                    }
                            )
                    }
                    Button {
                        if hit.isLabel { controller.overlayEngine.dismissLabel(id: hit.id) }
                        else { controller.overlayEngine.removeAnnotations { id, _ in id == hit.id } }
                        dragStartAnchorCG = nil
                        LabelHover.shared.isDragging = false
                        LabelHover.shared.hit = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color(white: 0.1))
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Color(white: 0.985)).shadow(color: .black.opacity(0.22), radius: 4, y: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hit.isLabel ? "Close label" : "Remove drawing")
                    .position(x: hit.closeAt.x - stageOriginCG.x, y: hit.closeAt.y - stageOriginCG.y)
                    .id(hit.id)
                }
            }
        }
        .transaction { $0.animation = nil }
    }
}

/// The cursor flies home to the orb only when that's a short trip on the same display; otherwise it
/// fades out where it is and reappears in the orb, instead of sailing across the desktop.
enum CursorHomeRoute {
    static let maxFlight: CGFloat = 900

    static func flies(from cursor: CGPoint, to orb: CGPoint, displays: [CGRect]) -> Bool {
        guard hypot(orb.x - cursor.x, orb.y - cursor.y) <= maxFlight else { return false }
        guard !displays.isEmpty else { return true }
        return displays.first { $0.contains(cursor) } == displays.first { $0.contains(orb) }
    }
}

private struct LiveDisplayOverlayHost: View {
    @ObservedObject var controller: LiveCompanionController
    /// The per-frame picture; only this makes the overlay redraw every frame.
    @ObservedObject var frame: OverlayFrame
    let stageOriginCG: CGPoint
    let isPrimaryDisplay: Bool
    @ObservedObject private var home = CursorHome.shared

    private var retire: Bool {
        CursorRetirement.shouldRetire(sessionRunning: controller.isSessionRunning, strokes: controller.renderSnapshot.strokes)
    }

    var body: some View {
        canvas.overlay(alignment: .topLeading) { LabelCloseButton(controller: controller, stageOriginCG: stageOriginCG) }
    }

    private var canvas: some View {
        OverlayCanvasView(
            snapshot: controller.renderSnapshot,
            stageOriginCG: stageOriginCG,
            showHUD: isPrimaryDisplay && controller.preferences.showLatencyHUD,
            telemetry: controller.telemetry,
            epoch: controller.coordinator.stateEpoch,
            steeringRevision: controller.coordinator.steeringRevision,
            displayGeneration: controller.coordinator.displayGeneration,
            cursorOpacity: CursorRetirement.opacity(fadeStart: home.fadeStart, now: controller.renderSnapshot.timestampSec,
                                                    duration: home.fadeDuration),
            cursorScale: home.flightScale(now: controller.renderSnapshot.timestampSec),
            reduceMotion: controller.effectiveReduceMotion
        )
        .onChange(of: retire) { _, retiring in
            // Any change cancels a trip home that hasn't started yet.
            home.homeGeneration &+= 1
            guard retiring else {
                // The agent is acting: the cursor is out of the orb and fully visible, and carries on
                // from wherever it last rested.
                home.leave(now: controller.renderSnapshot.timestampSec)
                return
            }
            guard isPrimaryDisplay else { return }   // one display choreographs; all read the shared state
            // Between turns it stays where it last acted, breathing gently; it goes home only after a beat.
            let generation = home.homeGeneration
            let beat = CursorRetirement.restBeforeHome(stoppedByUser: controller.wasStoppedByUser)
            DispatchQueue.main.asyncAfter(deadline: .now() + beat) {
                guard home.homeGeneration == generation, !controller.isSessionRunning else { return }
                goHome()
            }
        }
    }

    /// Into the orb: a short flight on the same display, else a soft fade where it rests.
    private func goHome() {
        let now = controller.renderSnapshot.timestampSec
        let off = AgentCursorRenderer.bodyCentreOffset
            if home.orbVisible, let orb = home.orbCenterCG,
               CursorHomeRoute.flies(from: controller.overlayEngine.cursorEngine.state.positionCG, to: orb,
                                     displays: controller.overlayEngine.displayBoundsCG) {
                // Fly home to exactly where the resting mark is drawn, then swap for the identical mark.
                let landing = CGPoint(x: orb.x - off.width, y: orb.y - off.height)
                let flight = controller.overlayEngine.cursorEngine.moveTo(landing, preset: .balanced)
                home.flyHome(now: now, flight: flight)
            } else {
                // Far away or on another display: fade out where it is; it reappears in the orb.
                home.fadeDuration = CursorRetirement.fadeSec
                home.fadeStart = now
                let generation = home.homeGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + CursorRetirement.fadeSec) {
                    guard home.homeGeneration == generation else { return }
                    if let orb = home.orbCenterCG {
                        _ = controller.overlayEngine.cursorEngine.moveTo(CGPoint(x: orb.x - off.width, y: orb.y - off.height), preset: .fast)
                    }
                    home.isHome = true
                }
            }
    }
}

/// A display link on an overlay view: calls back once per refresh with how far ahead the frame will be
/// shown, and counts refreshes that were missed.
@MainActor
final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private let step: (Double) -> Void
    private var lastTimestamp: CFTimeInterval?
    private(set) var missed = 0

    init(view: NSView, step: @escaping (Double) -> Void) {
        self.step = step
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let period = max(1.0 / 240, link.targetTimestamp - link.timestamp)
        if let last = lastTimestamp {
            let skipped = Int(((link.timestamp - last) / period).rounded()) - 1
            if skipped > 0 { missed += skipped }
        }
        lastTimestamp = link.timestamp
        step(max(0, link.targetTimestamp - CACurrentMediaTime()))
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}

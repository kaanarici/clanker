import AppKit
import ComputahLiveCore
import SwiftUI

// MARK: - Visual Tokens (neutral glass, one clear blue accent)

public enum LiveVisualTokens {
    /// The single accent: focus halo, caret and the orb.
    public static let accent = Color(red: 0.28, green: 0.56, blue: 1.0)
    public static let orbCore = Color(red: 0.62, green: 0.80, blue: 1.0)
    /// Neutral white lift: brighter than stock `.regular` glass but with no hue.
    public static let glassLift = Color.white.opacity(0.14)
    public static let focusHalo = Color(red: 0.20, green: 0.50, blue: 0.96)
    public static let stopFace = Color(red: 0.09, green: 0.10, blue: 0.16)
    public static let softText = Color.white.opacity(0.80)
    public static let reviewAmber = Color(red: 0.98, green: 0.72, blue: 0.30)

    // Kept for overlay ink defaults.
    public static let focusRingBlue = accent

    /// The cursor's marble blue: mid sweeping to deep, a soft light pool high up and a deep pool low down.
    /// The agent's pointer is drawn with it; `MarbleFill` lays it into any shape.
    public enum Marble {
        public static let deep = Color(red: 0.05, green: 0.27, blue: 0.84)
        public static let mid = Color(red: 0.22, green: 0.53, blue: 1.0)
        public static let light = Color(red: 0.70, green: 0.87, blue: 1.0)
        /// The sweep runs from the top-left corner to here, in unit coordinates of the shape's box.
        public static let sweepEnd = UnitPoint(x: 0.75, y: 1)
        /// The pools, in unit coordinates of the shape's box.
        public static let lightPool = CGRect(x: 0.16, y: 0.08, width: 0.56, height: 0.4)
        public static let deepPool = CGRect(x: 0.1, y: 0.56, width: 0.4, height: 0.4)

        static func pool(_ unit: CGRect, in box: CGRect, drift: CGPoint = .zero) -> CGRect {
            CGRect(x: box.minX + box.width * unit.minX + drift.x, y: box.minY + box.height * unit.minY + drift.y,
                   width: box.width * unit.width, height: box.height * unit.height)
        }
    }

    public static let spring = Animation.spring(response: 0.42, dampingFraction: 0.78)

    /// Computah's own backdrop: deep cobalt down to clear azure, cool and without any violet.
    /// Used for heroes and studio surfaces.
    public static let heroSky: [Color] = [
        Color(red: 0.01, green: 0.05, blue: 0.12),
        Color(red: 0.02, green: 0.14, blue: 0.32),
        Color(red: 0.06, green: 0.32, blue: 0.60),
        Color(red: 0.38, green: 0.68, blue: 0.92)
    ]

    public static func nsColor(fromHex hex: String, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(color(fromHex: hex, opacity: Double(alpha)))
    }

    public static func color(fromHex hex: String, opacity: Double = 1.0) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value), cleaned.count == 6 || cleaned.count == 8 else {
            return accent.opacity(opacity)
        }
        // "#RRGGBBAA" carries its own alpha.
        let alpha = cleaned.count == 8 ? Double(value & 0xFF) / 255.0 : 1.0
        let rgb = cleaned.count == 8 ? value >> 8 : value
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b).opacity(opacity * alpha)
    }
}

// MARK: - Liquid Glass

extension EnvironmentValues {
    /// True when rendering through `ImageRenderer`, which cannot draw system Liquid Glass.
    @Entry public var liveStaticRender: Bool = false
}

private struct LiveGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.liveStaticRender) private var isStatic
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var fallbackNamespace
    let shape: S
    let tint: Color?
    let interactive: Bool
    let id: String?
    let namespace: Namespace.ID?

    private var glass: Glass {
        let base = Glass.regular.tint(tint ?? LiveVisualTokens.glassLift)
        return interactive ? base.interactive() : base
    }

    func body(content: Content) -> some View {
        if reduceTransparency && !isStatic {
            // Reduce Transparency: a solid, opaque surface with a hairline edge, nothing see-through.
            content
                .background {
                    ZStack {
                        shape.fill(Color(nsColor: .windowBackgroundColor))
                        if let tint { shape.fill(tint.opacity(0.5)) }
                    }
                }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 1) }
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        } else if isStatic {
            content
                .background {
                    ZStack {
                        shape.fill(.white.opacity(0.13))
                        if let tint { shape.fill(tint) }
                        shape.fill(LinearGradient(
                            colors: [.white.opacity(0.16), .white.opacity(0.02), .white.opacity(0.07)],
                            startPoint: .top, endPoint: .bottom
                        ))
                    }
                }
                .overlay { LiveRimLight(shape: shape).opacity(0.6) }
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
        } else {
            content
                .background(shape.fill(.white.opacity(0.10)))
                .glassEffect(glass, in: shape)
                .glassEffectID(id, in: namespace ?? fallbackNamespace)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        }
    }
}

/// A luminous rim: bright where light hits the top edge, fading along the sides, a softer bounce below.
public struct LiveRimLight<S: InsettableShape>: View {
    let shape: S
    public var body: some View {
        shape
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.55), location: 0),
                        .init(color: .white.opacity(0.06), location: 0.45),
                        .init(color: .white.opacity(0.04), location: 0.7),
                        .init(color: .white.opacity(0.34), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                ),
                lineWidth: 0.8
            )
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
    }
}

extension View {
    public func liveGlass<S: InsettableShape>(
        _ shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        id: String? = nil,
        in namespace: Namespace.ID? = nil
    ) -> some View {
        modifier(LiveGlassModifier(shape: shape, tint: tint, interactive: interactive, id: id, namespace: namespace))
    }
}

/// Wraps content in a `GlassEffectContainer` so neighbouring glass shapes blend and morph.
public struct LiveGlassGroup<Content: View>: View {
    @Environment(\.liveStaticRender) private var isStatic
    let spacing: CGFloat
    let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if isStatic { content } else { GlassEffectContainer(spacing: spacing) { content } }
    }
}

/// The solid white circular Stop button.
public struct LiveStopButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let diameter: CGFloat
    let action: () -> Void

    public init(diameter: CGFloat = 32, action: @escaping () -> Void) {
        self.diameter = diameter
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            // Solid and inverted per appearance: white with a dark square in dark mode, black with a white square in light.
            Circle()
                .fill(colorScheme == .dark ? Color.white : Color.black)
                .frame(width: diameter, height: diameter)
                .overlay {
                    StopGlyph()
                        .fill(colorScheme == .dark ? LiveVisualTokens.stopFace : Color.white)
                }
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Stop (Esc, or ⌘⇧. from anywhere)")
        .accessibilityLabel("Stop")
    }
}

// Use the face's whole layout box. A separately laid-out 7.2 pt frame can
// round to different pixel edges as the parent moves through a fraction of a point.
private struct StopGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let diameter = min(rect.width, rect.height)
        let side = diameter * 0.36
        let box = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2,
                         width: side, height: side)
        return RoundedRectangle(cornerRadius: diameter * 0.1, style: .continuous).path(in: box)
    }
}

// MARK: - Computah Orb

/// Computah's voice avatar: a round Liquid Glass bead. Live, the lens is drawn by `MetalOrbView`
/// (refraction, pigment pools, frosted rim); snapshots fall back to a gradient core.
public struct LuminousVoiceOrbView: View {
    public var voiceLevel: Float
    public var isListening: Bool
    public var phase: Double
    public var size: CGFloat
    public var animated: Bool
    /// Inside the composer shell, which already supplies glass and shadow.
    public var bare: Bool

    public init(voiceLevel: Float = 0.25, isListening: Bool = true, phase: Double = 0.0, size: CGFloat = 56,
                animated: Bool = false, bare: Bool = false) {
        self.voiceLevel = voiceLevel
        self.isListening = isListening
        self.phase = phase
        self.size = size
        self.animated = animated
        self.bare = bare
    }

    @Environment(\.liveStaticRender) private var isStatic

    public var body: some View {
        Group {
            if !isStatic && MetalOrbView.isAvailable {
                MetalOrbView(voiceLevel: voiceLevel, isListening: isListening, reduceMotion: !animated)
            } else if animated {
                TimelineView(.animation) { tl in core(phase: tl.date.timeIntervalSinceReferenceDate) }
            } else {
                core(phase: phase)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .modifier(OrbMaterial(shaderDrawn: !isStatic && MetalOrbView.isAvailable, bare: bare))
        .accessibilityLabel(isListening ? "Listening" : "Computah")
    }

    private func core(phase: Double) -> some View {
        let v = CGFloat(min(1, max(0, voiceLevel)))
        let swell = (0.55 + 0.35 * v) * (1 + 0.04 * CGFloat(sin(phase * 1.8)))
        let strength = isListening ? 1.0 : 0.75
        return ZStack {
            LinearGradient(
                colors: [Color(red: 0.36, green: 0.62, blue: 1.0), Color(red: 0.13, green: 0.36, blue: 0.92)],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(0.8 * strength)
            RadialGradient(
                colors: [LiveVisualTokens.orbCore.opacity(0.95 * strength), LiveVisualTokens.orbCore.opacity(0)],
                center: UnitPoint(x: 0.5, y: 0.55),
                startRadius: 0,
                endRadius: size * 0.5 * swell
            )
        }
    }
}

/// The shader draws its own lens and rim; only the snapshot fallback sits on system glass.
private struct OrbMaterial: ViewModifier {
    let shaderDrawn: Bool
    var bare = false
    func body(content: Content) -> some View {
        if bare {
            content
        } else if shaderDrawn {
            // A sphere sits on something: a tight contact shadow under it plus a soft ambient one.
            content
                .background(alignment: .bottom) {
                    GeometryReader { g in
                        Ellipse()
                            .fill(.black.opacity(0.2))
                            .frame(width: g.size.width * 0.62, height: g.size.height * 0.16)
                            .blur(radius: g.size.width * 0.06)
                            .position(x: g.size.width / 2, y: g.size.height * 0.97)
                    }
                }
                .shadow(color: .black.opacity(0.22), radius: 10, y: 6)
        } else {
            content.liveGlass(Circle(), tint: LiveVisualTokens.accent.opacity(0.3), interactive: true)
        }
    }
}

// MARK: - Glass Microphone Waveform

public struct GlassMicrophoneWaveformView: View {
    public var bands: [Float]
    public var isListening: Bool

    public init(bands: [Float], isListening: Bool) {
        self.bands = bands
        self.isListening = isListening
    }

    public var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { idx in
                let raw = idx < bands.count ? CGFloat(bands[idx]) : 0.15
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 2.4, height: isListening ? max(4, min(16, 4 + raw * 14)) : 4)
            }
        }
        .frame(width: 22, height: 18)
    }
}

/// A shape filled with the cursor's marble: the same sweep and pools, scaled to the shape.
public struct MarbleFill<S: Shape>: View {
    let shape: S
    public init(_ shape: S) { self.shape = shape }

    public var body: some View {
        Canvas { ctx, size in
            let box = CGRect(origin: .zero, size: size)
            let m = LiveVisualTokens.Marble.self
            ctx.clip(to: shape.path(in: box))
            ctx.fill(Path(box), with: .linearGradient(Gradient(colors: [m.mid, m.deep]), startPoint: .zero,
                                                      endPoint: CGPoint(x: size.width * m.sweepEnd.x, y: size.height * m.sweepEnd.y)))
            ctx.drawLayer { pools in
                pools.addFilter(.blur(radius: min(size.width, size.height) * 0.12))
                pools.fill(Path(ellipseIn: m.pool(m.lightPool, in: box)), with: .color(m.light.opacity(0.8)))
                pools.fill(Path(ellipseIn: m.pool(m.deepPool, in: box)), with: .color(m.deep.opacity(0.9)))
            }
        }
    }
}

// MARK: - Agent Cursor (hotspot exactly at 0,0)

public enum AgentCursorRenderer {
    /// The agent's pointer: a soft rounded triangle with no tail (so it never reads as the system
    /// arrow). The tip is the hotspot at exactly `(0, 0)`.
    nonisolated(unsafe) private static var pathCache: [CGFloat: (outer: CGPath, body: CGPath)] = [:]

    /// Outline and raised body for a scale, built once (path boolean operations aren't free).
    static func cursorPaths(scale: CGFloat) -> (outer: CGPath, body: CGPath) {
        if let cached = pathCache[scale] { return cached }
        let made = (makeCursorPath(scale: scale), makeCursorBody(scale: scale))
        pathCache[scale] = made
        return made
    }

    /// Hotspot offset that centres the pointer's body on a point (used to rest it on the orb).
    public static var bodyCentreOffset: CGSize {
        let box = cursorPaths(scale: 1).outer.boundingBox
        return CGSize(width: box.width / 2, height: box.height / 2)
    }

    /// The centre of the tip's rounding (its radius, in from the path's corner): the pin. Turning about it
    /// keeps the visible tip exactly in place.
    static let tipPivot = CGPoint(x: 2.2, y: 2.2)

    /// Pinned by its tip, a pointer that has stood still for a while turns a few degrees up and down:
    /// two slow, unrelated sines, so it never quite repeats and never jerks. Nothing for the first
    /// moments of stillness, then it eases in. Radians; positive turns the body down.
    public static func waveAngle(stillFor s: Double) -> CGFloat {
        let delay = 1.4, ramp = 1.4
        let u = min(1, max(0, (s - delay) / ramp))
        guard u > 0 else { return 0 }
        let t = s - delay
        let deg = 3.2 * (0.68 * sin(2 * .pi * 0.38 * t) + 0.32 * sin(2 * .pi * 0.91 * t + 1.3))
        return CGFloat(u * u * (3 - 2 * u) * deg * .pi / 180)
    }

    /// How the pointer's body moves, about its tip (the hotspot never shifts at rest):
    /// - a quick squish when it clicks, springing back;
    /// - a slow breath while it waits in place;
    /// - a small turn about the pinned tip while it idles (`wave`);
    /// - a slight lean into sideways motion;
    /// - at speed, it stretches back from its leading edge along the direction of travel.
    static func pose(_ s: CursorState, time: Double, wave: CGFloat = 0) -> CGAffineTransform {
        var t = CGAffineTransform.identity
        if wave != 0 {
            let p = tipPivot
            t = t.translatedBy(x: p.x, y: p.y).rotated(by: wave).translatedBy(x: -p.x, y: -p.y)
        }
        if let pressed = s.pressedAtSec, time >= pressed, time - pressed < 0.6 {
            let age = time - pressed
            let k = age < 0.06 ? 1 - 0.14 * age / 0.06 : 1 - 0.14 * exp(-(age - 0.06) * 11) * cos((age - 0.06) * 21)
            t = t.scaledBy(x: k, y: k)
        }
        if s.holding { t = t.scaledBy(x: 0.92, y: 0.92) }
        let v = s.velocityCG
        let speed = hypot(v.x, v.y)
        if speed < 1 {
            let b = 1 + 0.018 * sin(time * 2.3)
            t = t.scaledBy(x: b, y: b)
        }
        t = t.rotated(by: s.leanRadians * 0.5)
        let stretch = min(0.32, max(0, (speed - 900) / 6500))
        guard stretch > 0.004 else { return t }
        let u = CGPoint(x: v.x / speed, y: v.y / speed)
        let box = cursorPaths(scale: 1).outer.boundingBox
        let lead = [CGPoint.zero, CGPoint(x: box.maxX * 0.29, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY * 0.29)]
            .map { $0.applying(t) }.max { $0.x * u.x + $0.y * u.y < $1.x * u.x + $1.y * u.y }!
        let angle = atan2(u.y, u.x)
        let stretchAboutLead = CGAffineTransform(translationX: -lead.x, y: -lead.y)
            .rotated(by: 0).concatenating(CGAffineTransform(rotationAngle: -angle))
            .concatenating(CGAffineTransform(scaleX: 1 + stretch, y: 1 - 0.35 * stretch))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: lead.x, y: lead.y))
        return t.concatenating(stretchAboutLead)
    }

    /// A short soft comet behind a fast pointer; nothing at ordinary speeds.
    static func drawTrail(in context: inout GraphicsContext, hotspot: CGPoint, state: CursorState, color: Color) {
        let speed = hypot(state.velocityCG.x, state.velocityCG.y)
        guard state.trail.count > 2, speed > 1100 else { return }
        let c = bodyCentreOffset
        let pts = state.trail.map { CGPoint(x: $0.x - state.positionCG.x + hotspot.x + c.width * 0.7,
                                            y: $0.y - state.positionCG.y + hotspot.y + c.height * 0.7) }
        let strength = min(1, (speed - 1100) / 2500)
        // One tapered ribbon: hairline at the tail, widest where it meets the pointer's body.
        var left: [CGPoint] = [], right: [CGPoint] = []
        for i in pts.indices {
            let a = pts[max(0, i - 1)], b = pts[min(pts.count - 1, i + 1)]
            let len = max(0.001, hypot(b.x - a.x, b.y - a.y))
            let n = CGPoint(x: -(b.y - a.y) / len, y: (b.x - a.x) / len)
            let f = CGFloat(i) / CGFloat(pts.count - 1)
            let w = 0.3 + 4.2 * f * f
            left.append(CGPoint(x: pts[i].x + n.x * w, y: pts[i].y + n.y * w))
            right.append(CGPoint(x: pts[i].x - n.x * w, y: pts[i].y - n.y * w))
        }
        var ribbon = Path()
        ribbon.addLines(left + right.reversed())
        ribbon.closeSubpath()
        context.drawLayer { tr in
            tr.addFilter(.blur(radius: 1.6))
            tr.fill(ribbon, with: .linearGradient(Gradient(colors: [color.opacity(0), color.opacity(0.55 * strength)]),
                                                  startPoint: pts.first!, endPoint: pts.last!))
        }
    }

    public static func makeCursorPath(scale: CGFloat = 1.0) -> CGPath {
        // A slim, refined dart: a sharp core with a clearly curved back edge, every corner rounded by
        // the same radius (united with a round-joined stroke of itself, so it can't fold at any size).
        let r: CGFloat = 2.2 * scale
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * scale, y: y * scale) }
        let tip = pt(0, 0), bottom = pt(4.8, 16.6), right = pt(16.6, 4.8), control = pt(7.0, 7.0)
        let core = CGMutablePath()
        core.move(to: tip)
        core.addLine(to: bottom)
        for i in 1...12 {
            let t = CGFloat(i) / 12, u = 1 - t
            core.addLine(to: CGPoint(x: u * u * bottom.x + 2 * u * t * control.x + t * t * right.x,
                                     y: u * u * bottom.y + 2 * u * t * control.y + t * t * right.y))
        }
        core.closeSubpath()
        let path = core.union(core.copy(strokingWithWidth: r * 2, lineCap: .round, lineJoin: .round, miterLimit: 1))
        // Exact bounds (not control points), so the visible tip sits on the hotspot.
        let box = path.boundingBox
        var shift = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        return path.copy(using: &shift) ?? path
    }

    /// The coloured body: the pointer inset by the white rim's width.
    static func makeCursorBody(scale: CGFloat = 1.0, rim: CGFloat = 1.9) -> CGPath {
        let outer = makeCursorPath(scale: scale)
        return outer.subtracting(outer.copy(strokingWithWidth: rim * 2, lineCap: .round, lineJoin: .round, miterLimit: 1))
    }

    /// One soft ring that expands from the hotspot and fades. A faint dark edge keeps it visible on white.
    public static func drawClickPulse(in context: inout GraphicsContext, at center: CGPoint, progress p: Double) {
        let t = min(1, max(0, p))
        let eased = 1 - pow(1 - t, 3)
        let radius = 4 + 14 * eased
        let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        let fade = 1 - t
        context.stroke(ring, with: .color(.black.opacity(0.14 * fade)), lineWidth: 3.2 - 2 * eased)
        context.stroke(ring, with: .color(.white.opacity(0.9 * fade)), lineWidth: 2 - 1.2 * eased)
        if t < 0.35 {
            let d = 7 * (1 - t / 0.35)
            context.fill(Path(ellipseIn: CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)),
                         with: .color(.white.opacity(0.5 * (1 - t / 0.35))))
        }
    }

    /// The pointer never rotates; a press tucks it toward the tip for a beat. A white base with a
    /// raised marble body on top: the body casts a hairline shadow onto the white and catches a soft
    /// highlight along its top edge, so the colour reads as a layer above the outline. The marble's
    /// light pool drifts slowly with `time`.
    public static func draw(in context: inout GraphicsContext, at hotspot: CGPoint, state: CursorState, time: Double = 0,
                            wave: CGFloat = 0) {
        guard state.visible, state.treatment != .clickEffects else { return }
        // A hop: the pointer softly leaves where it was and arrives here, overlapping a little.
        if let hop = state.hop {
            let p = hop.phases(at: time)
            var leaving = state; leaving.hop = nil; leaving.trail = []; leaving.gestures = []
            let from = CGPoint(x: hotspot.x + hop.from.x - state.positionCG.x, y: hotspot.y + hop.from.y - state.positionCG.y)
            if p.leaving.opacity > 0.01 {
                context.drawLayer { l in
                    l.opacity = p.leaving.opacity
                    l.translateBy(x: from.x, y: from.y); l.scaleBy(x: p.leaving.scale, y: p.leaving.scale)
                    drawBody(in: &l, at: .zero, state: leaving, time: time)
                }
            }
            if p.arriving.opacity > 0.01 {
                context.drawLayer { l in
                    l.opacity = p.arriving.opacity
                    l.translateBy(x: hotspot.x, y: hotspot.y); l.scaleBy(x: p.arriving.scale, y: p.arriving.scale)
                    drawBody(in: &l, at: .zero, state: leaving, time: time)
                }
            }
            drawGestures(in: &context, at: hotspot, state: state, time: time)
            return
        }
        drawBody(in: &context, at: hotspot, state: state, time: time, wave: wave)
        drawGestures(in: &context, at: hotspot, state: state, time: time)
    }

    /// Cues beside the pointer for actions with no click. The pointer itself stays still.
    static func drawGestures(in context: inout GraphicsContext, at hotspot: CGPoint, state: CursorState, time: Double) {
        let anchor = CGPoint(x: hotspot.x + 24, y: hotspot.y + 26)
        for g in state.gestures {
            let t = g.progress(at: time)
            let fade = min(1, t / 0.18) * (1 - max(0, (t - 0.6) / 0.4))
            switch g.kind {
            case .scroll(let dx, let dy):
                // Two soft chevrons drifting the way the page moves.
                for i in 0..<2 {
                    let lag = Double(i) * 0.14
                    let d = CGFloat(min(1, max(0, (t - lag) / 0.8))) * 12
                    let c = CGPoint(x: anchor.x + dx * (d + CGFloat(i) * 7), y: anchor.y + dy * (d + CGFloat(i) * 7))
                    var v = Path()
                    let w: CGFloat = 5, h: CGFloat = 3.5
                    // A chevron pointing along (dx, dy).
                    let px = -dy, py = dx
                    v.move(to: CGPoint(x: c.x - dx * h + px * w, y: c.y - dy * h + py * w))
                    v.addLine(to: c)
                    v.addLine(to: CGPoint(x: c.x - dx * h - px * w, y: c.y - dy * h - py * w))
                    context.drawLayer { l in
                        l.opacity = fade * (i == 0 ? 1 : 0.6)
                        l.addFilter(.shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5))
                        l.stroke(v, with: .color(.white), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    }
                }
            case .typing:
                // A caret that breathes while text goes in.
                let pulse = 0.55 + 0.45 * (0.5 + 0.5 * cos(time * 2 * .pi / 0.9))
                let caret = Path(roundedRect: CGRect(x: anchor.x - 1, y: anchor.y - 8, width: 2.2, height: 16), cornerRadius: 1.1)
                context.drawLayer { l in
                    l.opacity = fade * pulse
                    l.addFilter(.shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5))
                    l.fill(caret, with: .color(Color(red: 0.33, green: 0.58, blue: 1.0)))
                }
            case .key:
                // A small keycap that presses once.
                let press = CGFloat(sin(min(1, t / 0.5) * .pi)) * 1.5
                let cap = Path(roundedRect: CGRect(x: anchor.x - 8, y: anchor.y - 6 + press, width: 16, height: 13), cornerRadius: 3.5)
                context.drawLayer { l in
                    l.opacity = fade
                    l.addFilter(.shadow(color: .black.opacity(0.3), radius: 2, y: 1))
                    l.fill(cap, with: .color(.white))
                    l.stroke(cap, with: .color(.black.opacity(0.15)), lineWidth: 0.8)
                }
            }
        }
    }

    private static func drawBody(in context: inout GraphicsContext, at hotspot: CGPoint, state: CursorState, time: Double,
                                 wave: CGFloat = 0) {
        let scale: CGFloat = 1
        let paths = cursorPaths(scale: scale)
        let outer = Path(paths.outer)
        let body = Path(paths.body)
        let box = outer.boundingRect
        let (deep, mid, light) = (LiveVisualTokens.Marble.deep, LiveVisualTokens.Marble.mid, LiveVisualTokens.Marble.light)
        let drift = CGPoint(x: CGFloat(sin(time * 0.9)) * box.width * 0.08, y: CGFloat(cos(time * 0.7)) * box.height * 0.06)

        drawTrail(in: &context, hotspot: hotspot, state: state, color: light)
        context.drawLayer { layer in
            layer.translateBy(x: hotspot.x, y: hotspot.y)
            layer.concatenate(pose(state, time: time, wave: wave))
            // White base with a soft ambient shadow and a tight contact shadow.
            layer.drawLayer { base in
                base.addFilter(.shadow(color: .black.opacity(0.22), radius: 5, x: 0, y: 3))
                base.addFilter(.shadow(color: .black.opacity(0.22), radius: 0.8, x: 0, y: 0.5))
                base.fill(outer, with: .color(.white))
            }
            // The raised body casts a hairline shadow onto the white rim.
            layer.drawLayer { lift in
                lift.addFilter(.shadow(color: Color(red: 0.0, green: 0.1, blue: 0.35).opacity(0.45), radius: 0.9, x: 0, y: 0.7))
                lift.fill(body, with: .color(deep))
            }
            // Marble: base gradient, a drifting light pool and a deep pool, clipped to the body.
            layer.drawLayer { marble in
                marble.clip(to: body)
                marble.fill(body, with: .linearGradient(Gradient(colors: [mid, deep]),
                                                        startPoint: CGPoint(x: box.minX, y: box.minY),
                                                        endPoint: CGPoint(x: box.maxX * LiveVisualTokens.Marble.sweepEnd.x, y: box.maxY)))
                marble.drawLayer { pools in
                    pools.addFilter(.blur(radius: 2.6 * scale))
                    pools.fill(Path(ellipseIn: LiveVisualTokens.Marble.pool(LiveVisualTokens.Marble.lightPool, in: box, drift: drift)),
                               with: .color(light.opacity(0.8)))
                    pools.fill(Path(ellipseIn: LiveVisualTokens.Marble.pool(LiveVisualTokens.Marble.deepPool, in: box,
                                                                             drift: CGPoint(x: -drift.x, y: -drift.y))),
                               with: .color(deep.opacity(0.9)))
                }
                // Bevel: a soft light along the body's top edge, a touch of shade along the bottom.
                marble.drawLayer { bevel in
                    bevel.addFilter(.blur(radius: 0.6 * scale))
                    bevel.stroke(body, with: .linearGradient(
                        Gradient(colors: [.white.opacity(0.85), .white.opacity(0.05), .black.opacity(0.18)]),
                        startPoint: CGPoint(x: box.minX, y: box.minY), endPoint: CGPoint(x: box.minX + box.width * 0.4, y: box.maxY)),
                                 lineWidth: 1.6 * scale)
                }
            }
        }
    }
}

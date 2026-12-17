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
    /// A button settling back after a press.
    public static let press = Animation.spring(response: 0.2, dampingFraction: 0.7)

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

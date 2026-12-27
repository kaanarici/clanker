import AppKit
import ClankerCore
import SwiftUI

// MARK: - Visual Tokens (neutral glass, one clear blue accent)

public enum LiveVisualTokens {
    /// The single accent: focus halo, caret and the orb.
    public static let accent = Color(red: 0.28, green: 0.56, blue: 1.0)
    public static let orbCore = Color(red: 0.62, green: 0.80, blue: 1.0)
    public static let focusHalo = Color(red: 0.20, green: 0.50, blue: 0.96)
    public static let stopFace = Color(red: 0.09, green: 0.10, blue: 0.16)

    /// The cursor's marble blue: mid sweeping to deep, a soft light pool high up and a deep pool low down.
    /// The agent's pointer is drawn with it.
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

    public static func color(fromHex hex: String, opacity: Double = 1.0) -> Color {
        guard let c = InkColor.rgba(hex) else { return accent.opacity(opacity) }
        return Color(red: c.r, green: c.g, blue: c.b).opacity(opacity * c.a)
    }
}

/// Words and glyphs that step back from what they sit beside. With Increase contrast on, nothing steps back.
/// About 5:1 on glass, light and dark; the system's own `.secondary` is under 2:1 there.
struct QuietInk: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.colorSchemeContrast == .increased ? .primary : .primary.opacity(0.7)
    }
}

extension ShapeStyle where Self == QuietInk {
    static var quiet: QuietInk { QuietInk() }
}

/// A bare glyph that is pressed: it dips a little under the pointer and comes back, wherever it was caught.
struct GlyphButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.88 : 1)
            .animation(reduceMotion ? nil : LiveVisualTokens.press, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == GlyphButtonStyle {
    static var glyph: GlyphButtonStyle { GlyphButtonStyle() }
}

// MARK: - Liquid Glass

private struct LiveGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var fallbackNamespace
    let shape: S
    let tint: Color?
    let interactive: Bool
    let id: String?
    let namespace: Namespace.ID?

    /// System glass with the faintest white lift, so it reads a touch lighter than what's behind it.
    private var glass: Glass {
        let base = Glass.regular.tint(tint ?? Color.white.opacity(0.08))
        return interactive ? base.interactive() : base
    }

    func body(content: Content) -> some View {
        if reduceTransparency {
            // Reduce Transparency: a solid, opaque surface with a hairline edge, nothing see-through.
            content
                .background {
                    ZStack {
                        shape.fill(Color(nsColor: .windowBackgroundColor))
                        if let tint { shape.fill(tint.opacity(0.5)) }
                    }
                }
                .overlay { shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.6 : 0.15), lineWidth: 1).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        } else {
            content
                .glassEffect(glass, in: shape)
                .glassEffectID(id, in: namespace ?? fallbackNamespace)
                .overlay {
                    if contrast == .increased { shape.strokeBorder(Color.primary.opacity(0.6), lineWidth: 1).allowsHitTesting(false) }
                }
        }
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
                // Small, it still takes a click a few points round it.
                .contentShape(Circle().inset(by: -max(3, (24 - diameter) / 2)))
        }
        .buttonStyle(.glyph)
        .help("Stop (Esc or ⌘⇧.)")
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

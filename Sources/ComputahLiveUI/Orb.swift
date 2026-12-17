import AppKit
import ComputahLiveCore
import SwiftUI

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

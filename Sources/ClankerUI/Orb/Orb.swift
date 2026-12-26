import AppKit
import ClankerCore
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
    /// False while hidden in the Dock so the Metal renderer pauses completely.
    public var isVisible: Bool
    /// Only the colour inside the orb: the view it sits in is the glass.
    var colourOnly = false

    public init(voiceLevel: Float = 0.25, isListening: Bool = true, phase: Double = 0.0, size: CGFloat = 56,
                animated: Bool = false, bare: Bool = false, isVisible: Bool = true) {
        self.voiceLevel = voiceLevel
        self.isListening = isListening
        self.phase = phase
        self.size = size
        self.animated = animated
        self.bare = bare
        self.isVisible = isVisible
    }

    @State private var pulse = OrbPulse()
    @State private var drawn = false
    @State private var renderer = 0

    public var body: some View {
        Group {
            if MetalOrbView.isAvailable {
                // A still orb until the moving one has been drawn, so there is always an orb.
                ZStack {
                    if !drawn { core(phase: phase).mask { RadialGradient(colors: [.white, .white, .clear], center: .center, startRadius: 0, endRadius: size / 2) } }
                    MetalOrbView(voiceLevel: voiceLevel, isListening: isListening, reduceMotion: !animated, isVisible: isVisible, colourOnly: colourOnly, pulse: pulse)
                        .id(renderer)
                }
                .task(id: isVisible ? (animated ? 2 : 1) : 0) { await keepDrawing() }
            } else if animated && isVisible {
                TimelineView(.animation) { tl in core(phase: tl.date.timeIntervalSinceReferenceDate) }
            } else {
                core(phase: phase)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .modifier(OrbMaterial(shaderDrawn: MetalOrbView.isAvailable, bare: bare))
        .accessibilityLabel(isListening ? "Listening" : "Clanker")
    }

    /// On screen, the moving orb is expected within a moment and to keep going. One that stops is replaced,
    /// a few times at most, and the still orb stands in for it meanwhile.
    private func keepDrawing() async {
        guard isVisible else {
            drawn = false
            pulse.reset()
            return
        }
        // Keep a freshly completed static frame (Reduce Motion) instead of wiping it and forcing a 1.5 s rebuild.
        let recentlyDrawn = pulse.age < 0.25
        drawn = recentlyDrawn
        if !recentlyDrawn { pulse.reset() }
        if !animated && drawn { return }
        var replaced = 0
        var waited = 0.0
        while !Task.isCancelled {
            let step = drawn ? 2.0 : 0.03
            do { try await Task.sleep(for: .seconds(step)) } catch { return }
            // With Reduce Motion one frame is all there is; stop polling once it lands.
            let alive = animated ? pulse.age < 1.5 : pulse.age < .infinity
            if alive != drawn { drawn = alive }
            if !animated && drawn { return }
            waited = alive ? 0 : waited + step
            if waited > 1.5, replaced < 3 {
                replaced += 1
                waited = 0
                pulse.reset()
                renderer += 1
                LiveCompanionController.log("orb: nothing drawn, replacing it (\(replaced))")
            }
        }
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

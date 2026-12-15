import AppKit
import ComputahLiveCore
import SwiftUI

// MARK: - Agent Identity Colors

public extension AgentColor {
    var swiftUIColor: Color {
        let c = rgb
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    var hueAngle: Angle {
        .degrees(hueRotationDegrees)
    }
}

// MARK: - Frost Spotlight Overlay

/// Renders active frost spotlights: the rest of the display frosts over with real macOS
/// behind-window blur (`NSVisualEffectView` with an inverted cutout mask) plus a pearl veil,
/// while each target rect irises into crystal clarity with a luminous glass rim.
struct FrostSpotlightLayer: View {
    let frosts: [FrostSpotlightState]
    let stageOriginCG: CGPoint
    let timestampSec: Double
    let reduceMotion: Bool
    @Environment(\.liveStaticRender) private var staticRender
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let displayRect = CGRect(origin: stageOriginCG, size: size)
            let visible = frosts.filter { displayRect.intersects($0.targetRectCG) }
            if !visible.isEmpty {
                let holes = visible.map { f -> (rect: CGRect, radius: CGFloat, progress: Double, color: AgentColor) in
                    let e = f.irisProgress(at: timestampSec, reduceMotion: reduceMotion)
                    let local = CGRect(
                        x: f.targetRectCG.minX - stageOriginCG.x,
                        y: f.targetRectCG.minY - stageOriginCG.y,
                        width: f.targetRectCG.width,
                        height: f.targetRectCG.height
                    )
                    let full = CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40)
                    let hole = CGRect(
                        x: full.minX + (local.minX - 10 - full.minX) * e,
                        y: full.minY + (local.minY - 10 - full.minY) * e,
                        width: max(8, full.width + (local.width + 20 - full.width) * e),
                        height: max(8, full.height + (local.height + 20 - full.height) * e)
                    )
                    return (hole, CGFloat(16 * e + 2), e, f.accentColor)
                }
                let maxE = holes.map(\.progress).max() ?? 0
                let dark = colorScheme == .dark

                ZStack(alignment: .topLeading) {
                    if !staticRender {
                        BehindWindowFrostBackdrop(
                            holes: holes.map { ($0.rect, $0.radius) },
                            opacity: maxE
                        )
                    }

                    // Veil over the blur: a pearl wash on light screens, a smoked one on dark screens,
                    // so the clear aperture pops without the whole display washing to grey.
                    Canvas { ctx, canvasSize in
                        guard maxE > 0.01 else { return }
                        var cutout = Path(CGRect(origin: .zero, size: canvasSize))
                        for h in holes {
                            cutout.addRoundedRect(in: h.rect, cornerSize: CGSize(width: h.radius, height: h.radius), style: .continuous)
                        }
                        let veil = dark
                            ? Color(red: 0.02, green: 0.03, blue: 0.06).opacity((staticRender ? 0.52 : 0.30) * maxE)
                            : Color(red: 0.95, green: 0.96, blue: 0.99).opacity((staticRender ? 0.56 : 0.30) * maxE)
                        ctx.fill(cutout, with: .color(veil), style: FillStyle(eoFill: true))
                    }

                    // Glass rim around each clear aperture: a specular top edge fading into the accent,
                    // a soft accent bloom outside it, and a dark hairline so it reads on white apps too.
                    ForEach(Array(holes.enumerated()), id: \.offset) { _, h in
                        let accent = h.color.swiftUIColor
                        let shape = RoundedRectangle(cornerRadius: h.radius, style: .continuous)
                        ZStack {
                            shape.stroke(.black.opacity(dark ? 0.45 : 0.14), lineWidth: 3)
                            shape.strokeBorder(
                                LinearGradient(colors: [.white, .white.opacity(0.75), accent.opacity(0.9)],
                                               startPoint: .top, endPoint: .bottom),
                                lineWidth: 1.75
                            )
                        }
                        .frame(width: h.rect.width, height: h.rect.height)
                        .shadow(color: accent.opacity(0.45 * h.progress), radius: 12)
                        .shadow(color: .black.opacity(0.22 * h.progress), radius: 18, y: 8)
                        .offset(x: h.rect.minX, y: h.rect.minY)
                        .opacity(h.progress)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

/// Real AppKit `NSVisualEffectView` with behind-window blending. The holes are cut with `maskImage`
/// (a layer mask would stop the window server from blurring what is behind the window).
private struct BehindWindowFrostBackdrop: NSViewRepresentable {
    let holes: [(rect: CGRect, radius: CGFloat)]
    let opacity: Double

    func makeNSView(context: Context) -> MaskedFrostEffectView {
        MaskedFrostEffectView()
    }

    func updateNSView(_ view: MaskedFrostEffectView, context: Context) {
        view.update(holes: holes, opacity: opacity)
    }
}

private final class MaskedFrostEffectView: NSVisualEffectView {
    private var lastKey: [CGFloat] = []
    private var holes: [(rect: CGRect, radius: CGFloat)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .fullScreenUI
        blendingMode = .behindWindow
        state = .active
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        update(holes: holes, opacity: Double(alphaValue))
    }

    func update(holes: [(rect: CGRect, radius: CGFloat)], opacity: Double) {
        self.holes = holes
        alphaValue = CGFloat(min(1, max(0, opacity)))
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let key = [size.width, size.height] + holes.flatMap { [$0.rect.minX, $0.rect.minY, $0.rect.width, $0.rect.height, $0.radius] }
        guard key != lastKey else { return }
        lastKey = key
        maskImage = NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            rect.fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            for h in holes {
                let r = min(h.radius, min(h.rect.width, h.rect.height) / 2)
                NSBezierPath(roundedRect: h.rect, xRadius: r, yRadius: r).fill()
            }
            return true
        }
    }
}

// MARK: - Helper Shard Cursor Renderer

/// Draws concurrent helper cursors tinted to their palette color plus their colored glass name tag.
enum HelperShardsRenderer {
    static func draw(
        _ helpers: [HelperCursorState],
        now: Double,
        canvas: CGSize,
        toLocal: (CGPoint) -> CGPoint,
        avoiding labels: [CGRect] = [],
        context: inout GraphicsContext
    ) {
        let bounds = CGRect(origin: .zero, size: canvas).insetBy(dx: -80, dy: -80)
        // Tags already placed this frame plus the agent's labels; a tag never lands on either.
        var taken = labels
        for helper in helpers {
            let local = toLocal(helper.cursor.positionCG)
            guard bounds.contains(local) else { continue }

            // Click ripples in the helper's color
            for ripple in helper.ripples {
                let p = toLocal(ripple.centerCG)
                let t = Double(ripple.progress(at: now))
                let r = 8 + 26 * (1 - pow(1 - t, 3))
                context.stroke(
                    Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                    with: .color(helper.color.swiftUIColor.opacity(0.75 * (1 - t))),
                    lineWidth: 2.2 * (1 - t) + 0.5
                )
            }

            // Flick out of the orb with a small overshoot; tuck back by shrinking as it fades.
            let spawnPop = min(1, max(0, (now - helper.spawnedAtSec) / 0.24))
            let returnFade = helper.returningToOrb
                ? max(0, 1 - ((helper.returnStartedAtSec.map { now - $0 } ?? 0) / 0.26))
                : 1.0
            let flick = 1 + 2.2 * pow(spawnPop - 1, 3) + 1.2 * pow(spawnPop - 1, 2)
            let scale = (0.4 + 0.6 * flick) * (0.35 + 0.65 * returnFade * returnFade)

            context.drawLayer { layer in
                layer.opacity = returnFade
                layer.addFilter(.hueRotation(helper.color.hueAngle))
                layer.translateBy(x: local.x, y: local.y)
                layer.scaleBy(x: scale, y: scale)
                AgentCursorRenderer.draw(in: &layer, at: .zero, state: helper.cursor, time: now)
            }

            // Colored glass name tag under the cursor
            let tagVis = helper.tagVisibility(at: now)
            if tagVis > 0.02 {
                drawTag(helper: helper, at: local, visibility: tagVis, canvas: canvas, taken: &taken, context: &context)
            }
        }
    }

    private static func drawTag(
        helper: HelperCursorState,
        at cursorLocal: CGPoint,
        visibility: Double,
        canvas: CGSize,
        taken: inout [CGRect],
        context: inout GraphicsContext
    ) {
        let labelText: String = {
            switch helper.phase {
            case .waitingForQueue: return "\(helper.name) · waiting"
            case .waitingForConfirm: return "\(helper.name) · confirm"
            case .done: return "\(helper.name) · done"
            default: return helper.name
            }
        }()
        let resolved = context.resolve(
            Text(labelText)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.white)
                .tracking(0.1)
        )
        let textSize = resolved.measure(in: CGSize(width: 180, height: 22))
        let h: CGFloat = 22
        let w = max(40, textSize.width + 20)
        let spot = tagOrigin(size: CGSize(width: w, height: h), cursor: cursorLocal, canvas: canvas, taken: taken)
        taken.append(CGRect(origin: spot, size: CGSize(width: w, height: h)))
        let (x, y) = (spot.x, spot.y)
        // Unfurls from the cursor tip: grows and settles down into place as it appears.
        let scale = 0.7 + 0.3 * visibility
        let rect = CGRect(x: x, y: y - 4 * (1 - visibility), width: w * scale, height: h * scale)
        let c = helper.color.rgb
        // A shade deeper than the cursor so white text keeps its contrast on every hue.
        let fill = Color(red: c.r * 0.84, green: c.g * 0.84, blue: c.b * 0.84)
        let capsule = Path(roundedRect: rect, cornerRadius: rect.height / 2, style: .continuous)

        context.drawLayer { layer in
            layer.opacity = visibility
            layer.drawLayer { shadowed in
                shadowed.addFilter(.shadow(color: .black.opacity(0.22), radius: 6, x: 0, y: 2))
                shadowed.fill(capsule, with: .color(fill))
            }
            layer.fill(capsule, with: .linearGradient(
                Gradient(colors: [.white.opacity(0.22), .white.opacity(0)]),
                startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.midY)))
            layer.stroke(
                Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: rect.height / 2, style: .continuous),
                with: .linearGradient(Gradient(colors: [.white.opacity(0.5), .white.opacity(0.12)]),
                                      startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)),
                lineWidth: 1
            )
            layer.draw(resolved, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
        }
    }

    /// Below-right of the tip by default; otherwise the first of below-left, above-right, above-left
    /// that keeps clear of labels and other tags (with a little air), clamped on screen.
    static func tagOrigin(size: CGSize, cursor c: CGPoint, canvas: CGSize, taken: [CGRect]) -> CGPoint {
        let candidates = [
            CGPoint(x: c.x + 12, y: c.y + 22),
            CGPoint(x: c.x - size.width - 4, y: c.y + 22),
            CGPoint(x: c.x + 12, y: c.y - size.height - 8),
            CGPoint(x: c.x - size.width - 4, y: c.y - size.height - 8)
        ].map { CGPoint(x: min(max(8, $0.x), canvas.width - size.width - 8),
                        y: min(max(8, $0.y), canvas.height - size.height - 8)) }
        return candidates.first { p in
            let r = CGRect(origin: p, size: size).insetBy(dx: -6, dy: -4)
            return !taken.contains { $0.intersects(r) }
        } ?? candidates[0]
    }
}

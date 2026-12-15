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

                ZStack(alignment: .topLeading) {
                    if !staticRender {
                        BehindWindowFrostBackdrop(
                            holes: holes.map { ($0.rect, $0.radius) },
                            opacity: maxE
                        )
                    }

                    // Pearl glass veil with inverted cutout holes
                    Canvas { ctx, canvasSize in
                        guard maxE > 0.01 else { return }
                        var cutout = Path(CGRect(origin: .zero, size: canvasSize))
                        for h in holes {
                            cutout.addRoundedRect(in: h.rect, cornerSize: CGSize(width: h.radius, height: h.radius), style: .continuous)
                        }
                        ctx.fill(
                            cutout,
                            with: .color(Color(red: 0.96, green: 0.97, blue: 1.0).opacity((staticRender ? 0.56 : 0.34) * maxE)),
                            style: FillStyle(eoFill: true)
                        )
                    }

                    // Luminous glass rims framing each clear aperture
                    ForEach(Array(holes.enumerated()), id: \.offset) { _, h in
                        let rimTint = h.color == .cobalt ? Color.white : h.color.swiftUIColor.opacity(0.65)
                        RoundedRectangle(cornerRadius: h.radius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(0.95), rimTint.opacity(0.45)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1.5
                            )
                            .frame(width: h.rect.width, height: h.rect.height)
                            .shadow(color: .black.opacity(0.18 * h.progress), radius: 14, y: 6)
                            .offset(x: h.rect.minX, y: h.rect.minY)
                            .opacity(h.progress)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

/// Real AppKit `NSVisualEffectView` with behind-window blending and a `CAShapeLayer` even-odd
/// cutout mask so the live macOS desktop blurs smoothly around crystal-clear spotlight holes.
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
    private let maskShape = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        maskShape.fillRule = .evenOdd
        layer?.mask = maskShape
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(holes: [(rect: CGRect, radius: CGFloat)], opacity: Double) {
        alphaValue = CGFloat(min(1, max(0, opacity)))
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }
        let path = CGMutablePath()
        path.addRect(b)
        for h in holes {
            let clampedRadius = min(h.radius, min(h.rect.width, h.rect.height) / 2)
            path.addRoundedRect(in: h.rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskShape.frame = b
        maskShape.path = path
        CATransaction.commit()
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
        context: inout GraphicsContext
    ) {
        let bounds = CGRect(origin: .zero, size: canvas).insetBy(dx: -80, dy: -80)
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

            let spawnPop = min(1, max(0, (now - helper.spawnedAtSec) / 0.16))
            let returnFade = helper.returningToOrb
                ? max(0, 1 - ((helper.returnStartedAtSec.map { now - $0 } ?? 0) / 0.30))
                : 1.0
            let scale = (0.45 + 0.55 * (1 - pow(1 - spawnPop, 3))) * (0.55 + 0.45 * returnFade)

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
                drawTag(helper: helper, at: local, visibility: tagVis, canvas: canvas, context: &context)
            }
        }
    }

    private static func drawTag(
        helper: HelperCursorState,
        at cursorLocal: CGPoint,
        visibility: Double,
        canvas: CGSize,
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
        )
        let textSize = resolved.measure(in: CGSize(width: 180, height: 22))
        let h: CGFloat = 22
        let w = max(44, textSize.width + 26)
        let x = min(max(8, cursorLocal.x + 12), canvas.width - w - 8)
        let y = min(max(8, cursorLocal.y + 22), canvas.height - h - 8)
        let scale = 0.65 + 0.35 * visibility
        let rect = CGRect(x: x, y: y, width: w * scale, height: h * scale)
        let tagColor = helper.color.swiftUIColor

        context.drawLayer { layer in
            layer.opacity = visibility
            layer.drawLayer { shadowed in
                shadowed.addFilter(.shadow(color: tagColor.opacity(0.42), radius: 8, x: 0, y: 3))
                shadowed.fill(Path(roundedRect: rect, cornerRadius: rect.height / 2, style: .continuous), with: .color(tagColor))
            }
            layer.stroke(
                Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: rect.height / 2, style: .continuous),
                with: .color(.white.opacity(0.32)),
                lineWidth: 0.8
            )
            let dotR: CGFloat = 2.5 * scale
            let dotC = CGPoint(x: rect.minX + 10 * scale, y: rect.midY)
            layer.fill(
                Path(ellipseIn: CGRect(x: dotC.x - dotR, y: dotC.y - dotR, width: dotR * 2, height: dotR * 2)),
                with: .color(.white.opacity(0.95))
            )
            layer.draw(resolved, at: CGPoint(x: rect.minX + 17 * scale, y: rect.midY), anchor: .leading)
        }
    }
}

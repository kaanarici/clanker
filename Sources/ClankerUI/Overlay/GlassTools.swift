import AppKit
import ClankerCore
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
/// Only the main agent fogs the screen: the user's attention is its to direct. A helper's
/// spotlight is just its tinted rim, so it never blurs what the main agent is showing.
struct FrostSpotlightLayer: View {
    let frosts: [FrostSpotlightState]
    let stageOriginCG: CGPoint
    let timestampSec: Double
    let reduceMotion: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let displayRect = CGRect(origin: stageOriginCG, size: size)
            let visible = frosts.filter { displayRect.intersects($0.targetRectCG) }
            if !visible.isEmpty {
                let holes = visible.map { f -> (rect: CGRect, radius: CGFloat, progress: Double, color: Color, fogs: Bool) in
                    let e = f.irisProgress(at: timestampSec, reduceMotion: reduceMotion)
                    let local = CGRect(
                        x: f.targetRectCG.minX - stageOriginCG.x,
                        y: f.targetRectCG.minY - stageOriginCG.y,
                        width: f.targetRectCG.width,
                        height: f.targetRectCG.height
                    )
                    let fogs = f.ownerID == nil
                    // Main irises in from the whole display; a helper's rim settles in from just outside.
                    let full = fogs ? CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40) : local.insetBy(dx: -28, dy: -28)
                    let target = local.insetBy(dx: -8, dy: -8)
                    let hole = CGRect(
                        x: full.minX + (target.minX - full.minX) * e,
                        y: full.minY + (target.minY - full.minY) * e,
                        width: max(8, full.width + (target.width - full.width) * e),
                        height: max(8, full.height + (target.height - full.height) * e)
                    )
                    // Concentric with the target: a pill stays a pill, a panel gets a soft corner.
                    let radius = max(0, min(hole.height / 2, hole.width / 2, f.cornerRadius ?? 24)) * CGFloat(0.4 + 0.6 * e)
                    return (hole, radius, e, f.colorHex.map { LiveVisualTokens.color(fromHex: $0) } ?? f.accentColor.swiftUIColor, fogs)
                }
                let fogHoles = holes.filter(\.fogs)
                let maxE = fogHoles.map(\.progress).max() ?? 0
                let dark = colorScheme == .dark

                ZStack(alignment: .topLeading) {
                    if !fogHoles.isEmpty {
                        BehindWindowFrostBackdrop(
                            holes: fogHoles.map { ($0.rect, $0.radius) },
                            opacity: maxE
                        )
                    }

                    // Veil over the blur: punch out the true union of every aperture with destinationOut
                    // so overlapping frost spotlights stay crystal clear instead of inverting back to tinted.
                    Canvas { ctx, canvasSize in
                        guard maxE > 0.01 else { return }
                        let veil = dark
                            ? Color(red: 0.02, green: 0.03, blue: 0.06).opacity(0.30 * maxE)
                            : Color(red: 0.95, green: 0.96, blue: 0.99).opacity(0.30 * maxE)
                        ctx.drawLayer { layer in
                            layer.fill(Path(CGRect(origin: .zero, size: canvasSize)), with: .color(veil))
                            layer.blendMode = .destinationOut
                            for h in fogHoles {
                                layer.fill(
                                    Path(roundedRect: h.rect, cornerRadius: h.radius, style: .continuous),
                                    with: .color(.black)
                                )
                            }
                        }
                    }

                    // Glass rim around each clear aperture: one even accent line with a specular top
                    // hairline, a soft accent bloom, and a faint dark hairline so it reads on white apps.
                    ForEach(Array(holes.enumerated()), id: \.offset) { _, h in
                        let accent = h.color
                        let shape = RoundedRectangle(cornerRadius: h.radius, style: .continuous)
                        ZStack {
                            shape.stroke(.black.opacity(dark ? 0.35 : 0.08), lineWidth: 2.5)
                            shape.strokeBorder(accent.opacity(h.fogs ? 0.75 : 0.95), lineWidth: h.fogs ? 1.5 : 2)
                            shape.inset(by: 1.5).strokeBorder(
                                LinearGradient(colors: [.white.opacity(dark ? 0.55 : 0.9), .white.opacity(0)],
                                               startPoint: .top, endPoint: .center),
                                lineWidth: 1
                            )
                        }
                        .frame(width: h.rect.width, height: h.rect.height)
                        .shadow(color: accent.opacity((h.fogs ? 0.35 : 0.5) * h.progress), radius: h.fogs ? 14 : 10)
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

final class MaskedFrostEffectView: NSVisualEffectView {
    private var lastKey: [CGFloat] = []
    private var holes: [(rect: CGRect, radius: CGFloat)] = []
    private var requestedOpacity: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .fullScreenUI
        blendingMode = .behindWindow
        state = .active
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        update(holes: holes, opacity: Double(requestedOpacity))
    }

    func update(holes: [(rect: CGRect, radius: CGFloat)], opacity: Double) {
        self.holes = holes
        let clamped = CGFloat(min(1, max(0, opacity)))
        requestedOpacity = clamped
        guard clamped > 0.001 else {
            alphaValue = 0
            return
        }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else {
            // Never reveal an unmasked blur before the first layout gives valid bounds.
            alphaValue = 0
            return
        }
        let key = [size.width.rounded(), size.height.rounded()] + holes.flatMap {
            [$0.rect.minX.rounded(), $0.rect.minY.rounded(), $0.rect.width.rounded(), $0.rect.height.rounded(), max(0, $0.radius).rounded()]
        }
        if key != lastKey || maskImage == nil {
            lastKey = key
            // Render the behind-window blur mask at 1x points (not Retina 2x/3x) to avoid
            // multi-megapixel CPU rasterization on every iris frame; Gaussian blur softens edges anyway.
            let pxW = max(1, Int(size.width.rounded(.up)))
            let pxH = max(1, Int(size.height.rounded(.up)))
            if let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) {
                rep.size = size
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    ctx.cgContext.translateBy(x: 0, y: size.height)
                    ctx.cgContext.scaleBy(x: 1, y: -1)
                    NSColor.black.setFill()
                    CGRect(origin: .zero, size: size).fill()
                    ctx.compositingOperation = .clear
                    for h in holes {
                        let r = max(0, min(h.radius, min(h.rect.width, h.rect.height) / 2))
                        NSBezierPath(roundedRect: h.rect, xRadius: r, yRadius: r).fill()
                    }
                    NSGraphicsContext.restoreGraphicsState()
                    let img = NSImage(size: size)
                    img.addRepresentation(rep)
                    maskImage = img
                }
            }
        }
        alphaValue = clamped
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
        reduceMotion: Bool = false,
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
            let scale: Double
            if reduceMotion {
                scale = 1.0
            } else {
                let flick = 1 + 2.2 * pow(spawnPop - 1, 3) + 1.2 * pow(spawnPop - 1, 2)
                scale = (0.4 + 0.6 * flick) * (0.35 + 0.65 * returnFade * returnFade)
            }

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

    /// Below-right of the tip by default; otherwise steps clear of labels, confirms, and other tags
    /// (first trying nearby corners, then stepping just outside any blocking rect), clamped on screen.
    static func tagOrigin(size: CGSize, cursor c: CGPoint, canvas: CGSize, taken: [CGRect]) -> CGPoint {
        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(8, p.x), max(8, canvas.width - size.width - 8)),
                    y: min(max(8, p.y), max(8, canvas.height - size.height - 8)))
        }
        func clear(_ p: CGPoint) -> Bool {
            let r = CGRect(origin: p, size: size).insetBy(dx: -6, dy: -4)
            return !taken.contains { $0.intersects(r) }
        }
        let primary = [
            CGPoint(x: c.x + 12, y: c.y + 22),
            CGPoint(x: c.x - size.width - 4, y: c.y + 22),
            CGPoint(x: c.x + 12, y: c.y - size.height - 8),
            CGPoint(x: c.x - size.width - 4, y: c.y - size.height - 8)
        ].map(clamp)
        if let hit = primary.first(where: clear) { return hit }

        // Cursor sits inside a larger obstacle (e.g. confirm well + hint): step cleanly outside its union.
        let blocking = taken.filter { $0.intersects(CGRect(origin: primary[0], size: size).insetBy(dx: -40, dy: -40)) }
        if let first = blocking.first {
            let hull = blocking.dropFirst().reduce(first) { $0.union($1) }
            let outside = [
                CGPoint(x: c.x - size.width / 2, y: hull.minY - size.height - 10),
                CGPoint(x: hull.maxX + 10, y: c.y - size.height / 2),
                CGPoint(x: hull.minX - size.width - 10, y: c.y - size.height / 2),
                CGPoint(x: c.x - size.width / 2, y: hull.maxY + 10)
            ].map(clamp)
            if let hit = outside.first(where: clear) { return hit }
        }
        return primary[0]
    }
}

import AppKit
import SwiftUI

/// How the Dock tile's orb becomes the composer and goes back, as functions of the flight's progress alone
/// (0 in the tile, 1 open), so a reversal retraces itself and no step can jump.
///
/// Leaving and landing, the orb is the tile's own picture of it. Voice, the live orb takes over from that
/// picture on the way. Typed, one piece of glass under the picture widens into the bar while the picture's
/// colour spreads and drains into it, and the words come into focus last.
enum OrbFlight {
    static func ramp(_ x: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
        let t = min(1, max(0, (x - from) / (to - from)))
        return t * t * (3 - 2 * t)
    }

    /// The tile's picture: all there is at the Dock.
    static func picture(_ p: CGFloat, typed: Bool) -> CGFloat { typed ? 1 - ramp(widen(p), 0.3, 1) : 1 - ramp(p, 0.2, 0.42) }
    /// The live orb comes in under the picture, so the two never thin out together.
    static func live(_ p: CGFloat) -> CGFloat { ramp(p, 0.06, 0.2) }
    /// The bar's glass, first under the picture and the size of its sphere.
    static func glass(_ p: CGFloat) -> CGFloat { ramp(p, 0.06, 0.3) }
    /// The glass from the sphere (0) to the bar (1).
    static func widen(_ p: CGFloat) -> CGFloat { ramp(p, 0.34, 0.96) }
    static func words(_ p: CGFloat) -> CGFloat { ramp(p, 0.72, 0.98) }

    /// The sphere drawn inside the orb's frame: the shader leaves a small margin round it.
    static let sphere = ComposerPanelController.orbSize / 1.06
}

/// The orb's glass opening into a bar round one fixed point, the orb's centre. Open, it is exactly the bar's
/// rounded rectangle; the layout is the bar's own size all along, so nothing inside reflows.
struct WideningOrb: InsettableShape {
    var open: CGFloat
    var radius: CGFloat
    /// The circle it opens from, and how far down the bar that circle's centre is.
    var diameter: CGFloat = OrbFlight.sphere
    var centre: CGFloat
    var inset: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(open, .init(radius, diameter)) }
        set { open = newValue.first; radius = newValue.second.first; diameter = newValue.second.second }
    }

    func inset(by amount: CGFloat) -> Self {
        var s = self
        s.inset += amount
        return s
    }

    func path(in rect: CGRect) -> Path {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * min(1, max(0, open)) }
        let w = mix(diameter, rect.width), h = mix(diameter, rect.height)
        let box = CGRect(x: rect.midX - w / 2, y: mix(rect.minY + centre, rect.midY) - h / 2, width: w, height: h)
            .insetBy(dx: inset, dy: inset)
        return RoundedRectangle(cornerRadius: mix(diameter / 2, radius) - inset, style: open < 1 ? .circular : .continuous).path(in: box)
    }
}

/// The orb cut out of the icon the Dock is showing, at the size and pixels the Dock shows it.
package struct TileArt: Equatable {
    package let image: CGImage
    /// The icon's side in points.
    package let side: CGFloat
}

/// The orb's picture with its centre on the view's, at an exact fraction of a pixel: SwiftUI would round it to
/// whole pixels, and the last frame would sit up to half a pixel off the Dock's.
struct TilePicture: NSViewRepresentable {
    let art: TileArt
    let scale: CGFloat
    let nudge: CGSize

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(CALayer())
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let picture = view.layer?.sublayers?.first else { return }
        let side = art.side * scale, middle = ComposerPanelController.orbSize / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = art.image
        // The view's y runs up, the nudge's down.
        picture.frame = CGRect(x: middle + nudge.width - side / 2, y: middle - nudge.height - side * DockGeometry.orbRise - side / 2,
                               width: side, height: side)
        CATransaction.commit()
    }
}

/// How long the cover stays: until the Dock has had time to redraw, measured by the Dock itself. It answers our
/// questions about the tile on the same thread that draws the icon, so a Dock that is starved of processor or
/// memory answers late, and the cover waits for it. The cover shows what the Dock is about to, so staying costs nothing.
struct DockHold {
    static let least = 1.0, answersNeeded = 12, most = 8.0
    let since: CFTimeInterval, answered: Int

    init(now: CFTimeInterval, answers: Int) {
        since = now
        answered = answers
    }

    func isOver(now: CFTimeInterval, answers: Int) -> Bool {
        let held = now - since
        return held > Self.most || held > Self.least && answers - answered >= Self.answersNeeded
    }
}

/// Covers the dimple for the moment the Dock takes to show a new icon: the empty dimple as the orb leaves,
/// the full one as it lands. Every icon is the same outside the dimple, so however late the Dock is, and
/// whichever icon is under the cover, nothing changes. It follows the tile and ignores the pointer.
@MainActor
package final class DockCover {
    /// The dimple with its lit lip, as a fraction of the icon.
    static let fraction: CGFloat = 340.0 / 512
    private lazy var window: NSPanel = {
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.hidesOnDeactivate = false
        w.animationBehavior = .none
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(dimple)
        w.contentView = view
        return w
    }()
    private let dimple: CALayer = {
        let l = CALayer()
        l.masksToBounds = true
        return l
    }()
    private(set) var isUp = false

    /// Shows `icon`'s dimple over the tile, in front of the composer when landing and behind it when leaving.
    func show(_ icon: TileArt, tile: CGRect, _ order: NSWindow.OrderingMode, _ composer: NSWindow) {
        window.level = composer.level
        window.sharingType = composer.sharingType
        dimple.contents = icon.image
        follow(tile, scale: composer.backingScaleFactor)
        window.order(order, relativeTo: composer.windowNumber)
        isUp = true
    }

    func follow(_ tile: CGRect, scale: CGFloat) {
        let icon = DockGeometry.iconRect(inTile: tile, scale: scale)
        window.setFrame(icon.insetBy(dx: -1, dy: -1).integral, display: false)
        Self.place(dimple, over: icon.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY), scale: scale)
    }

    /// The dimple's circle of the icon, laid exactly where the icon has it.
    package static func place(_ layer: CALayer, over icon: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = icon.width * fraction
        layer.contentsRect = CGRect(x: (1 - fraction) / 2, y: (1 - fraction) / 2, width: fraction, height: fraction)
        layer.contentsScale = scale
        layer.frame = CGRect(x: icon.midX - side / 2, y: icon.midY - side / 2, width: side, height: side)
        layer.cornerRadius = side / 2
        CATransaction.commit()
    }

    func hide() {
        guard isUp else { return }
        isUp = false
        window.orderOut(nil)
    }
}

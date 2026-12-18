import AppKit
import ClankerCore
import SwiftUI

/// Which edge the Dock is on and where the composer flies to, for any display arrangement.
/// All rects in AppKit global coordinates (origin bottom-left of the primary display).
enum DockGeometry {
    enum Edge: Equatable { case bottom, left, right }

    /// The Dock's side from its settings ("bottom", "left", "right").
    static func orientationSetting() -> Edge {
        switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") {
        case "left": return .left
        case "right": return .right
        default: return .bottom
        }
    }

    /// The edge of its display nearest to the tile.
    static func edge(ofTile tile: CGRect, screens: [CGRect]) -> Edge {
        let c = CGPoint(x: tile.midX, y: tile.midY)
        guard let screen = screens.first(where: { $0.contains(c) })
                ?? screens.min(by: { distance(c, $0) < distance(c, $1) }) else { return .bottom }
        let d: [(Edge, CGFloat)] = [(.bottom, c.y - screen.minY), (.left, c.x - screen.minX), (.right, screen.maxX - c.x)]
        return d.min { $0.1 < $1.1 }!.0
    }

    /// Without the tile: the middle of the Dock's edge on the display that holds it (the one whose
    /// usable area is inset on that side), or the pointer's display when the Dock hides itself.
    static func edgePoint(screens: [(frame: CGRect, visible: CGRect)], orientation: Edge, pointer: CGPoint) -> (point: CGPoint, edge: Edge) {
        func inset(_ s: (frame: CGRect, visible: CGRect)) -> CGFloat {
            switch orientation {
            case .bottom: return s.visible.minY - s.frame.minY
            case .left: return s.visible.minX - s.frame.minX
            case .right: return s.frame.maxX - s.visible.maxX
            }
        }
        let holder = screens.filter { inset($0) > 8 }.max { inset($0) < inset($1) }
            ?? screens.first { $0.frame.contains(pointer) } ?? screens.first
        guard let s = holder else { return (.zero, orientation) }
        let depth = max(inset(s), 8) / 2
        switch orientation {
        case .bottom: return (CGPoint(x: s.frame.midX, y: s.frame.minY + depth), .bottom)
        case .left: return (CGPoint(x: s.frame.minX + depth, y: s.frame.midY), .left)
        case .right: return (CGPoint(x: s.frame.maxX - depth, y: s.frame.midY), .right)
        }
    }

    /// AX reports a padded tile. The shelf inset is symmetric around the icon,
    /// including when magnified. The artwork centre is 2 px high in a 512 px asset.
    static func orbCenter(inTile tile: CGRect) -> CGPoint {
        CGPoint(x: tile.midX, y: tile.midY + min(tile.width, tile.height) * 2 / 512)
    }

    /// Scale factor that makes the Metal orb's visible glass sphere match the Dock icon's orb diameter 1:1.
    /// Accounts for the non-square AX tile and the 1.06 shader margin inside `OrbMetal.swift`.
    static func orbStartScale(forTile tile: CGRect, orbSize: CGFloat) -> CGFloat {
        let side = min(tile.width, tile.height)
        return (side * EmptyDockIconArt.orbFraction * 1.06) / max(1, orbSize)
    }

    /// The bend of the flight: out of the Dock's edge first, then across.
    static func control(from start: CGPoint, to end: CGPoint, edge: Edge) -> CGPoint {
        switch edge {
        // A gentle lean, not a hook: it leaves out of the Dock's edge and heads almost straight for its spot.
        case .bottom: return CGPoint(x: start.x + (end.x - start.x) * 0.3, y: start.y + (end.y - start.y) * 0.6)
        case .left, .right: return CGPoint(x: start.x + (end.x - start.x) * 0.6, y: start.y + (end.y - start.y) * 0.3)
        }
    }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }
}

/// Finds this app's Dock tile through the Dock's accessibility tree (needs Accessibility).
@MainActor
enum DockTileLocator {
    private static var tileItem: AXUIElement?
    private static var cached: (frame: CGRect, at: Date)?

    static func tileFrame(fresh: Bool = false) -> CGRect? {
        // Short cache: the Dock can move, magnify, or auto-hide at any time.
        if !fresh, let cached, Date().timeIntervalSince(cached.at) < 0.5 { return cached.frame }
        // A lookup can fail while the Dock is busy (for instance redrawing our icon); then the last
        // place the tile was found still holds, as long as it is on a display.
        let fallback = lastGood.flatMap { f in NSScreen.screens.contains { $0.frame.intersects(f) } ? f : nil }
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              let name = NSRunningApplication.current.localizedName
        else { return fallback }
        // Reuse the element, never its stale coordinates on a new flight. Reacquire
        // if the Dock restarted or this item was removed since the last click.
        func readFrame(_ item: AXUIElement) -> CGRect? {
            guard let position = point(item, kAXPositionAttribute), let size = sizeValue(item),
                  size.width > 0, size.height > 0, let primary = NSScreen.screens.first else { return nil }
            let frame = CGRect(x: position.x, y: primary.frame.maxY - position.y - size.height,
                               width: size.width, height: size.height)
            cached = (frame, Date())
            lastGood = frame
            tileItem = item
            return frame
        }
        if let item = tileItem, string(item, kAXTitleAttribute) == name, let frame = readFrame(item) { return frame }
        tileItem = nil
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        for list in children(of: app) {
            for item in children(of: list) where string(item, kAXTitleAttribute) == name {
                AXUIElementSetMessagingTimeout(item, 0.05)
                if let frame = readFrame(item) { return frame }
            }
        }
        return fallback
    }
    private static var lastGood: CGRect?

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &p) ? p : nil
    }

    private static func sizeValue(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &s) ? s : nil
    }
}

/// A single, time-based curve for both directions. Its derivative is
/// (1-t)^2 * (slope + (12 - 4*slope)*t), nonnegative for slopes in 0...4.
/// Carry a throw in the direction of travel and always arrive at rest.
struct DockFlight {
    let from, to, slope: CGFloat
    let duration: TimeInterval

    init(from: CGFloat, to: CGFloat, velocity: CGFloat) {
        self.from = from
        self.to = to
        let distance = abs(to - from)
        duration = (to == 1 ? 0.35 : 0.28) * min(1, sqrt(distance))
        slope = distance > 0 ? min(4, max(0, velocity * duration / (to - from))) : 0
    }

    func sample(at elapsed: TimeInterval) -> (progress: CGFloat, velocity: CGFloat) {
        guard duration > 0, elapsed < duration else { return (to, 0) }
        let t = max(0, elapsed / duration)
        let u = 1 - t
        let residual = u * u * u * (1 + (3 - slope) * t)
        let rate = u * u * (slope + (12 - 4 * slope) * t)
        return (to - (to - from) * residual, (to - from) * rate / duration)
    }
}

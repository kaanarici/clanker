import AppKit
import ClankerCore
import SwiftUI

/// The app icon's pearl-white tile drawn in SwiftUI (512 pt artwork, 412 pt tile).
/// The shipped icons are made in Icon Composer (Resources/AppIcon*.icon); this
/// is the fallback when the rendered empty icon isn't bundled.
package struct AppIconTile: View {
    package init() {}

    package var body: some View {
        let tile = RoundedRectangle(cornerRadius: 93, style: .continuous)
        tile
            .fill(LinearGradient(colors: [Color(white: 0.995), Color(red: 0.90, green: 0.94, blue: 0.99),
                                          Color(red: 0.80, green: 0.87, blue: 0.97)], startPoint: .top, endPoint: .bottom))
            .overlay {
                tile.strokeBorder(LinearGradient(colors: [.white, .white.opacity(0), Color(red: 0.55, green: 0.65, blue: 0.82).opacity(0.35)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 3)
            }
            .clipShape(tile)
            .shadow(color: .black.opacity(0.24), radius: 12, y: 8)
            .frame(width: 412, height: 412)
    }
}

/// The icon while the orb is out (fallback when the rendered images aren't bundled): the same tile with
/// a dimple where the orb sat, and a quiet chevron (the orb is out) or stop square (a task is running;
/// clicking the tile stops it).
package struct EmptyDockIconArt: View {
    /// The sphere's width as a fraction of the icon (561 of 1024 px on the rendered AppIcon.icon).
    /// The flying orb leaves the tile at exactly this size.
    static let orbFraction: CGFloat = 561.0 / 1024.0
    package static let orbDiameter: CGFloat = 512 * orbFraction
    /// The well is about 3.5% wider than the orb: a thin, just-visible rim round it.
    static let wellDiameter: CGFloat = orbDiameter * 1.035
    var running = false

    package init(running: Bool = false) { self.running = running }

    package var body: some View {
        let ink = Color(red: 0.36, green: 0.43, blue: 0.58)
        ZStack {
            AppIconTile()
            Circle()
                .fill(Color(red: 0.84, green: 0.87, blue: 0.93))
                .overlay {
                    // Pressed in: a soft shadow all the way round the wall, a little deeper at the top.
                    Circle().strokeBorder(LinearGradient(colors: [.black.opacity(0.24), .black.opacity(0.12)],
                                                         startPoint: .top, endPoint: .bottom), lineWidth: 14)
                        .blur(radius: 10)
                }
                .clipShape(Circle())
                .frame(width: Self.wellDiameter, height: Self.wellDiameter)
            if running {
                let side = Self.wellDiameter * 0.19
                RoundedRectangle(cornerRadius: side * 0.23, style: .continuous).fill(ink).frame(width: side, height: side)
            } else {
                Image(systemName: "chevron.down").font(.system(size: Self.wellDiameter * 0.22, weight: .semibold))
                    .foregroundStyle(ink)
            }
        }
        .offset(y: -4)
        .frame(width: 512, height: 512)
    }
}

/// The user's icon style (System Settings > Appearance > Icon & widget style) as the name of a
/// rendition exported from Icon Composer: Default, Dark, ClearLight, ClearDark, or TintedLight/Dark-<hue>.
enum IconStyle {
    static func current(defaults: UserDefaults = .standard, darkMode: Bool) -> String {
        let theme = defaults.string(forKey: "AppleIconAppearanceTheme") ?? "RegularLight"
        let dark = theme.hasSuffix("Dark") || theme.hasSuffix("Automatic") && darkMode
        if theme.hasPrefix("Clear") { return dark ? "ClearDark" : "ClearLight" }
        if theme.hasPrefix("Tinted") {
            // A grey tint is monochrome: the clear rendering matches it best.
            guard let hue = tintHue(defaults) else { return dark ? "ClearDark" : "ClearLight" }
            return (dark ? "TintedDark-" : "TintedLight-") + String(hue)
        }
        return dark ? "Dark" : "Default"
    }

    /// The tint as one of the eight exported hues (0 red … 4 green, 5 blue, 6 purple, 7 pink), or nil for grey.
    static func tintHue(_ defaults: UserDefaults) -> Int? {
        let named: [String: Int] = ["Red": 0, "Orange": 1, "Yellow": 2, "Green": 4, "Blue": 5, "Purple": 6, "Pink": 7]
        let tint = defaults.string(forKey: "AppleIconAppearanceTintColor") ?? "Graphite"
        if let hue = named[tint] { return hue }
        guard tint == "Other",
              let parts = defaults.string(forKey: "AppleIconAppearanceCustomTintColor")?.split(separator: " ").compactMap({ Double($0) }),
              parts.count >= 3 else { return nil }
        let color = NSColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: 1)
        guard color.saturationComponent > 0.15 else { return nil }
        return Int((color.hueComponent * 8).rounded()) % 8
    }
}

/// What the Dock tile shows: the full icon while the orb is home; while it is out, the empty dimple with
/// a chevron, or a stop square during a task (clicking the tile then stops it). Every state is rendered
/// in each icon style (Resources/DockStates, made by scripts/icons), so the tile matches the user's Dock,
/// and every state has the same tile and dimple to the pixel.
@MainActor
package enum DockIcon {
    package enum State: String { case home, out, stop }

    private static var current: (state: State, style: String)?
    /// What the Dock was last told.
    static var told: State? { current?.state }
    private static var cache: [String: NSImage] = [:]
    /// Where the rendered states are, and the style to use instead of the person's (tests and the flight reel).
    package static var folder = Bundle.main.resourceURL?.appendingPathComponent("DockStates") {
        didSet { if folder != oldValue { cache = [:]; scaled = [:] } }
    }
    package static var forcedStyle: String?

    private static func image(_ state: State, _ style: String) -> NSImage? {
        let key = "\(state.rawValue)-\(style)"
        if let hit = cache[key] { return hit }
        let made = [key, "\(state.rawValue)-Default"]
            .lazy.compactMap { folder?.appendingPathComponent($0 + ".png") }.compactMap(NSImage.init(contentsOf:)).first ?? fallback(state)
        cache[key] = made
        return made
    }

    private static var style: String {
        forcedStyle ?? IconStyle.current(darkMode: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    private static var scaled: [String: CGImage] = [:]

    /// A state's picture at the tile's exact pixel size, scaled as finely as the Dock scales it.
    package static func art(_ state: State, side: CGFloat, scale: CGFloat) -> TileArt? {
        art(state.rawValue, side, scale) { px, style in
            image(state, style)?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { bitmap(px, drawing: $0)?.makeImage() }
        }
    }

    /// The orb cut out of the full icon at that same size: laid over the empty tile it gives the full one back.
    package static func orb(side: CGFloat, scale: CGFloat) -> TileArt? {
        guard folder.map({ FileManager.default.fileExists(atPath: $0.appendingPathComponent("home-Default.png").path) }) == true,
              let home = art(.home, side: side, scale: scale), let out = art(.out, side: side, scale: scale) else { return nil }
        return art("orb", side, scale) { px, _ in cutOut(home: home.image, out: out.image, px: px) }
    }

    private static func art(_ name: String, _ side: CGFloat, _ scale: CGFloat, make: (Int, String) -> CGImage?) -> TileArt? {
        let px = Int((side * scale).rounded()), style = style, key = "\(name)-\(style)-\(px)"
        if let hit = scaled[key] { return TileArt(image: hit, side: side) }
        guard px > 0, let made = make(px, style) else { return nil }
        // A magnifying Dock passes through many sizes; keep enough headroom for all icon styles.
        if scaled.count > 96 { scaled.removeAll() }
        scaled[key] = made
        return TileArt(image: made, side: side)
    }

    private static func bitmap(_ px: Int, drawing image: CGImage? = nil) -> CGContext? {
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.interpolationQuality = .high
        if let image { ctx?.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px)) }
        return ctx
    }

    /// Opaque across the sphere, so no glyph shows through it; around it, the least paint that turns the empty
    /// tile into the full one, which is the orb's shadow.
    static func cutOut(home: CGImage, out: CGImage, px: Int) -> CGImage? {
        guard let a = bitmap(px, drawing: home), let b = bitmap(px, drawing: out), let made = bitmap(px),
              let aData = a.data, let bData = b.data, let to = made.data else { return nil }
        let full = UnsafeRawPointer(aData), empty = UnsafeRawPointer(bData)
        let size = Double(px), half = size * 0.5
        let radius = size * EmptyDockIconArt.orbFraction * 0.5, rise = size * DockGeometry.orbRise
        let innerR = max(0.0, radius - 0.5), outerR = radius + 0.5
        let innerR2 = innerR * innerR, outerR2 = outerR * outerR
        let cy = half - rise
        for y in 0..<px {
            let dy = Double(y) + 0.5 - cy
            let dy2 = dy * dy
            let row = y * px
            for x in 0..<px {
                let p = row + x
                let i = p &* 4
                let dx = Double(x) + 0.5 - half
                let d2 = dx * dx + dy2
                if d2 <= innerR2 {
                    // Solid sphere interior: alpha = 1, RGB = full, A = 255.
                    to.storeBytes(of: full.load(fromByteOffset: i, as: UInt8.self), toByteOffset: i, as: UInt8.self)
                    to.storeBytes(of: full.load(fromByteOffset: i &+ 1, as: UInt8.self), toByteOffset: i &+ 1, as: UInt8.self)
                    to.storeBytes(of: full.load(fromByteOffset: i &+ 2, as: UInt8.self), toByteOffset: i &+ 2, as: UInt8.self)
                    to.storeBytes(of: UInt8(255), toByteOffset: i &+ 3, as: UInt8.self)
                    continue
                }
                if d2 >= outerR2 && full.load(fromByteOffset: i, as: UInt32.self) == empty.load(fromByteOffset: i, as: UInt32.self) {
                    // Identical pixel outside sphere anti-alias fringe: transparent (0,0,0,0).
                    to.storeBytes(of: UInt32(0), toByteOffset: i, as: UInt32.self)
                    continue
                }
                var alpha = d2 < outerR2 ? min(1.0, max(0.0, radius - sqrt(d2) + 0.5)) : 0.0
                let f0 = full.load(fromByteOffset: i, as: UInt8.self), e0 = empty.load(fromByteOffset: i, as: UInt8.self)
                let f1 = full.load(fromByteOffset: i &+ 1, as: UInt8.self), e1 = empty.load(fromByteOffset: i &+ 1, as: UInt8.self)
                let f2 = full.load(fromByteOffset: i &+ 2, as: UInt8.self), e2 = empty.load(fromByteOffset: i &+ 2, as: UInt8.self)
                if f0 != e0 {
                    let w = Double(f0), h = Double(e0)
                    alpha = max(alpha, w > h ? (w - h) / (255.0 - h) : (h - w) / h)
                }
                if f1 != e1 {
                    let w = Double(f1), h = Double(e1)
                    alpha = max(alpha, w > h ? (w - h) / (255.0 - h) : (h - w) / h)
                }
                if f2 != e2 {
                    let w = Double(f2), h = Double(e2)
                    alpha = max(alpha, w > h ? (w - h) / (255.0 - h) : (h - w) / h)
                }
                let aByte = UInt8((alpha * 255.0).rounded(.up))
                let inv = 1.0 - Double(aByte) / 255.0
                to.storeBytes(of: UInt8(min(255.0, max(0.0, (Double(f0) - inv * Double(e0)).rounded()))), toByteOffset: i, as: UInt8.self)
                to.storeBytes(of: UInt8(min(255.0, max(0.0, (Double(f1) - inv * Double(e1)).rounded()))), toByteOffset: i &+ 1, as: UInt8.self)
                to.storeBytes(of: UInt8(min(255.0, max(0.0, (Double(f2) - inv * Double(e2)).rounded()))), toByteOffset: i &+ 2, as: UInt8.self)
                to.storeBytes(of: aByte, toByteOffset: i &+ 3, as: UInt8.self)
            }
        }
        return made.makeImage()
    }

    private static func fallback(_ state: State) -> NSImage? {
        if state == .home {
            return Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
        }
        let r = ImageRenderer(content: EmptyDockIconArt(running: state == .stop))
        r.scale = 2
        return r.nsImage
    }

    /// Switches in one step, the moment the orb leaves or lands. Every icon change is a round trip to the
    /// Dock, so a crossfade of many frames only made the tile lag behind the orb.
    static func set(_ state: State) {
        guard NSApp != nil else { return }   // no app (tests)
        let style = style
        guard current?.state != state || current?.style != style, let target = image(state, style) else { return }
        current = (state, style)
        NSApp.applicationIconImage = target
    }
}

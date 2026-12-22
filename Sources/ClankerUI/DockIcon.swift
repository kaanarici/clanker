import AppKit
import ClankerCore
import SwiftUI

/// The app icon's pearl-white tile drawn in SwiftUI (512 pt artwork, 412 pt tile).
/// The shipped icons are made in Icon Composer (Resources/AppIcon*.icon); this
/// is the fallback when the rendered empty icon isn't bundled.
struct AppIconTile: View {
    var body: some View {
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
struct EmptyDockIconArt: View {
    /// The sphere's width as a fraction of the icon (561 of 1024 px on the rendered AppIcon.icon).
    /// The flying orb leaves the tile at exactly this size.
    static let orbFraction: CGFloat = 561.0 / 1024.0
    static let orbDiameter: CGFloat = 512 * orbFraction
    /// The well is about 3.5% wider than the orb: a thin, just-visible rim round it.
    static let wellDiameter: CGFloat = orbDiameter * 1.035
    var running = false

    var body: some View {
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
enum DockIcon {
    enum State: String { case home, out, stop }

    private static var current: (state: State, style: String)?
    private static var cache: [String: NSImage] = [:]

    private static func image(_ state: State, _ style: String) -> NSImage? {
        let key = "\(state.rawValue)-\(style)"
        if let hit = cache[key] { return hit }
        let made = [key, "\(state.rawValue)-Default"].lazy
            .compactMap { Bundle.main.url(forResource: $0, withExtension: "png", subdirectory: "DockStates") }
            .compactMap(NSImage.init(contentsOf:)).first ?? fallback(state)
        cache[key] = made
        return made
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
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let style = IconStyle.current(darkMode: dark)
        guard current?.state != state || current?.style != style, let target = image(state, style) else { return }
        current = (state, style)
        NSApp.applicationIconImage = target
    }
}

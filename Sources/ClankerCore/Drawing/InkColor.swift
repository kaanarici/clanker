import Foundation

/// Colours as the agent writes them: #RGB, #RGBA, #RRGGBB, #RRGGBBAA (with or without #) or a
/// common name, normalised to upper-case "#RRGGBB" or "#RRGGBBAA".
public enum InkColor {
    /// The system palette, so "red" looks like the red used everywhere else on the Mac.
    public static let named: [String: String] = [
        "red": "#FF3B30", "orange": "#FF9500", "yellow": "#FFD60A", "green": "#34C759", "mint": "#00C7BE",
        "teal": "#30B0C7", "cyan": "#32ADE6", "blue": "#007AFF", "indigo": "#5856D6", "purple": "#AF52DE",
        "pink": "#FF2D55", "magenta": "#FF00FF", "brown": "#A2845E", "white": "#FFFFFF", "black": "#000000",
        "gray": "#8E8E93", "grey": "#8E8E93", "clear": "#00000000", "transparent": "#00000000"
    ]

    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hex = named[s] { return hex }
        var digits = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard !digits.isEmpty, digits.allSatisfy(\.isHexDigit) else { return nil }
        if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8 else { return nil }
        return "#" + digits.uppercased()
    }

    /// WCAG relative luminance (alpha ignored); nil for an unreadable colour.
    public static func relativeLuminance(_ hex: String) -> Double? {
        guard let c = rgba(hex) else { return nil }
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    /// WCAG contrast ratio between two colours, 1...21.
    public static func contrast(_ a: String, _ b: String) -> Double {
        let la = relativeLuminance(a) ?? 1, lb = relativeLuminance(b) ?? 1
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Red, green, blue and alpha, each 0...1.
    public static func rgba(_ hex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        guard let n = normalize(hex), let v = UInt64(n.dropFirst(), radix: 16) else { return nil }
        let hasAlpha = n.count == 9
        let rgb = hasAlpha ? v >> 8 : v
        return (Double((rgb >> 16) & 0xFF) / 255, Double((rgb >> 8) & 0xFF) / 255, Double(rgb & 0xFF) / 255,
                hasAlpha ? Double(v & 0xFF) / 255 : 1)
    }
}

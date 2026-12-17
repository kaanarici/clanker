import CoreGraphics
import Foundation

// MARK: - Frost Spotlight State

/// An inverse spotlight: the rest of the display frosts over while a crystal-clear window
/// irises onto `targetRectCG` with a luminous glass rim.
public struct FrostSpotlightState: Equatable, Identifiable, Sendable {
    public let id: String
    public var targetRectCG: CGRect
    public var createdAtSec: Double
    public var isCancelled: Bool
    public var cancelFade: CGFloat
    public var ownerID: String?
    public var accentColor: AgentColor
    /// Rim colour and corner radius the agent asked for; nil uses its identity colour and a soft corner.
    public var colorHex: String? = nil
    public var cornerRadius: CGFloat? = nil

    public init(
        id: String,
        targetRectCG: CGRect,
        createdAtSec: Double,
        isCancelled: Bool = false,
        cancelFade: CGFloat = 1.0,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) {
        self.id = id
        self.targetRectCG = targetRectCG
        self.createdAtSec = createdAtSec
        self.isCancelled = isCancelled
        self.cancelFade = cancelFade
        self.ownerID = ownerID
        self.accentColor = accentColor
    }

    /// Cubic ease-out iris progress (0 = full screen, 1 = focused around targetRectCG).
    public func irisProgress(at nowSec: Double, reduceMotion: Bool = false) -> Double {
        if reduceMotion { return Double(cancelFade) }
        let t = min(1, max(0, (nowSec - createdAtSec) / 0.38))
        let eased = 1 - pow(1 - t, 3)
        return eased * Double(cancelFade)
    }
}

// MARK: - Typed Widget Blocks

public struct WidgetChartPoint: Equatable, Codable, Sendable {
    public var x: String
    public var y: Double

    public init(x: String, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct WidgetChartFormula: Equatable, Codable, Sendable {
    public var minX: Double
    public var maxX: Double
    public var steps: Int
    public var expr: String
    public var baselineExpr: String?
    public var xPrefix: String?
    public var xSuffix: String?

    public init(
        minX: Double = 0,
        maxX: Double = 20,
        steps: Int = 20,
        expr: String,
        baselineExpr: String? = nil,
        xPrefix: String? = nil,
        xSuffix: String? = nil
    ) {
        self.minX = minX
        self.maxX = maxX
        self.steps = max(2, min(60, steps))
        self.expr = expr
        self.baselineExpr = baselineExpr
        self.xPrefix = xPrefix
        self.xSuffix = xSuffix
    }
}

public struct WidgetChecklistItem: Equatable, Codable, Identifiable, Sendable {
    public var id: String
    public var text: String
    public var done: Bool

    public init(id: String, text: String, done: Bool = false) {
        self.id = id
        self.text = text
        self.done = done
    }
}

public struct WidgetActionButton: Equatable, Codable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var prominent: Bool

    public init(id: String, label: String, prominent: Bool = false) {
        self.id = id
        self.label = label
        self.prominent = prominent
    }
}

/// Typed native SwiftUI blocks streamed directly into real macOS controls (Slider, Toggle,
/// Picker, Swift Charts, buttons, checklists), with an optional sandboxed HTML/SVG canvas
/// escape hatch when custom interactive graphics are needed.
public enum WidgetBlock: Equatable, Codable, Sendable {
    case metric(label: String, value: String, expr: String?, format: String?, badge: String?, badgeExpr: String?, badgeFormat: String?)
    case chart(style: String, points: [WidgetChartPoint], formula: WidgetChartFormula?, height: Double?)
    case slider(id: String, label: String, min: Double, max: Double, step: Double?, value: Double, format: String?)
    case toggle(id: String, label: String, value: Bool)
    case picker(id: String, label: String?, options: [String], value: String)
    case checklist(items: [WidgetChecklistItem])
    case text(body: String, icon: String?)
    case actions(buttons: [WidgetActionButton])
    case html(source: String, height: Double?)

    /// Parses one JSON object emitted by Terra into a typed native SwiftUI block.
    /// Forgiving on key aliases (`kind`/`type`, `text`/`body`/`content`, `label`/`title`, string-array items)
    /// so model variations always render real native UI instead of stalling on a loading skeleton.
    public static func decode(from dict: [String: Any]) -> WidgetBlock? {
        let kind = ((dict["kind"] as? String) ?? (dict["type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        func num(_ k: String) -> Double? {
            if let n = dict[k] as? NSNumber { return n.doubleValue }
            if let s = dict[k] as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        }
        func str(_ k: String) -> String? {
            if let s = (dict[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
            if let n = dict[k] as? NSNumber { return n.stringValue }
            return nil
        }
        func parseChecklistItems(_ rawAny: Any?) -> [WidgetChecklistItem] {
            if let rawObjs = rawAny as? [[String: Any]] {
                return rawObjs.enumerated().compactMap { i, item in
                    let text = ((item["text"] as? String) ?? (item["label"] as? String) ?? (item["title"] as? String) ?? (item["name"] as? String))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !text.isEmpty else { return nil }
                    let done = (item["done"] as? Bool) ?? (item["checked"] as? Bool) ?? (item["completed"] as? Bool) ?? false
                    return WidgetChecklistItem(id: (item["id"] as? String) ?? "item-\(i)", text: text, done: done)
                }
            }
            if let rawStrings = rawAny as? [String] {
                return rawStrings.enumerated().compactMap { i, raw in
                    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return WidgetChecklistItem(id: "item-\(i)", text: text, done: false)
                }
            }
            return []
        }

        switch kind {
        case "metric", "stat", "kpi":
            let label = str("label") ?? str("title") ?? str("name") ?? ""
            let value = str("value") ?? str("text") ?? ""
            let expr = str("expr")
            guard !label.isEmpty || !value.isEmpty || expr != nil else { return nil }
            return .metric(
                label: label,
                value: value,
                expr: expr,
                format: str("format"),
                badge: str("badge") ?? str("delta") ?? str("change"),
                badgeExpr: str("badge_expr") ?? str("badgeExpr"),
                badgeFormat: str("badge_format") ?? str("badgeFormat")
            )
        case "chart", "graph":
            let style = str("style") ?? "area"
            let rawPts = (dict["points"] as? [[String: Any]]) ?? (dict["data"] as? [[String: Any]]) ?? []
            let pts = rawPts.compactMap { p -> WidgetChartPoint? in
                guard let y = (p["y"] as? NSNumber)?.doubleValue ?? (p["value"] as? NSNumber)?.doubleValue else { return nil }
                let x = (p["x"] as? String) ?? (p["label"] as? String) ?? (p["x"] as? NSNumber)?.stringValue ?? ""
                return WidgetChartPoint(x: x, y: y)
            }
            var formula: WidgetChartFormula?
            if let f = dict["formula"] as? [String: Any], let expr = (f["expr"] as? String), !expr.isEmpty {
                formula = WidgetChartFormula(
                    minX: (f["min_x"] as? NSNumber)?.doubleValue ?? (f["minX"] as? NSNumber)?.doubleValue ?? 0,
                    maxX: (f["max_x"] as? NSNumber)?.doubleValue ?? (f["maxX"] as? NSNumber)?.doubleValue ?? 20,
                    steps: (f["steps"] as? NSNumber)?.intValue ?? 20,
                    expr: expr,
                    baselineExpr: (f["baseline_expr"] as? String) ?? (f["baselineExpr"] as? String),
                    xPrefix: (f["x_prefix"] as? String) ?? (f["xPrefix"] as? String),
                    xSuffix: (f["x_suffix"] as? String) ?? (f["xSuffix"] as? String)
                )
            }
            guard !pts.isEmpty || formula != nil else { return nil }
            return .chart(style: style, points: pts, formula: formula, height: num("height"))
        case "slider", "range":
            guard let label = str("label") ?? str("title"),
                  let minV = num("min"), let maxV = num("max"), maxV > minV
            else { return nil }
            let id = str("id") ?? str("name") ?? label.lowercased().replacingOccurrences(of: " ", with: "_")
            let val = min(maxV, max(minV, num("value") ?? minV))
            return .slider(id: id, label: label, min: minV, max: maxV, step: num("step"), value: val, format: str("format"))
        case "toggle", "switch", "checkbox":
            guard let label = str("label") ?? str("title") else { return nil }
            let id = str("id") ?? str("name") ?? label.lowercased().replacingOccurrences(of: " ", with: "_")
            return .toggle(id: id, label: label, value: (dict["value"] as? Bool) ?? (dict["checked"] as? Bool) ?? false)
        case "picker", "segmented", "select":
            guard let opts = (dict["options"] as? [String]) ?? (dict["values"] as? [String]), !opts.isEmpty else { return nil }
            let label = str("label") ?? str("title")
            let id = str("id") ?? str("name") ?? (label ?? "picker").lowercased().replacingOccurrences(of: " ", with: "_")
            let index = (dict["value"] as? Int).flatMap { opts.indices.contains($0) ? $0 : nil }
            let val = index.map { opts[$0] } ?? str("value") ?? opts[0]
            return .picker(id: id, label: label, options: opts, value: opts.contains(val) ? val : opts[0])
        case "checklist", "list", "bullets", "tasks", "todo":
            let items = parseChecklistItems(dict["items"] ?? dict["tasks"] ?? dict["bullets"])
            guard !items.isEmpty else { return nil }
            return .checklist(items: items)
        case "text", "paragraph", "markdown", "summary", "note", "heading", "status":
            let body = str("text") ?? str("body") ?? str("content") ?? str("markdown") ?? str("description") ?? str("value") ?? str("title")
            guard let body else { return nil }
            return .text(body: body, icon: str("icon"))
        case "actions", "buttons":
            let raw = (dict["buttons"] as? [[String: Any]]) ?? (dict["actions"] as? [[String: Any]]) ?? (dict["items"] as? [[String: Any]]) ?? []
            let buttons = raw.enumerated().compactMap { i, b -> WidgetActionButton? in
                let label = ((b["label"] as? String) ?? (b["title"] as? String) ?? (b["text"] as? String))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !label.isEmpty else { return nil }
                let prominent = (b["prominent"] as? Bool) ?? (b["primary"] as? Bool) ?? false
                return WidgetActionButton(id: (b["id"] as? String) ?? "btn-\(i)", label: label, prominent: prominent)
            }
            guard !buttons.isEmpty else { return nil }
            return .actions(buttons: buttons)
        case "html":
            guard let source = dict["html"] as? String, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .html(source: source, height: num("height"))
        default:
            // Graceful fallback for any unexpected block kind that still carries readable content.
            let items = parseChecklistItems(dict["items"] ?? dict["tasks"] ?? dict["bullets"])
            if !items.isEmpty { return .checklist(items: items) }
            if let label = str("label") ?? str("title"), let value = str("value") {
                return .metric(label: label, value: value, expr: nil, format: nil, badge: str("badge"), badgeExpr: nil, badgeFormat: nil)
            }
            if let body = str("text") ?? str("body") ?? str("content") ?? str("description") ?? str("title") ?? str("value") {
                return .text(body: body, icon: str("icon"))
            }
            return nil
        }
    }
}

// MARK: - Lightweight Reactive Expression Evaluator (for Native SwiftUI Sliders & Charts)

/// Evaluates simple arithmetic expressions (`+ - * / ^ ( )`, variables, and `pow/sqrt/min/max/round/abs/sin/cos`)
/// so native SwiftUI sliders drive metrics and Swift Charts live at 120 Hz without a WebView.
public enum WidgetExpression {
    private enum Token {
        case number(Double), ident(String), op(Character), lparen, rparen, comma
    }

    public static func evaluate(_ input: String, env: [String: Double]) -> Double? {
        let tokens = tokenize(input)
        guard !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens, env: env)
        guard let value = parser.parseExpression(), parser.index == tokens.count, value.isFinite else { return nil }
        return value
    }

    /// Formats a computed number using compact descriptors (`currency`, `percent`, `integer`, `decimal`, or prefix/suffix like `"$%.0f"`).
    public static func format(_ value: Double, style: String?) -> String {
        switch style?.lowercased() {
        case "currency", "$":
            let f = NumberFormatter()
            f.numberStyle = .currency
            f.currencyCode = "USD"
            f.maximumFractionDigits = abs(value) >= 100 ? 0 : 2
            return f.string(from: NSNumber(value: value)) ?? String(format: "$%.0f", value)
        case "currency_delta":
            let sign = value >= 0 ? "+" : "-"
            let absV = abs(value)
            if absV >= 1_000_000 { return String(format: "%@$%.1fM", sign, absV / 1_000_000) }
            if absV >= 1_000 { return String(format: "%@$%.0fk", sign, absV / 1_000) }
            return String(format: "%@$%.0f", sign, absV)
        case "percent", "%":
            return String(format: "%.1f%%", value)
        case "integer", "int":
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.maximumFractionDigits = 0
            return f.string(from: NSNumber(value: value.rounded())) ?? String(format: "%.0f", value)
        case "decimal":
            return String(format: "%.2f", value)
        case let custom? where custom.contains("{v}"):
            let num = abs(value.rounded() - value) < 0.005 ? String(format: "%.0f", value) : String(format: "%.1f", value)
            return custom.replacingOccurrences(of: "{v}", with: num)
        default:
            if abs(value.rounded() - value) < 0.005 { return String(format: "%.0f", value) }
            return String(format: "%.1f", value)
        }
    }

    private static func tokenize(_ s: String) -> [Token] {
        var out: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isNumber || (c == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var j = i
                var seenDot = false
                while j < chars.count && (chars[j].isNumber || (chars[j] == "." && !seenDot)) {
                    if chars[j] == "." { seenDot = true }
                    j += 1
                }
                if let n = Double(String(chars[i..<j])) { out.append(.number(n)) }
                i = j
            } else if c.isLetter || c == "_" {
                var j = i
                while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") { j += 1 }
                out.append(.ident(String(chars[i..<j])))
                i = j
            } else if "+-*/^".contains(c) {
                out.append(.op(c)); i += 1
            } else if c == "(" {
                out.append(.lparen); i += 1
            } else if c == ")" {
                out.append(.rparen); i += 1
            } else if c == "," {
                out.append(.comma); i += 1
            } else {
                return []
            }
        }
        return out
    }

    private struct Parser {
        let tokens: [Token]
        let env: [String: Double]
        var index = 0

        mutating func parseExpression() -> Double? {
            guard var lhs = parseTerm() else { return nil }
            while index < tokens.count {
                if case .op(let op) = tokens[index], op == "+" || op == "-" {
                    index += 1
                    guard let rhs = parseTerm() else { return nil }
                    lhs = op == "+" ? lhs + rhs : lhs - rhs
                } else { break }
            }
            return lhs
        }

        mutating func parseTerm() -> Double? {
            guard var lhs = parsePower() else { return nil }
            while index < tokens.count {
                if case .op(let op) = tokens[index], op == "*" || op == "/" {
                    index += 1
                    guard let rhs = parsePower() else { return nil }
                    lhs = op == "*" ? lhs * rhs : (rhs == 0 ? 0 : lhs / rhs)
                } else { break }
            }
            return lhs
        }

        mutating func parsePower() -> Double? {
            guard var base = parseUnary() else { return nil }
            if index < tokens.count, case .op("^") = tokens[index] {
                index += 1
                guard let exp = parsePower() else { return nil }
                base = Foundation.pow(base, exp)
            }
            return base
        }

        mutating func parseUnary() -> Double? {
            if index < tokens.count, case .op(let op) = tokens[index], op == "-" || op == "+" {
                index += 1
                guard let v = parseUnary() else { return nil }
                return op == "-" ? -v : v
            }
            return parsePrimary()
        }

        mutating func parsePrimary() -> Double? {
            guard index < tokens.count else { return nil }
            switch tokens[index] {
            case .number(let n):
                index += 1
                return n
            case .ident(let name):
                index += 1
                if index < tokens.count, case .lparen = tokens[index] {
                    index += 1
                    var args: [Double] = []
                    if index < tokens.count, case .rparen = tokens[index] {
                        index += 1
                    } else {
                        while true {
                            guard let arg = parseExpression() else { return nil }
                            args.append(arg)
                            if index < tokens.count, case .comma = tokens[index] { index += 1; continue }
                            guard index < tokens.count, case .rparen = tokens[index] else { return nil }
                            index += 1
                            break
                        }
                    }
                    return callFunc(name.lowercased(), args: args)
                }
                return env[name] ?? env[name.lowercased()]
            case .lparen:
                index += 1
                guard let v = parseExpression(), index < tokens.count, case .rparen = tokens[index] else { return nil }
                index += 1
                return v
            default:
                return nil
            }
        }

        private func callFunc(_ name: String, args: [Double]) -> Double? {
            switch (name, args.count) {
            case ("pow", 2): return Foundation.pow(args[0], args[1])
            case ("min", 2): return Swift.min(args[0], args[1])
            case ("max", 2): return Swift.max(args[0], args[1])
            case ("sqrt", 1): return args[0] >= 0 ? Foundation.sqrt(args[0]) : 0
            case ("abs", 1): return Swift.abs(args[0])
            case ("round", 1): return args[0].rounded()
            case ("floor", 1): return Foundation.floor(args[0])
            case ("ceil", 1): return Foundation.ceil(args[0])
            case ("sin", 1): return Foundation.sin(args[0])
            case ("cos", 1): return Foundation.cos(args[0])
            default: return nil
            }
        }
    }
}

// MARK: - Interactive On-Screen Glass Widget State

public enum WidgetPhase: String, Codable, Equatable, Sendable {
    /// Streaming arguments from the model: shows a frosted Liquid Glass shimmer card (or blocks as they arrive).
    case building
    /// Widget is complete and live.
    case ready
    /// Fading out cleanly before panel teardown.
    case dismissing
}

public struct OverlayWidgetState: Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var blocks: [WidgetBlock]
    public var html: String
    public var anchorCG: CGPoint
    public var size: CGSize
    public var phase: WidgetPhase
    public var createdAtSec: Double
    public var readyAtSec: Double?
    public var buildingCallID: String?
    public var ownerID: String?
    public var accentColor: AgentColor
    public var pinned: Bool

    public static let minSize = CGSize(width: 240, height: 150)
    public static let maxSize = CGSize(width: 720, height: 600)
    public static let defaultSize = CGSize(width: 390, height: 300)

    public init(
        id: String,
        title: String,
        blocks: [WidgetBlock] = [],
        html: String = "",
        anchorCG: CGPoint,
        size: CGSize = OverlayWidgetState.defaultSize,
        phase: WidgetPhase = .building,
        createdAtSec: Double = LiveClock.monotonicSeconds(),
        readyAtSec: Double? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        pinned: Bool = false
    ) {
        self.id = id
        self.title = title
        self.blocks = blocks
        self.html = html
        self.anchorCG = anchorCG
        self.size = Self.clampedSize(size)
        self.phase = phase
        self.createdAtSec = createdAtSec
        self.readyAtSec = readyAtSec
        self.ownerID = ownerID
        self.accentColor = accentColor
        self.pinned = pinned
    }

    /// Estimate complete native rows once at commit. Long text and web content retain scrolling.
    public static func fittedSize(_ requested: CGSize, blocks: [WidgetBlock]) -> CGSize {
        let size = clampedSize(requested)
        guard !blocks.isEmpty else { return size }
        let compact = blocks.filter { if case .metric = $0 { return true }; return false }.count > 1
        var height = 32 + 12 * (blocks.count - 1)
        for block in blocks {
            switch block {
            case .metric: height += compact ? 24 : 51
            case .picker: height += 56
            case .toggle: height += 24
            case .slider: height += 48
            case .actions: height += 34
            case .checklist(let items): height += items.count * 26
            case .chart(let style, let points, let formula, let h):
                if ["horizontal", "bar", "horizontal_bar"].contains(style), (1...5).contains(points.count),
                   formula == nil, points.allSatisfy({ $0.y >= 0 }) {
                    height += points.count * 40
                } else {
                    height += Int(min(240, max(96, h ?? 128))) + 24
                }
            case .text(let body, _):
                let capacity = max(14, Int((size.width - 56) / 7))
                height += max(1, (body.count + capacity - 1) / capacity) * 19
            case .html: return size
            }
        }
        return clampedSize(CGSize(width: size.width, height: CGFloat(height)))
    }

    public static func clampedSize(_ raw: CGSize) -> CGSize {
        CGSize(
            width: min(maxSize.width, max(minSize.width, raw.width.isFinite ? raw.width : defaultSize.width)),
            height: min(maxSize.height, max(minSize.height, raw.height.isFinite ? raw.height : defaultSize.height))
        )
    }
}

// MARK: - Sandboxed Liquid Glass HTML Shell (Escape Hatch for Custom SVG/Canvas Graphics)

/// Wraps optional custom HTML/SVG/JS blocks in a strict-CSP, zero-network document styled to match
/// Computah Live's Liquid Glass design system.
public enum WidgetHTMLShell {
    public static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src -apple-system;"

    public static func sanitize(_ raw: String) -> String {
        var html = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"(?is)<iframe\b[^>]*>.*?</iframe>"#,
            #"(?is)<iframe\b[^>]*/>"#,
            #"(?is)<object\b[^>]*>.*?</object>"#,
            #"(?is)<embed\b[^>]*>"#,
            #"(?is)<script\b[^>]*\bsrc\s*=[^>]*>.*?</script>"#,
            #"(?is)<link\b[^>]*\bhref\s*=\s*['\"]?https?://[^>]*>"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(html.startIndex..<html.endIndex, in: html)
                html = regex.stringByReplacingMatches(in: html, range: range, withTemplate: "")
            }
        }
        return html
    }

    public static func wrap(html rawHTML: String, title: String, accentHex: String = AgentColor.cobalt.hex) -> String {
        let bodyContent = extractBody(from: sanitize(rawHTML))
        let safeAccent = accentHex.hasPrefix("#") ? accentHex : "#2B6AF5"
        let escapedTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
        <title>\(escapedTitle)</title>
        <style>
          :root {
            color-scheme: light dark;
            --cl-accent: \(safeAccent);
            --cl-ink: rgba(15, 20, 30, 0.92);
            --cl-muted: rgba(15, 20, 30, 0.56);
            --cl-surface: rgba(255, 255, 255, 0.52);
            --cl-surface-strong: rgba(255, 255, 255, 0.78);
            --cl-border: rgba(15, 23, 42, 0.11);
            --cl-track: rgba(15, 23, 42, 0.12);
            --cl-radius: 12px;
            --cl-font: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", system-ui, sans-serif;
            --cl-mono: ui-monospace, "SF Mono", Menlo, monospace;
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --cl-ink: rgba(248, 250, 252, 0.94);
              --cl-muted: rgba(226, 232, 240, 0.62);
              --cl-surface: rgba(255, 255, 255, 0.08);
              --cl-surface-strong: rgba(255, 255, 255, 0.14);
              --cl-border: rgba(255, 255, 255, 0.16);
              --cl-track: rgba(255, 255, 255, 0.18);
            }
          }
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: var(--cl-ink);
            font-family: var(--cl-font);
            font-size: 13.5px;
            line-height: 1.45;
            -webkit-font-smoothing: antialiased;
            font-variant-numeric: tabular-nums;
            overflow: auto;
          }
          body { padding: 10px 12px; }
          svg { max-width: 100%; height: auto; display: block; }
        </style>
        <script>
          window.computah = {
            send(payload) {
              try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.computah) {
                  window.webkit.messageHandlers.computah.postMessage(
                    typeof payload === 'string' ? payload : JSON.stringify(payload)
                  );
                }
              } catch (_) {}
            }
          };
        </script>
        </head>
        <body>
        \(bodyContent)
        </body>
        </html>
        """
    }

    private static func extractBody(from html: String) -> String {
        guard html.range(of: "<html", options: .caseInsensitive) != nil,
              let bodyOpen = html.range(of: #"<body\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]),
              let bodyClose = html.range(of: "</body>", options: [.caseInsensitive, .backwards]),
              bodyOpen.upperBound <= bodyClose.lowerBound
        else { return html }
        var styles = ""
        if let regex = try? NSRegularExpression(pattern: #"(?is)<style\b[^>]*>.*?</style>"#) {
            let headRange = NSRange(html.startIndex..<bodyOpen.lowerBound, in: html)
            for m in regex.matches(in: html, range: headRange) {
                if let r = Range(m.range, in: html) { styles += String(html[r]) + "\n" }
            }
        }
        return styles + String(html[bodyOpen.upperBound..<bodyClose.lowerBound])
    }
}

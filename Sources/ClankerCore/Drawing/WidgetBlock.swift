import CoreGraphics
import Foundation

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

    /// More rows, points or steps than this take seconds to lay out, and far more never finish.
    static let mostItems = 500, mostSteps = 2_000.0

    static func decode(all raw: [[String: Any]]) -> [WidgetBlock] {
        var room = 2_000
        return raw.prefix(mostItems).compactMap(decode(from:)).prefix { room -= $0.weight; return room >= 0 }
    }

    /// Roughly how long a block takes to lay out, counted in chart points.
    private var weight: Int {
        switch self {
        case .chart(_, let points, _, _): 60 + points.count
        case .checklist(let items): items.count
        case .actions(let buttons): buttons.count
        case .picker(_, _, let options, _): options.count
        case .slider(_, _, let min, let max, let step?, _, _): 1 + Int((max - min) / step / 10)
        case .html: 20
        default: 1
        }
    }

    /// Parses one JSON object emitted by Terra into a typed native SwiftUI block.
    /// Forgiving on key aliases (`kind`/`type`, `text`/`body`/`content`, `label`/`title`, string-array items)
    /// so model variations always render real native UI instead of stalling on a loading skeleton.
    public static func decode(from dict: [String: Any]) -> WidgetBlock? {
        let kind = ((dict["kind"] as? String) ?? (dict["type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        func num(_ k: String) -> Double? {
            let n = (dict[k] as? NSNumber)?.doubleValue ?? (dict[k] as? String).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return n?.within(WidgetExpression.largest)
        }
        func str(_ k: String) -> String? {
            if let s = (dict[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return String(s.prefix(20_000)) }
            if let n = dict[k] as? NSNumber { return n.stringValue }
            return nil
        }
        func parseChecklistItems(_ rawAny: Any?) -> [WidgetChecklistItem] {
            if let rawObjs = rawAny as? [[String: Any]] {
                return rawObjs.prefix(mostItems).enumerated().compactMap { i, item in
                    let text = ((item["text"] as? String) ?? (item["label"] as? String) ?? (item["title"] as? String) ?? (item["name"] as? String))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !text.isEmpty else { return nil }
                    let done = (item["done"] as? Bool) ?? (item["checked"] as? Bool) ?? (item["completed"] as? Bool) ?? false
                    return WidgetChecklistItem(id: (item["id"] as? String) ?? "item-\(i)", text: text, done: done)
                }
            }
            if let rawStrings = rawAny as? [String] {
                return rawStrings.prefix(mostItems).enumerated().compactMap { i, raw in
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
            let all = rawPts.compactMap { p -> WidgetChartPoint? in
                guard let y = (p["y"] as? NSNumber)?.doubleValue ?? (p["value"] as? NSNumber)?.doubleValue, y.within(WidgetExpression.largest) != nil else { return nil }
                let x = (p["x"] as? String) ?? (p["label"] as? String) ?? (p["x"] as? NSNumber)?.stringValue ?? ""
                return WidgetChartPoint(x: x, y: y)
            }
            let every = (all.count + mostItems - 1) / mostItems
            let pts = every > 1 ? stride(from: 0, to: all.count, by: every).map { all[$0] } : all
            var formula: WidgetChartFormula?
            if let f = dict["formula"] as? [String: Any], let expr = (f["expr"] as? String), !expr.isEmpty {
                // The axis is labelled in whole numbers.
                guard let minX = ((f["min_x"] ?? f["minX"]) as? NSNumber ?? 0).doubleValue.within(1e15),
                      let maxX = ((f["max_x"] ?? f["maxX"]) as? NSNumber ?? 20).doubleValue.within(1e15) else { return nil }
                formula = WidgetChartFormula(
                    minX: minX,
                    maxX: maxX,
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
            // A step longer than the slider ends the app, and it takes seconds to place ten thousand of them.
            let range = maxV - minV
            let step = num("step").flatMap { $0 > 0 && $0 <= range ? $0 * max(1, (range / $0 / mostSteps).rounded(.up)) : nil }
                .flatMap { $0 <= range ? $0 : nil }
            return .slider(id: id, label: label, min: minV, max: maxV, step: step, value: val, format: str("format"))
        case "toggle", "switch", "checkbox":
            guard let label = str("label") ?? str("title") else { return nil }
            let id = str("id") ?? str("name") ?? label.lowercased().replacingOccurrences(of: " ", with: "_")
            return .toggle(id: id, label: label, value: (dict["value"] as? Bool) ?? (dict["checked"] as? Bool) ?? false)
        case "picker", "segmented", "select":
            guard let rawOpts = (dict["options"] as? [String]) ?? (dict["values"] as? [String]), !rawOpts.isEmpty, rawOpts.count <= mostItems else { return nil }
            var seen = Set<String>()
            let opts = rawOpts.filter { seen.insert($0).inserted }
            guard !opts.isEmpty else { return nil }
            let label = str("label") ?? str("title")
            let id = str("id") ?? str("name") ?? (label ?? "picker").lowercased().replacingOccurrences(of: " ", with: "_")
            let index = (dict["value"] as? Int).flatMap { rawOpts.indices.contains($0) ? $0 : nil }
            let val = index.map { rawOpts[$0] } ?? str("value") ?? opts[0]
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
            let buttons = raw.prefix(mostItems).enumerated().compactMap { i, b -> WidgetActionButton? in
                let label = ((b["label"] as? String) ?? (b["title"] as? String) ?? (b["text"] as? String))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !label.isEmpty else { return nil }
                let prominent = (b["prominent"] as? Bool) ?? (b["primary"] as? Bool) ?? false
                return WidgetActionButton(id: (b["id"] as? String) ?? "btn-\(i)", label: label, prominent: prominent)
            }
            guard !buttons.isEmpty else { return nil }
            return .actions(buttons: buttons)
        case "html":
            let candidates = [dict["html"] as? String, dict["source"] as? String].compactMap { $0 }
            guard let source = candidates.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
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

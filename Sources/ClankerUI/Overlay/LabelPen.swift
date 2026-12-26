import AppKit
import ClankerCore
import SwiftUI

/// Draws labels: a glass pill centred on its point whose text appears in one soft left-to-right
/// sweep. A connector line is drawn only when the label names a target away from itself. Edits
/// ease from the old look to the new; dismissing fades and settles the pill.
enum LabelPen {
    struct Layout {
        let label: CalloutLabelState
        let lines: [Range<Int>]          // character ranges into the label text, one per wrapped line
        let lineWidths: [CGFloat]
        let fontSize: CGFloat
        let origin: CGPoint              // top-left of the pill, clamped on screen
        let lineHeight: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let singleLineHeight: CGFloat

        var fullSize: CGSize {
            CGSize(width: (lineWidths.max() ?? 0) + padX * 2,
                   height: CGFloat(max(1, lines.count)) * lineHeight + padY * 2)
        }
        var rect: CGRect { CGRect(origin: origin, size: fullSize) }
        var radius: CGFloat { min(label.cornerRadius ?? .infinity, min(fullSize.height, singleLineHeight) / 2) }
    }

    // MARK: Layout

    private static let availableFontFamilies = Set(NSFontManager.shared.availableFontFamilies)

    static func font(_ label: CalloutLabelState) -> Font {
        let weight: Font.Weight = switch label.weight {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
        // A requested installed font, or the system font.
        if let name = label.fontName,
           NSFont(name: name, size: label.fontSize) != nil || availableFontFamilies.contains(name) {
            return .custom(name, size: label.fontSize).weight(weight)
        }
        return .system(size: label.fontSize, weight: weight)
    }

    static func layout(_ label: CalloutLabelState, anchor: CGPoint, canvas: CGSize, context: GraphicsContext) -> Layout {
        let fs = label.fontSize
        let font = font(label)
        let chars = Array(label.fullText)
        let key = "\(label.weight.rawValue)|\(label.fontName ?? "")"
        let width: (Range<Int>) -> CGFloat = { range in
            range.isEmpty ? 0 : WidthCache.width(String(chars[range]), font: font, size: fs, key: key, context: context)
        }
        let maxWidth = min(OverlayStageEngine.labelWrapWidth(fontSize: fs), max(120, canvas.width - 80))
        let lines = wrap(chars, maxWidth: maxWidth, width: width)
        let lineWidths = lines.map { width($0) }

        let singleLineHeight = (fs * 1.9).rounded()
        let lineHeight = (fs * 1.32).rounded()
        let padY = (singleLineHeight - lineHeight) / 2
        let padX = fs * 0.95
        let full = CGSize(width: (lineWidths.max() ?? 0) + padX * 2, height: CGFloat(max(1, lines.count)) * lineHeight + padY * 2)
        let origin = placement(anchor: anchor, size: full, firstLineHeight: singleLineHeight, canvas: canvas)
            ?? CGPoint(x: anchor.x - full.width / 2, y: anchor.y - singleLineHeight / 2)
        return Layout(label: label, lines: lines, lineWidths: lineWidths, fontSize: fs, origin: origin,
                      lineHeight: lineHeight, padX: padX, padY: padY, singleLineHeight: singleLineHeight)
    }

    /// Greedy word wrap on character offsets. Honours explicit newlines and breaks a single word
    /// that is wider than a line by characters.
    static func wrap(_ chars: [Character], maxWidth: CGFloat, width: (Range<Int>) -> CGFloat) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        var i = 0
        let n = chars.count
        while i < n {
            let start = i
            var lastSpace: Int?
            var j = i
            var overflow = false
            while j < n, chars[j] != "\n" {
                if j > start, chars[j] != " ", width(start..<(j + 1)) > maxWidth { overflow = true; break }
                if chars[j] == " " { lastSpace = j }
                j += 1
            }
            if overflow {
                if let space = lastSpace, space > start {
                    lines.append(start..<space)
                    i = space + 1
                } else {
                    lines.append(start..<j)
                    i = j
                }
            } else {
                lines.append(start..<j)
                i = j + 1   // skip the newline (or end)
            }
        }
        return lines.isEmpty ? [0..<0] : lines
    }

    /// Where a label of `size` goes on this display's canvas, or nil when its anchor belongs to
    /// another display. Each display has its own overlay, so a label must only appear on the one
    /// that contains its anchor; there it is nudged fully on screen.
    static func placement(anchor: CGPoint, size: CGSize, firstLineHeight: CGFloat, canvas: CGSize) -> CGPoint? {
        guard CGRect(origin: .zero, size: canvas).contains(anchor) else { return nil }
        let margin: CGFloat = 8
        let x = min(max(margin, anchor.x - size.width / 2), max(margin, canvas.width - size.width - margin))
        let y = min(max(margin, anchor.y - firstLineHeight / 2), max(margin, canvas.height - size.height - margin))
        return CGPoint(x: x, y: y)
    }

    // MARK: Connector

    /// A target closer than this to the pill's edge is already plainly what the label is about.
    static let connectorMinReach: CGFloat = 16

    /// The connector from a pill to its target: it leaves the edge facing the target and bends in
    /// one quarter curve. Nil when there is no target or the target is on or right beside the pill.
    static func connector(from pill: CGRect, radius: CGFloat, to target: CGPoint?) -> Path? {
        guard let target, !pill.insetBy(dx: -connectorMinReach, dy: -connectorMinReach).contains(target) else { return nil }
        let attach: CGPoint
        if target.y > pill.maxY || target.y < pill.minY {
            attach = CGPoint(x: min(max(target.x, pill.minX + radius), pill.maxX - radius),
                             y: target.y > pill.maxY ? pill.maxY : pill.minY)
        } else {
            attach = CGPoint(x: target.x < pill.midX ? pill.minX : pill.maxX, y: pill.midY)
        }
        var path = Path()
        path.move(to: attach)
        path.addQuadCurve(to: target, control: CGPoint(x: target.x, y: attach.y))
        return path
    }

    // MARK: Drawing

    /// Draws the labels and returns the finished pills' rects (local) so they can be closed.
    @discardableResult
    static func draw(_ labels: [CalloutLabelState], now: Double, canvas: CGSize,
                     toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) -> [(id: String, rect: CGRect)] {
        let bounds = CGRect(origin: .zero, size: canvas)
        var finished: [(id: String, rect: CGRect)] = []
        for label in labels.sorted(by: { $0.createdAtSec < $1.createdAtSec })
        where label.platterRect == nil && !label.fullText.isEmpty && bounds.contains(toLocal(label.anchorCG)) {
            let rect = drawOne(label, now: now, canvas: canvas, toLocal: toLocal, context: &context)
            if !label.isCancelled, label.revealedCharacters >= label.fullText.count { finished.append((label.id, rect)) }
        }
        return finished
    }

    /// 0…1 through an edit's ease from the old look, or nil when there is nothing to animate.
    static func restyleProgress(_ label: CalloutLabelState, now: Double) -> Double? {
        guard let at = label.restyledAtSec, label.previousLook != nil, !label.writtenInstantly else { return nil }
        let t = (now - at) / OverlayStageEngine.labelRestyleSec
        return t < 1 ? ease(max(0, t)) : nil
    }

    /// The label part-way from its old look to its new one: place, size and opacity move together.
    /// Text, font and colours cross-fade in `drawOne`.
    static func blend(_ label: CalloutLabelState, t: Double) -> CalloutLabelState {
        guard let from = label.previousLook else { return label }
        var shown = label
        let k = CGFloat(t)
        shown.anchorCG = CGPoint(x: from.anchorCG.x + (label.anchorCG.x - from.anchorCG.x) * k,
                                 y: from.anchorCG.y + (label.anchorCG.y - from.anchorCG.y) * k)
        shown.baseOpacity = from.baseOpacity + (label.baseOpacity - from.baseOpacity) * k
        if from.text == label.fullText, from.fontName == label.fontName, from.weight == label.weight {
            shown.fontSize = from.fontSize + (label.fontSize - from.fontSize) * k
        }
        return shown
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        let k = CGFloat(t)
        return CGRect(x: a.minX + (b.minX - a.minX) * k, y: a.minY + (b.minY - a.minY) * k,
                      width: a.width + (b.width - a.width) * k, height: a.height + (b.height - a.height) * k)
    }

    private static func drawOne(_ label: CalloutLabelState, now: Double, canvas: CGSize,
                                toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) -> CGRect {
        let age = max(0, now - label.createdAtSec)
        let instant = label.writtenInstantly
        let edit = restyleProgress(label, now: now)

        // What is on screen now, and (mid-edit) what it was.
        let shown = edit.map { blend(label, t: $0) } ?? label
        var before: CalloutLabelState?
        if let edit, let from = label.previousLook, edit < 1 {
            var old = shown
            old.look = from
            old.anchorCG = shown.anchorCG
            old.baseOpacity = shown.baseOpacity
            if from.text == label.fullText, from.fontName == label.fontName, from.weight == label.weight { old.fontSize = shown.fontSize }
            before = old
        }
        let l = layout(shown, anchor: toLocal(shown.anchorCG), canvas: canvas, context: context)
        let lOld = before.map { layout($0, anchor: toLocal($0.anchorCG), canvas: canvas, context: context) }
        let t = edit ?? 1
        let pill = lOld.map { lerp($0.rect, l.rect, t) } ?? l.rect
        let radius = lOld.map { $0.radius + (l.radius - $0.radius) * CGFloat(t) } ?? l.radius

        // Appearing: the pill fades up from 96 % scale; dismissing: it fades and settles to 98 %.
        let appear = instant ? 1 : ease(age / 0.2)
        let fade = Double(label.opacity)
        let alpha = Double(shown.baseOpacity) * appear * fade
        let scale = CGFloat(0.96 + 0.04 * appear) * CGFloat(0.98 + 0.02 * fade)

        let colors = palette(shown), oldColors = before.map(palette)
        let mix = { (a: Color?, b: Color?) -> Color? in
            guard let b else { return a.map { $0.opacity(1 - t) } }
            guard let a else { return b.opacity(t) }
            return a.mix(with: b, by: t, in: .perceptual)
        }
        let pillFill = oldColors.map { mix($0.pill, colors.pill) } ?? colors.pill
        let ink = oldColors.map { $0.ink.mix(with: colors.ink, by: t, in: .perceptual) } ?? colors.ink
        // The line continues a dark pill in its own colour; from a light pill it takes the ink.
        let lineColor = oldColors.map { $0.line.mix(with: colors.line, by: t, in: .perceptual) } ?? colors.line

        context.drawLayer { layer in
            layer.opacity = alpha

            // Connector: grows out of the pill towards its target once the pill has landed, and
            // draws back into it as the label goes.
            let grow = instant ? 1 : ease((age - 0.14) / 0.24)
            let oldTarget = before?.tetherAnchorCG.map(toLocal), newTarget = shown.tetherAnchorCG.map(toLocal)
            let lines: [(Path, Double)] = {
                switch (oldTarget, newTarget) {
                case let (a?, b?) where edit != nil:
                    let k = CGFloat(t)
                    let p = CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
                    return connector(from: pill, radius: radius, to: p).map { [($0, 1)] } ?? []
                case let (a?, nil):
                    return connector(from: pill, radius: radius, to: a).map { [($0, 1 - t)] } ?? []
                case let (nil, b?) where edit != nil:
                    return connector(from: pill, radius: radius, to: b).map { [($0, t)] } ?? []
                default:
                    return connector(from: pill, radius: radius, to: newTarget).map { [($0, grow)] } ?? []
                }
            }()
            for (path, reach) in lines where reach > 0.01 {
                drawConnector(path, reach: reach * fade, ink: lineColor, context: &layer)
            }

            layer.translateBy(x: pill.midX, y: pill.midY)
            layer.scaleBy(x: scale, y: scale)
            layer.translateBy(x: -pill.midX, y: -pill.midY)

            if let fill = pillFill {
                drawPill(pill, radius: radius, fill: fill, light: colors.pillIsLight, context: &layer)
            }
            // Text stays inside its pill while the pill changes size.
            if pillFill != nil { layer.clip(to: Path(roundedRect: pill, cornerRadius: radius, style: .continuous)) }
            let reveal = instant ? 1 : OverlayStageEngine.labelRevealProgress(age: age, characters: label.fullText.count)
            if let lOld, let before, t < 1, before.fullText != label.fullText || before.fontName != label.fontName
                || before.weight != label.weight {
                // New words: the old ones fade out, then the new ones in, never both at once.
                drawText(lOld, at: pill.origin, ink: ink, halo: colors.halo, opacity: max(0, 1 - t / 0.45),
                         reveal: 1, context: &layer)
                drawText(l, at: pill.origin, ink: ink, halo: colors.halo, opacity: max(0, (t - 0.45) / 0.55),
                         reveal: 1, context: &layer)
            } else {
                drawText(l, at: pill.origin, ink: ink, halo: colors.halo, opacity: 1, reveal: reveal, context: &layer)
            }
        }
        return l.rect
    }

    /// A fine line in the label's ink over a soft contrasting underlay, ending in a small dot.
    /// The line stops this far short of its target, so it points at a control without covering its text.
    static let connectorStandoff: CGFloat = 10

    private static func drawConnector(_ path: Path, reach: Double, ink: Color, context: inout GraphicsContext) {
        // Approximate arc length from a few samples of the curve.
        let samples = (0...12).compactMap { path.trimmedPath(from: 0, to: Double($0) / 12).currentPoint }
        let length = zip(samples, samples.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let stop = length > connectorStandoff * 3 ? 1 - Double(connectorStandoff / length) : 1
        let line = path.trimmedPath(from: 0, to: reach * stop)
        let under = Color.black.opacity(0.22)
        context.stroke(line, with: .color(under), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
        context.stroke(line, with: .color(.white.opacity(0.55)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        context.stroke(line, with: .color(ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        guard reach > 0.85, let end = line.currentPoint else { return }
        let r = 3.25 * CGFloat(min(1, (reach - 0.85) / 0.15))
        let dot = Path(ellipseIn: CGRect(x: end.x - r, y: end.y - r, width: r * 2, height: r * 2))
        context.stroke(dot, with: .color(.white.opacity(0.85)), lineWidth: 2)
        context.fill(dot, with: .color(ink))
    }

    private static func drawPill(_ pill: CGRect, radius: CGFloat, fill: Color, light: Bool, context: inout GraphicsContext) {
        let shape = Path(roundedRect: pill, cornerRadius: radius, style: .continuous)
        context.drawLayer { shadowed in
            shadowed.addFilter(.shadow(color: .black.opacity(light ? 0.14 : 0.3), radius: 10, x: 0, y: 4))
            shadowed.addFilter(.shadow(color: .black.opacity(0.08), radius: 1, x: 0, y: 0.5))
            shadowed.fill(shape, with: .color(fill))
        }
        // A specular rim catching light from the top, and a hairline so a white pill keeps its
        // edge on a white window.
        context.stroke(shape, with: .linearGradient(
            Gradient(colors: [.white.opacity(light ? 0.95 : 0.32), .white.opacity(light ? 0.3 : 0.08)]),
            startPoint: CGPoint(x: pill.midX, y: pill.minY), endPoint: CGPoint(x: pill.midX, y: pill.maxY)), lineWidth: 1)
        if light {
            context.stroke(Path(roundedRect: pill.insetBy(dx: -0.5, dy: -0.5), cornerRadius: radius + 0.5, style: .continuous),
                           with: .color(.black.opacity(0.07)), lineWidth: 0.5)
        }
    }

    /// The text, line by line from `origin` (the pill's top-left). `reveal` (0…1) sweeps a soft
    /// edge across the lines in reading order.
    private static func drawText(_ l: Layout, at origin: CGPoint, ink: Color, halo: Color?, opacity: Double,
                                 reveal: Double, context: inout GraphicsContext) {
        guard opacity > 0.001, reveal > 0 else { return }
        let chars = Array(l.label.fullText)
        let font = font(l.label)
        let total = l.lineWidths.reduce(0, +)
        let feather = min(36, max(12, l.fontSize * 1.8))
        // The edge travels the total line length plus one feather, so the last glyph lands fully.
        var edge = CGFloat(reveal) * (total + feather)
        context.drawLayer { words in
            words.opacity = opacity
            if let halo {
                words.addFilter(.shadow(color: halo, radius: 0.8, x: 0, y: 0.5))
                words.addFilter(.shadow(color: halo.opacity(0.45), radius: 2.5, x: 0, y: 1))
            }
            for (i, range) in l.lines.enumerated() where !range.isEmpty {
                guard edge > 0 else { break }
                let x = origin.x + l.padX, y = origin.y + l.padY + CGFloat(i) * l.lineHeight + l.lineHeight / 2
                let text = words.resolve(Text(String(chars[range])).font(font).foregroundColor(ink))
                let w = l.lineWidths[i]
                if reveal >= 1 || edge >= w + feather {
                    words.draw(text, at: CGPoint(x: x, y: y), anchor: .leading)
                } else {
                    words.drawLayer { line in
                        line.draw(text, at: CGPoint(x: x, y: y), anchor: .leading)
                        line.blendMode = .destinationIn
                        line.fill(Path(CGRect(x: x - 2, y: y - l.lineHeight, width: w + feather + 4, height: l.lineHeight * 2)),
                                  with: .linearGradient(Gradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: max(0, (edge - feather) / (w + feather))), .init(color: .clear, location: min(1, edge / (w + feather)))]),
                                                        startPoint: CGPoint(x: x, y: y), endPoint: CGPoint(x: x + w + feather, y: y)))
                    }
                }
                edge -= w
            }
        }
    }

    // MARK: Styles

    /// Colours for a label: its pill (nil for bare text), its text, and a halo for bare text.
    struct Palette {
        var pill: Color?
        var pillIsLight: Bool
        var ink: Color
        /// The connector's colour.
        var line: Color
        /// Bare text gets a soft halo so it reads on any background.
        var halo: Color?
    }

    /// The preset pills as solid colours, for contrast checks.
    static let lightPillHex = "#FFFFFF", darkPillHex = "#141414"

    /// WCAG large text: 24 pt, or 18.66 pt semibold and heavier.
    static func isLargeText(_ label: CalloutLabelState) -> Bool {
        label.fontSize >= 24 || (label.fontSize >= 18.66 && [.semibold, .bold, .heavy].contains(label.weight))
    }

    static func palette(_ label: CalloutLabelState) -> Palette {
        // The pill: a fill the agent chose (even on bare text), else the style's own. Text the agent
        // coloured keeps its colour; if it would not read on the style's pill (WCAG 4.5:1, 3:1 for
        // large text), the pill flips to the other preset when that reads better.
        var pill: (color: Color, light: Bool)?
        if let fill = label.fillHex {
            pill = (LiveVisualTokens.color(fromHex: fill), LabelInk.isLight(fill))
        } else if label.style != .plain {
            var light = label.style == .light
            if let ink = label.colorHex {
                let here = InkColor.contrast(ink, light ? lightPillHex : darkPillHex)
                let there = InkColor.contrast(ink, light ? darkPillHex : lightPillHex)
                if here < (isLargeText(label) ? 3 : 4.5), there > here { light.toggle() }
            }
            pill = light ? (Color.white.opacity(0.9), true) : (Color(white: 0.08).opacity(0.86), false)
        }
        let ink = label.colorHex.map { LiveVisualTokens.color(fromHex: $0) }
            ?? (pill.map { $0.light ? Color(white: 0.1) : .white } ?? .white)
        let halo: Color? = pill == nil ? (LabelInk.isLight(label.colorHex ?? "#FFFFFF") ? .black.opacity(0.7) : .white.opacity(0.85)) : nil
        let line = pill.flatMap { $0.light ? nil : $0.color.opacity(1) } ?? ink
        return Palette(pill: pill?.color, pillIsLight: pill?.light ?? false, ink: ink, line: line, halo: halo)
    }

    private static func ease(_ t: Double) -> Double { let c = min(1, max(0, t)); return 1 - pow(1 - c, 3) }
}

enum LabelInk {
    /// Reads better against black than against white (WCAG contrast).
    static func isLight(_ hex: String) -> Bool { InkColor.contrast(hex, "#000000") >= InkColor.contrast(hex, "#FFFFFF") }
}

/// Text measurement is the hot path of wrapping; widths are cached per string and font.
enum WidthCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CGFloat] = [:]

    static func width(_ text: String, font: Font, size: CGFloat, key: String, context: GraphicsContext) -> CGFloat {
        let cacheKey = "\(size)|\(key)|\(text)"
        if let w = lock.withLock({ cache[cacheKey] }) { return w }
        let w = context.resolve(Text(text).font(font)).measure(in: CGSize(width: 10_000, height: 1_000)).width
        lock.withLock {
            if cache.count > 4000 { cache.removeAll(keepingCapacity: true) }
            cache[cacheKey] = w
        }
        return w
    }
}

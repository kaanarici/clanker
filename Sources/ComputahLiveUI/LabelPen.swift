import AppKit
import ComputahLiveCore
import SwiftUI

/// Draws callout labels in Computah Live's Liquid Glass language:
/// 1. a frosted glass capsule blooms cleanly out beside the target with a bright specular rim;
/// 2. words resolve from soft blur into crisp focus one by one (no pen dot);
/// 3. a fine curved tether connects the capsule back to its exact target dot.
enum LabelPen {
    static let maxTextWidth: CGFloat = 420
    static let flightSec: Double = 0.1

    struct Layout {
        let label: CalloutLabelState
        let lines: [Range<Int>]          // character ranges into the label text, one per wrapped line
        let lineWidths: [CGFloat]
        let fontSize: CGFloat
        let origin: CGPoint              // top-left of the finished pill, clamped on screen
        let lineHeight: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let singleLineHeight: CGFloat
        let finishedAt: Double
        let instant: Bool                // revealed faster than a pen could write (Reduce Motion, replaced text)

        var fullSize: CGSize {
            CGSize(width: (lineWidths.max() ?? 0) + padX * 2,
                   height: CGFloat(max(1, lines.count)) * lineHeight + padY * 2)
        }
    }

    // MARK: Layout

    static func font(_ label: CalloutLabelState) -> Font {
        let weight: Font.Weight = label.emphasized ? .semibold : .regular
        // A requested installed font, or the system font.
        if let name = label.fontName,
           NSFont(name: name, size: label.fontSize) != nil || NSFontManager.shared.availableFontFamilies.contains(name) {
            return .custom(name, size: label.fontSize).weight(weight)
        }
        return .system(size: label.fontSize, weight: weight)
    }

    static func layout(_ label: CalloutLabelState, anchor: CGPoint, tether: CGPoint? = nil, canvas: CGSize,
                       context: GraphicsContext) -> Layout {
        let fs = label.fontSize
        let font = font(label)
        let chars = Array(label.fullText)
        let width: (Range<Int>) -> CGFloat = { range in
            range.isEmpty ? 0 : WidthCache.width(String(chars[range]), font: font, size: fs, emphasized: label.emphasized, fontName: label.fontName, context: context)
        }
        let lines = wrap(chars, maxWidth: min(maxTextWidth, max(120, canvas.width - 80)), width: width)
        let lineWidths = lines.map { width($0) }

        let singleLineHeight = (fs * 1.9).rounded()
        let lineHeight = (fs * 1.32).rounded()
        let padY = (singleLineHeight - lineHeight) / 2
        let padX = fs * 0.95
        let full = CGSize(width: (lineWidths.max() ?? 0) + padX * 2, height: CGFloat(max(1, lines.count)) * lineHeight + padY * 2)
        // A tethered callout points at its anchor from beside it rather than sitting on top of it.
        let pointsAtAnchor = label.style != .plain && tether.map { hypot($0.x - anchor.x, $0.y - anchor.y) < 1 } == true
        let origin = (pointsAtAnchor ? calloutPlacement(target: anchor, size: full, canvas: canvas) : nil)
            ?? placement(anchor: anchor, size: full, firstLineHeight: singleLineHeight, canvas: canvas)
            ?? CGPoint(x: anchor.x - full.width / 2, y: anchor.y - singleLineHeight / 2)
        let x = origin.x, y = origin.y

        let natural = label.createdAtSec + OverlayStageEngine.labelPenLandingSec
            + Double(chars.count) / OverlayStageEngine.labelCharactersPerSec
        return Layout(
            label: label, lines: lines, lineWidths: lineWidths, fontSize: fs,
            origin: CGPoint(x: x, y: y), lineHeight: lineHeight, padX: padX, padY: padY,
            singleLineHeight: singleLineHeight,
            finishedAt: natural,
            instant: label.writtenInstantly
        )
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

    /// Clearance between a callout and the point it names: enough to clear a typical control
    /// (about 44 pt tall) centred on that point.
    static let calloutLift: CGFloat = 28

    /// Where a tethered callout sits: up and to the right of its target, flipping below or to the
    /// left when that would leave the canvas. Nil when the target is on another display.
    static func calloutPlacement(target: CGPoint, size: CGSize, canvas: CGSize) -> CGPoint? {
        guard CGRect(origin: .zero, size: canvas).contains(target) else { return nil }
        let margin: CGFloat = 8, side: CGFloat = 6
        let right = target.x + side
        let x = right + size.width <= canvas.width - margin ? right : target.x - side - size.width
        let above = target.y - calloutLift - size.height
        let y = above >= margin ? above : target.y + calloutLift
        return CGPoint(x: min(max(margin, x), max(margin, canvas.width - size.width - margin)),
                       y: min(max(margin, y), max(margin, canvas.height - size.height - margin)))
    }

    // MARK: Drawing

    /// Draws the labels and returns the finished pills' rects (local) so they can be closed.
    @discardableResult
    static func draw(_ labels: [CalloutLabelState], now: Double, canvas: CGSize,
                     toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) -> [(id: String, rect: CGRect)] {
        let bounds = CGRect(origin: .zero, size: canvas)
        let ordered = labels
            .filter { $0.platterRect == nil && !$0.fullText.isEmpty && bounds.contains(toLocal($0.anchorCG)) }
            .sorted { $0.createdAtSec < $1.createdAtSec }
        let frames = ordered.map { restyleFrame($0, now: now) }
        let layouts = frames.map {
            layout($0.shown, anchor: toLocal($0.shown.anchorCG), tether: $0.shown.tetherAnchorCG.map(toLocal),
                   canvas: canvas, context: context)
        }

        for (index, l) in layouts.enumerated() {
            let frame = frames[index]
            let tetherLocal = frame.shown.tetherAnchorCG.map(toLocal)
            drawOne(l, now: now, tetherLocal: tetherLocal, collapse: frame.collapse, context: &context)
            if frame.box > 0.01 { drawSelectionBox(around: CGRect(origin: l.origin, size: l.fullSize), opacity: frame.box, context: &context) }
        }
        return layouts
            .filter { !$0.label.isCancelled && $0.label.revealedCharacters >= $0.label.fullText.count }
            .map { ($0.label.id, CGRect(origin: $0.origin, size: $0.fullSize)) }
    }

    // MARK: Restyling

    /// What a label looks like a moment after it was restyled in place:
    /// - a new size or position grows (or shrinks) and slides there inside a dotted selection box,
    ///   which then fades;
    /// - a new colour or style collapses the old label to a dot on the spot, then the pen rewrites it;
    /// - a text-only change just updates in place.
    struct RestyleFrame {
        var shown: CalloutLabelState
        /// 0…1 while the old label is collapsing into the pen.
        var collapse: Double = 0
        /// Opacity of the dotted selection box.
        var box: Double = 0
        /// While collapsing, the pen already holds the new colour.
        var penHex: String? = nil
    }

    static let resizeSec = 0.32, boxHoldSec = 0.5, boxFadeSec = 0.25, collapseSec = 0.16

    static func restyleFrame(_ label: CalloutLabelState, now: Double) -> RestyleFrame {
        // Reduce Motion: the new look just appears.
        guard let at = label.restyledAtSec, now >= at, !label.writtenInstantly else { return RestyleFrame(shown: label) }
        let s = now - at
        let resized = (label.previousFontSize.map { $0 != label.fontSize } ?? false)
            || (label.previousAnchorCG.map { $0 != label.anchorCG } ?? false)
        let recoloured = label.previousColorHex.map { $0 != label.colorHex } ?? false
        var shown = label
        if resized {
            guard s < boxHoldSec + boxFadeSec else { return RestyleFrame(shown: label) }
            let t = CGFloat(ease(s / resizeSec))
            let fromSize = label.previousFontSize ?? label.fontSize, fromAnchor = label.previousAnchorCG ?? label.anchorCG
            shown.fontSize = fromSize + (label.fontSize - fromSize) * t
            shown.anchorCG = CGPoint(x: fromAnchor.x + (label.anchorCG.x - fromAnchor.x) * t,
                                     y: fromAnchor.y + (label.anchorCG.y - fromAnchor.y) * t)
            shown.revealedCharacters = label.fullText.count
            shown.writtenInstantly = true
            let box = s < 0.08 ? s / 0.08 : s < boxHoldSec ? 1 : 1 - (s - boxHoldSec) / boxFadeSec
            return RestyleFrame(shown: shown, box: max(0, min(1, box)))
        }
        if recoloured, !label.writtenInstantly {
            if s < collapseSec {
                shown.colorHex = label.previousColorHex ?? label.colorHex
                shown.revealedCharacters = label.fullText.count
                shown.writtenInstantly = true
                return RestyleFrame(shown: shown, collapse: ease(s / collapseSec), penHex: label.colorHex)
            }
            // The pen lands where the old label folded up and writes it again in the new colour.
            shown.createdAtSec = at + collapseSec
            let writing = now - shown.createdAtSec - OverlayStageEngine.labelPenLandingSec
            shown.revealedCharacters = min(label.fullText.count, Int(max(0, writing) * OverlayStageEngine.labelCharactersPerSec))
            return RestyleFrame(shown: shown)
        }
        return RestyleFrame(shown: label)
    }

    /// A dotted selection box, as when an object is picked up to be resized.
    private static func drawSelectionBox(around rect: CGRect, opacity: Double, context: inout GraphicsContext) {
        let box = Path(rect.insetBy(dx: -10, dy: -10))
        context.drawLayer { layer in
            layer.opacity = opacity
            layer.stroke(box, with: .color(.black.opacity(0.35)), style: StrokeStyle(lineWidth: 2.2, dash: [2, 3]))
            layer.stroke(box, with: .color(.white.opacity(0.95)), style: StrokeStyle(lineWidth: 1.1, dash: [2, 3]))
        }
    }

    // MARK: Styles

    /// Colours for each label style: the white pill, the near-black pill, or bare text with a halo.
    struct Palette {
        var pill: Color?
        var ink: Color
        /// The pen's body (the round nib) and the dot it writes with.
        var penBody: Color
        var penDot: Color
        /// Bare text gets a soft halo so it reads on any background.
        var halo: Color?
    }

    static func palette(_ label: CalloutLabelState) -> Palette {
        let color = LiveVisualTokens.color(fromHex: label.colorHex)
        let light = LabelInk.isLight(label.colorHex)
        switch label.style {
        case .light:
            let ink = light ? Color(white: 0.10) : color
            return Palette(pill: Color.white.opacity(0.9), ink: ink, penBody: .white, penDot: label.accentColor.swiftUIColor, halo: nil)
        case .dark:
            let ink = LabelInk.isDark(label.colorHex) ? Color.white : color
            return Palette(pill: Color(white: 0.08).opacity(0.86), ink: ink, penBody: Color(white: 0.08), penDot: ink, halo: nil)
        case .plain:
            return Palette(pill: nil, ink: color, penBody: color, penDot: color,
                           halo: LabelInk.isDark(label.colorHex) ? .white.opacity(0.85) : .black.opacity(0.7))
        }
    }

    private static func ease(_ t: Double) -> Double { let c = min(1, max(0, t)); return 1 - pow(1 - c, 3) }

    /// Liquid Glass label: capsule blooms smoothly, a fine curved tether connects it back to the
    /// target dot, and words come into focus from soft blur one by one.
    private static func drawOne(_ l: Layout, now: Double, tetherLocal: CGPoint?, collapse: Double = 0,
                                context: inout GraphicsContext) {
        let label = l.label
        let fs = l.fontSize
        let chars = Array(label.fullText)
        let font = font(label)
        let colors = palette(label)
        let ink = colors.ink
        let age = max(0, now - label.createdAtSec)

        // Capsule expands cleanly from compact glass pill into its full layout size.
        let grow = l.instant ? 1.0 : ease(age / 0.24)
        let minW = min(l.fullSize.width, max(28, l.singleLineHeight))
        var width = minW + (l.fullSize.width - minW) * CGFloat(grow)
        if collapse > 0 { width = width + (minW - width) * CGFloat(collapse) }
        let height = l.fullSize.height
        let scale = 0.72 + 0.28 * grow
        let pill = CGRect(
            x: l.origin.x + (l.fullSize.width - width * CGFloat(scale)) * (1 - CGFloat(grow)) * 0.25,
            y: l.origin.y + (height - height * CGFloat(scale)) / 2,
            width: max(minW, width * CGFloat(scale)),
            height: height * CGFloat(scale)
        )
        let lineMidY = { (i: Int) in l.origin.y + l.padY + CGFloat(i) * l.lineHeight + l.lineHeight / 2 }
        let radius = min(pill.height, l.singleLineHeight) / 2
        let accent = label.accentColor.swiftUIColor

        // Soft curved tether connecting the capsule to its target dot when the target sits outside the pill.
        if colors.pill != nil, let target = tetherLocal, !pill.insetBy(dx: -6, dy: -6).contains(target) {
            let tetherProgress = l.instant ? 1.0 : ease(age / 0.2)
            if tetherProgress > 0.01 {
                // Meet the capsule on the edge facing the target, inset past the rounded corner,
                // and bend in as a single quarter curve.
                let attach: CGPoint
                if target.y > pill.maxY || target.y < pill.minY {
                    attach = CGPoint(x: min(max(target.x, pill.minX + radius), pill.maxX - radius),
                                     y: target.y > pill.maxY ? pill.maxY : pill.minY)
                } else {
                    attach = CGPoint(x: target.x < pill.midX ? pill.minX : pill.maxX, y: pill.midY)
                }
                var curve = Path()
                curve.move(to: target)
                curve.addQuadCurve(to: attach, control: CGPoint(x: target.x, y: attach.y))
                // A hollow glass ring, not a filled dot, so the target's own text reads through it.
                let dotR: CGFloat = 4.5 * CGFloat(min(1, tetherProgress * 3))
                let dot = Path(ellipseIn: CGRect(x: target.x - dotR, y: target.y - dotR, width: dotR * 2, height: dotR * 2))
                context.drawLayer { tLayer in
                    tLayer.opacity = Double(label.opacity) * (1 - collapse)
                    // A dark underlay keeps the fine line visible over light and dark content alike.
                    tLayer.stroke(curve.trimmedPath(from: 0, to: tetherProgress), with: .color(.black.opacity(0.18)),
                                  style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    tLayer.stroke(curve.trimmedPath(from: 0, to: tetherProgress), with: .color(accent),
                                  style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    tLayer.drawLayer { d in
                        d.addFilter(.shadow(color: accent.opacity(0.55), radius: 3))
                        d.stroke(dot, with: .color(.white.opacity(0.9)), lineWidth: 3.5)
                    }
                    tLayer.stroke(dot, with: .color(accent), lineWidth: 1.75)
                }
            }
        }

        context.drawLayer { layer in
            layer.opacity = Double(label.opacity) * grow
            if let fill = colors.pill {
                let capsulePath = Path(roundedRect: pill, cornerRadius: radius, style: .continuous)
                layer.drawLayer { shadowed in
                    shadowed.addFilter(.shadow(color: .black.opacity(label.style == .dark ? 0.34 : 0.16), radius: 10, x: 0, y: 4))
                    shadowed.addFilter(.shadow(color: .black.opacity(0.08), radius: 1, x: 0, y: 0.5))
                    shadowed.fill(capsulePath, with: .color(fill))
                }
                // Luminous glass rim catching light from top to bottom
                let rimTop = label.style == .dark ? Color.white.opacity(0.34) : Color.white.opacity(0.98)
                let rimBot = label.style == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.32)
                layer.stroke(
                    capsulePath,
                    with: .linearGradient(
                        Gradient(colors: [rimTop, rimBot]),
                        startPoint: CGPoint(x: pill.midX, y: pill.minY),
                        endPoint: CGPoint(x: pill.midX, y: pill.maxY)
                    ),
                    lineWidth: 1
                )
                // Hairline so a white capsule still has an edge on a white window.
                if label.style == .light {
                    layer.stroke(Path(roundedRect: pill.insetBy(dx: -0.5, dy: -0.5), cornerRadius: radius + 0.5, style: .continuous),
                                 with: .color(.black.opacity(0.07)), lineWidth: 0.5)
                }
            }

            // Word-by-word blur-to-focus reveal (like a glass lens finding focus)
            layer.drawLayer { wordsLayer in
                wordsLayer.opacity = 1 - collapse
                if colors.pill != nil {
                    wordsLayer.clip(to: Path(roundedRect: pill, cornerRadius: radius, style: .continuous))
                }
                if let halo = colors.halo {
                    wordsLayer.addFilter(.shadow(color: halo, radius: 0.8, x: 0, y: 0.5))
                    wordsLayer.addFilter(.shadow(color: halo.opacity(0.45), radius: 2.5, x: 0, y: 1))
                }
                var globalWordIndex = 0
                for (lineIdx, range) in l.lines.enumerated() {
                    let lineString = String(chars[range])
                    guard !lineString.isEmpty else { continue }
                    let y = lineMidY(lineIdx)
                    if l.instant {
                        wordsLayer.draw(context.resolve(Text(lineString).font(font).foregroundColor(ink)),
                                        at: CGPoint(x: l.origin.x + l.padX, y: y), anchor: .leading)
                        continue
                    }
                    let lineWords = lineString.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                    var cursorX = l.origin.x + l.padX
                    let spaceW = WidthCache.width(" ", font: font, size: fs, emphasized: label.emphasized, fontName: label.fontName, context: context)
                    for (wIdx, word) in lineWords.enumerated() {
                        let focus = ease((age - 0.08 - Double(globalWordIndex) * 0.045) / 0.22)
                        if focus > 0.01, !word.isEmpty {
                            let resolved = context.resolve(Text(word).font(font).foregroundColor(ink))
                            if focus >= 0.99 {
                                wordsLayer.draw(resolved, at: CGPoint(x: cursorX, y: y), anchor: .leading)
                            } else {
                                wordsLayer.drawLayer { wLayer in
                                    wLayer.opacity = focus
                                    wLayer.addFilter(.blur(radius: CGFloat(4 * (1 - focus))))
                                    wLayer.draw(resolved, at: CGPoint(x: cursorX, y: y + 2 * CGFloat(1 - focus)), anchor: .leading)
                                }
                            }
                        }
                        if !word.isEmpty {
                            cursorX += WidthCache.width(word, font: font, size: fs, emphasized: label.emphasized, fontName: label.fontName, context: context)
                            globalWordIndex += 1
                        }
                        if wIdx < lineWords.count - 1 { cursorX += spaceW }
                    }
                }
            }
        }
    }
}

enum LabelInk {
    static func isLight(_ hex: String) -> Bool {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var v: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&v), cleaned.count == 6 else { return true }
        let r = Double((v >> 16) & 0xFF), g = Double((v >> 8) & 0xFF), b = Double(v & 0xFF)
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 > 0.55
    }

    /// Too dark to read on the near-black pill.
    static func isDark(_ hex: String) -> Bool {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var v: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&v), cleaned.count == 6 else { return false }
        let r = Double((v >> 16) & 0xFF), g = Double((v >> 8) & 0xFF), b = Double(v & 0xFF)
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 < 0.22
    }
}

/// Text measurement is the hot path of wrapping; widths are cached per string and font.
enum WidthCache {
    nonisolated(unsafe) private static var cache: [String: CGFloat] = [:]

    static func width(_ text: String, font: Font, size: CGFloat, emphasized: Bool, fontName: String? = nil,
                      context: GraphicsContext) -> CGFloat {
        let key = "\(size)|\(emphasized)|\(fontName ?? "")|\(text)"
        if let w = cache[key] { return w }
        let w = context.resolve(Text(text).font(font)).measure(in: CGSize(width: 10_000, height: 1_000)).width
        if cache.count > 4000 { cache.removeAll(keepingCapacity: true) }
        cache[key] = w
        return w
    }
}

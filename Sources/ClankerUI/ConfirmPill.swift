import AppKit
import ClankerCore
import SwiftUI

/// Draws confirmation prompts in two forms:
/// - On a real target (point or rect): a recessed glass well frames the control, a countdown sweeps its rim,
///   and a small key bar sits underneath (or above near the screen edge).
/// - With no physical target (a shortcut, a whole-app action): the same key bar, larger, low on the display
///   with a hairline countdown, so nothing points at an empty spot.
/// Every surface reads the same: the action, then [tab] Allow [esc] Cancel. Tab turns the keycap into an
/// emerald check; Esc gives a brief "no" shake and unwinds.
enum ConfirmPill {
    static func draw(_ prompts: [ConfirmPromptState], now: Double, canvas: CGSize, dark: Bool = false,
                     reduceMotion: Bool = false, composerShowsCard: Bool = ConfirmPill.composerShowsCard,
                     toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) {
        for prompt in onOverlay(prompts, composerShowsCard: composerShowsCard) {
            guard let layout = layout(prompt, canvas: canvas, toLocal: toLocal) else { continue }
            if let strip = layout.strip {
                drawStrip(prompt, strip: strip, now: now, dark: dark, reduceMotion: reduceMotion, context: &context)
            } else if let well = layout.well, let hint = layout.hint {
                drawOne(prompt, button: well.button, hint: hint, canvas: canvas, now: now, dark: dark,
                        reduceMotion: reduceMotion, context: &context)
            }
        }
    }

    /// Regions currently occupied by confirmation wells, hints and strips (exactly as drawn at rest),
    /// so helper cursor tags step clear of confirmation instructions.
    static func occupiedRects(
        _ prompts: [ConfirmPromptState],
        canvas: CGSize,
        composerShowsCard: Bool = ConfirmPill.composerShowsCard,
        toLocal: (CGPoint) -> CGPoint
    ) -> [CGRect] {
        onOverlay(prompts, composerShowsCard: composerShowsCard).compactMap { layout($0, canvas: canvas, toLocal: toLocal) }.flatMap { l in
            [l.well?.rect, l.hint?.rect, l.strip?.rect].compactMap { $0 }
        }
    }

    /// True exactly while the composer draws a policy review as its own card. Set by the composer view from
    /// the same check that draws the card (cleared at once on fold), read while the overlay draws, hence the lock.
    static var composerShowsCard: Bool {
        get { composerLock.lock(); defer { composerLock.unlock() }; return composerCardFlag }
        set { composerLock.lock(); composerCardFlag = newValue; composerLock.unlock() }
    }
    private static let composerLock = NSLock()
    nonisolated(unsafe) private static var composerCardFlag = false

    /// Prompts the overlay draws: an untargeted review the open composer already shows as a card is left out;
    /// with the composer folded or hidden the strip is the fallback. Real target wells always draw.
    static func onOverlay(_ prompts: [ConfirmPromptState], composerShowsCard: Bool) -> [ConfirmPromptState] {
        guard composerShowsCard else { return prompts }
        return prompts.filter { $0.hasTarget || !$0.usesComposerCard }
    }

    // MARK: Layout (shared by drawing and occupied rects)

    static let detailFont = NSFont.systemFont(ofSize: 11.5)
    static let keyFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let stripFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let stripKeyLabelFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    /// Keeps the strip above a default-size Dock and clear of the screen's bottom edge.
    static let stripBottomClearance: CGFloat = 104
    static let stripMaxWidth: CGFloat = 560
    static let stripSideMargin: CGFloat = 24
    /// The key bar beside a real target stays compact so it never dwarfs the control it confirms.
    static let hintMaxWidth: CGFloat = 400

    struct WellLayout { let button: CGRect; let rect: CGRect }
    /// One key bar, used by the strip and by the hint beside a target: [title …][tab] Allow [esc] Cancel.
    struct StripLayout {
        let rect: CGRect; let title: String; let titleRect: CGRect
        let tabKey: CGRect; let allowLabel: CGRect; let escKey: CGRect; let cancelLabel: CGRect
        /// Size of the (possibly wrapped) action text.
        var detailSize: CGSize { titleRect.size }
        func offsetBy(dx: CGFloat, dy: CGFloat) -> StripLayout {
            StripLayout(rect: rect.offsetBy(dx: dx, dy: dy), title: title, titleRect: titleRect.offsetBy(dx: dx, dy: dy),
                        tabKey: tabKey.offsetBy(dx: dx, dy: dy), allowLabel: allowLabel.offsetBy(dx: dx, dy: dy),
                        escKey: escKey.offsetBy(dx: dx, dy: dy), cancelLabel: cancelLabel.offsetBy(dx: dx, dy: dy))
        }
    }
    typealias HintLayout = StripLayout
    struct Layout { var well: WellLayout?; var hint: HintLayout?; var strip: StripLayout? }

    static func measure(_ text: String, font: NSFont, width: CGFloat = 10_000) -> CGSize {
        let r = NSAttributedString(string: text, attributes: [.font: font])
            .boundingRect(with: CGSize(width: width, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(r.width), height: ceil(r.height))
    }

    static func keycapSize(_ label: String) -> CGSize { CGSize(width: measure(label, font: keyFont).width + 12, height: 19) }

    /// Resting layout for one prompt on this canvas, or nil when its display is not this canvas.
    static func layout(_ prompt: ConfirmPromptState, canvas: CGSize, toLocal: (CGPoint) -> CGPoint) -> Layout? {
        let target = toLocal(prompt.anchorCG)
        guard CGRect(origin: .zero, size: canvas).contains(target) else { return nil }
        if !prompt.hasTarget { return Layout(strip: stripLayout(prompt.text, canvas: canvas)) }

        let button = prompt.targetRectCG.map { CGRect(origin: toLocal($0.origin), size: $0.size) }
            ?? CGRect(x: target.x - 62, y: target.y - 19, width: 124, height: 38)
        let well = button.insetBy(dx: -9, dy: -9)
        let bar = keyBar(stripTitle(prompt.text), maxWidth: min(hintMaxWidth, canvas.width - 16), minHeight: 32, padX: 12, padY: 14)
        let (hintW, hintH) = (bar.rect.width, bar.rect.height)
        let below = well.maxY + 8
        let hintY = below + hintH <= canvas.height - 8 ? below : max(8, well.minY - 8 - hintH)
        let hintX = min(max(8, well.midX - hintW / 2), canvas.width - hintW - 8)
        return Layout(well: WellLayout(button: button, rect: well), hint: bar.offsetBy(dx: hintX.rounded(), dy: hintY.rounded()))
    }

    /// The untargeted strip: the key bar centred low on the display.
    static func stripLayout(_ raw: String, canvas: CGSize) -> StripLayout {
        let bar = keyBar(stripTitle(raw), maxWidth: max(200, min(stripMaxWidth, canvas.width - stripSideMargin * 2)),
                         minHeight: 40, padX: 16, padY: 24, maxLines: stripMaxLines)
        return bar.offsetBy(dx: ((canvas.width - bar.rect.width) / 2).rounded(),
                            dy: max(8, canvas.height - stripBottomClearance - bar.rect.height).rounded())
    }

    /// The fallback strip may wrap further than the hint beside a target, which must stay small.
    static let stripMaxLines = 5
    static let hintMaxLines = 3

    /// [title …][tab] Allow [esc] Cancel at the origin; a long title wraps (up to `maxLines`) before the keys.
    /// Past that it shortens from the middle, so the action at the start and the destination at the end both read.
    static func keyBar(_ fullTitle: String, maxWidth maxW: CGFloat, minHeight: CGFloat, padX: CGFloat, padY: CGFloat,
                       maxLines: Int = hintMaxLines) -> StripLayout {
        let gap: CGFloat = 18, keyGap: CGFloat = 6, pairGap: CGFloat = 12
        let tab = keycapSize("tab"), esc = keycapSize("esc")
        let allowW = measure("Allow", font: stripKeyLabelFont).width
        let cancelW = measure("Cancel", font: stripKeyLabelFont).width
        let keysW = tab.width + keyGap + allowW + pairGap + esc.width + keyGap + cancelW
        let titleMaxW = maxW - padX * 2 - gap - keysW
        let title = fitMiddle(fullTitle, font: stripFont, width: titleMaxW, maxLines: maxLines)
        let oneLine = measure(title, font: stripFont)
        let titleSize = oneLine.width <= titleMaxW
            ? oneLine
            : CGSize(width: titleMaxW, height: wrapped(title, font: stripFont, width: titleMaxW).height)
        let height = max(minHeight, titleSize.height + padY)
        let rect = CGRect(x: 0, y: 0, width: padX * 2 + titleSize.width + gap + keysW, height: height)
        let titleRect = CGRect(x: rect.minX + padX, y: rect.midY - titleSize.height / 2,
                               width: titleSize.width + 1, height: titleSize.height + 1)
        var x = titleRect.minX + titleSize.width + gap
        let keyY = rect.midY - tab.height / 2
        let tabKey = CGRect(x: x, y: keyY, width: tab.width, height: tab.height); x = tabKey.maxX + keyGap
        let allowLabel = CGRect(x: x, y: rect.midY - 8, width: allowW, height: 16); x = allowLabel.maxX + pairGap
        let escKey = CGRect(x: x, y: keyY, width: esc.width, height: esc.height); x = escKey.maxX + keyGap
        let cancelLabel = CGRect(x: x, y: rect.midY - 8, width: cancelW, height: 16)
        return StripLayout(rect: rect, title: title, titleRect: titleRect, tabKey: tabKey, allowLabel: allowLabel,
                           escKey: escKey, cancelLabel: cancelLabel)
    }

    /// The text unchanged when it wraps into `maxLines`; otherwise the longest "start … end" that does,
    /// keeping more of the end, where a path, file list or window name says where the action lands.
    static func fitMiddle(_ text: String, font: NSFont, width: CGFloat, maxLines: Int) -> String {
        let limit = lineHeight(font) * CGFloat(maxLines) + 0.5
        let fits = { (s: String) in wrapped(s, font: font, width: width).height <= limit }
        guard !fits(text) else { return text }
        let chars = Array(text)
        func cut(_ keep: Int) -> String {
            // Cut at word breaks, so neither end shows half a word.
            var head = String(chars.prefix(keep * 2 / 5)), tail = String(chars.suffix(keep - keep * 2 / 5))
            if let space = head.lastIndex(of: " ") { head = String(head[..<space]) }
            if let space = tail.firstIndex(of: " ") { tail = String(tail[tail.index(after: space)...]) }
            return head.trimmingCharacters(in: .whitespaces) + " … " + tail.trimmingCharacters(in: .whitespaces)
        }
        var (lo, hi) = (0, chars.count - 1)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if fits(cut(mid)) { lo = mid } else { hi = mid - 1 }
        }
        return cut(lo)
    }

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) + 1 }

    /// Wrapped size with each line given SwiftUI's full line height, so a drawn rect never drops the last line.
    static func wrapped(_ text: String, font: NSFont, width: CGFloat) -> CGSize {
        let m = measure(text, font: font, width: width)
        let natural = measure("Ag", font: font).height
        let lines = max(1, (m.height / natural).rounded())
        return CGSize(width: m.width, height: lines * lineHeight(font))
    }

    /// "Tab to close Spotify" / "close spotify." read "Close Spotify"; empty reads "Confirm this step".
    static func stripTitle(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["press tab to ", "tab to ", "click to ", "tap to ", "press to ", "to "] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        guard let first = text.first else { return "Confirm this step" }
        return first.uppercased() + text.dropFirst()
    }

    /// Turns whatever the agent sent into "[Tab] to …": "Tab to post", "Click to post" and "Post" all read
    /// "to post"; a long sentence becomes "to confirm" with the sentence as a second line.
    static func phrasing(_ raw: String) -> (action: String, detail: String?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["press tab to ", "tab to ", "click to ", "tap to ", "press to "] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        if text.lowercased().hasPrefix("to ") { text = String(text.dropFirst(3)) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        guard !text.isEmpty else { return ("to confirm", nil) }
        let words = text.split(separator: " ")
        if words.count <= 4 && text.count <= 28 {
            let first = words[0]
            let lowered = first.count > 1 && first.dropFirst().allSatisfy(\.isLowercase) ? first.lowercased() : String(first)
            return ("to " + ([lowered] + words.dropFirst().map(String.init)).joined(separator: " "), nil)
        }
        return ("to confirm", raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A rounded rect that starts and ends at its top centre, so a countdown sweeps from 12 o'clock.
    private static func topCentred(_ rect: CGRect, radius: CGFloat) -> Path {
        let r = min(radius, rect.height / 2, rect.width / 2)
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: r)
        p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: r)
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: r)
        p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.midX, y: rect.minY), radius: r)
        p.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        return p
    }

    private static func ease(_ t: Double) -> Double { let c = min(1, max(0, t)); return 1 - pow(1 - c, 3) }
    private static func pop(_ t: Double) -> Double {
        let c = min(1, max(0, t)), k = 1.7
        return 1 + (k + 1) * pow(c - 1, 3) + k * pow(c - 1, 2)
    }

    /// Shared timing for both forms: fade/settle in, press on Tab, shake on Esc, fade after resolving.
    struct Motion { let visibility, progress, press, done, shake: Double }

    static func motion(_ p: ConfirmPromptState, now: Double, reduceMotion: Bool) -> Motion {
        let appear = reduceMotion ? 1.0 : ease((now - p.createdAtSec) / 0.22)
        let resolvedFor = p.resolvedAtSec.map { now - $0 } ?? 0
        let exit = p.outcome == .waiting ? 0 : ease((resolvedFor - 0.34) / 0.26)
        let cancelled = p.outcome == .cancelled || p.outcome == .elapsed
        let visibility = appear * (1 - (cancelled ? ease((resolvedFor - (p.outcome == .cancelled ? 0.12 : 0)) / 0.22) : exit))
        return Motion(
            visibility: visibility,
            progress: p.allowsAction ? 1.0 : p.progress(at: now),
            press: (p.allowsAction && !reduceMotion) ? sin(.pi * min(1, resolvedFor / 0.18)) : 0,
            done: p.allowsAction ? (reduceMotion ? 1.0 : ease(resolvedFor / 0.22)) : 0,
            shake: (p.outcome == .cancelled && !reduceMotion && resolvedFor < 0.3)
                ? 5 * sin(resolvedFor * 42) * (1 - resolvedFor / 0.3) : 0
        )
    }

    static let approvedGreen = Color(red: 0.20, green: 0.72, blue: 0.42)

    private static func drawKeycap(_ label: String, in keyRect: CGRect, press: Double, dark: Bool, ink: Color,
                                   context: inout GraphicsContext) {
        let lip: CGFloat = 1.5 * (1 - press)
        let key = keyRect.offsetBy(dx: 0, dy: press)
        context.fill(Path(roundedRect: key.offsetBy(dx: 0, dy: lip), cornerRadius: 5, style: .continuous),
                     with: .color(.black.opacity(dark ? 0.5 : 0.2)))
        context.fill(Path(roundedRect: key, cornerRadius: 5, style: .continuous),
                     with: .color(dark ? Color(white: 0.3) : .white))
        context.stroke(Path(roundedRect: key.insetBy(dx: 0.4, dy: 0.4), cornerRadius: 4.6, style: .continuous),
                       with: .color(dark ? .white.opacity(0.16) : .black.opacity(0.12)), lineWidth: 0.8)
        let text = context.resolve(Text(label).font(.system(size: 11, weight: .semibold)).foregroundColor(ink.opacity(0.9)))
        context.draw(text, at: CGPoint(x: key.midX, y: key.midY), anchor: .center)
    }

    private static func drawCheck(at c: CGPoint, radius: CGFloat, context: inout GraphicsContext) {
        context.fill(Path(ellipseIn: CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)),
                     with: .color(approvedGreen))
        let mark = context.resolve(Text(Image(systemName: "checkmark")).font(.system(size: 9.5, weight: .bold)).foregroundColor(.white))
        context.draw(mark, at: c, anchor: .center)
    }

    private static func drawPanel(_ rect: CGRect, corner: CGFloat, dark: Bool, context: inout GraphicsContext) {
        let path = Path(roundedRect: rect, cornerRadius: corner, style: .continuous)
        context.drawLayer { shadowed in
            shadowed.addFilter(.shadow(color: .black.opacity(dark ? 0.4 : 0.16), radius: 8, x: 0, y: 3))
            shadowed.fill(path, with: .color(dark ? Color(white: 0.14).opacity(0.94) : Color.white.opacity(0.94)))
        }
        context.stroke(path, with: .color(dark ? .white.opacity(0.14) : .black.opacity(0.08)), lineWidth: 0.5)
    }

    /// The untargeted strip: rises a few points into place, hairline countdown along its base.
    private static func drawStrip(_ p: ConfirmPromptState, strip: StripLayout, now: Double, dark: Bool, reduceMotion: Bool,
                                  context: inout GraphicsContext) {
        let m = motion(p, now: now, reduceMotion: reduceMotion)
        guard m.visibility > 0.01 else { return }
        let rise = reduceMotion ? 0 : 8 * (1 - ease((now - p.createdAtSec) / 0.22))
        let dx = m.shake * 0.6
        let accent = p.accentColor.swiftUIColor
        let corner = min(20, strip.rect.height / 2)
        context.drawLayer { layer in
            layer.opacity = m.visibility * (1 - m.done * 0.35)
            layer.translateBy(x: dx, y: rise)
            drawPanel(strip.rect, corner: corner, dark: dark, context: &layer)

            // Countdown: a hairline across the strip's base, inset inside the rounded ends.
            let inset = corner * 0.8
            let track = CGRect(x: strip.rect.minX + inset, y: strip.rect.maxY - 3, width: strip.rect.width - inset * 2, height: 1.5)
            let barColor = p.allowsAction ? approvedGreen : accent
            layer.fill(Path(roundedRect: track, cornerRadius: 0.75), with: .color(barColor.opacity(dark ? 0.22 : 0.16)))
            layer.fill(Path(roundedRect: CGRect(x: track.minX, y: track.minY, width: track.width * m.progress, height: track.height),
                            cornerRadius: 0.75), with: .color(barColor.opacity(0.85)))

            drawKeys(p, bar: strip, m: m, now: now, dark: dark, reduceMotion: reduceMotion, context: &layer)
        }
    }

    /// Title, then [tab] Allow [esc] Cancel. Tab becomes an emerald check once allowed; Esc dips on cancel.
    private static func drawKeys(_ p: ConfirmPromptState, bar: StripLayout, m: Motion, now: Double, dark: Bool,
                                 reduceMotion: Bool, context layer: inout GraphicsContext) {
        let ink = dark ? Color.white : Color(white: 0.1)
        let resolvedFor = p.resolvedAtSec.map { now - $0 } ?? 0
        let title = layer.resolve(Text(bar.title).font(.system(size: 13, weight: .semibold)).foregroundColor(ink))
        layer.draw(title, in: bar.titleRect)

        let secondary = ink.opacity(dark ? 0.72 : 0.66)
        if p.allowsAction {
            let badge: CGFloat = 8.5 * (0.75 + 0.25 * pop(resolvedFor / 0.2))
            drawCheck(at: CGPoint(x: bar.tabKey.midX, y: bar.tabKey.midY), radius: badge, context: &layer)
        } else {
            drawKeycap("tab", in: bar.tabKey, press: 0, dark: dark, ink: ink, context: &layer)
        }
        let escPress = p.outcome == .cancelled && !reduceMotion ? sin(.pi * min(1, resolvedFor / 0.18)) : 0
        let allow = layer.resolve(Text("Allow").font(.system(size: 12, weight: .medium))
            .foregroundColor(p.allowsAction ? ink : secondary))
        layer.draw(allow, at: CGPoint(x: bar.allowLabel.minX, y: bar.allowLabel.midY), anchor: .leading)
        // Once allowed, the Esc choice steps back so only the check reads.
        layer.drawLayer { esc in
            esc.opacity = 1 - m.done
            drawKeycap("esc", in: bar.escKey, press: escPress, dark: dark, ink: ink, context: &esc)
            let cancel = esc.resolve(Text("Cancel").font(.system(size: 12, weight: .medium)).foregroundColor(secondary))
            esc.draw(cancel, at: CGPoint(x: bar.cancelLabel.minX, y: bar.cancelLabel.midY), anchor: .leading)
        }
    }

    /// What the well draws: the resting hit rect pulled inside the screen (never off the button), and the rim the
    /// countdown sweeps. Where the screen edge leaves too little room, the rim runs midway between button and edge.
    static func drawnWell(_ well: WellLayout, canvas: CGSize) -> (well: CGRect, rim: CGRect) {
        let body = well.rect.intersection(CGRect(origin: .zero, size: canvas).insetBy(dx: 0.5, dy: 0.5))
            .union(well.button.insetBy(dx: -2, dy: -2))
        let b = well.button
        let mid = CGRect(x: (b.minX + body.minX) / 2, y: (b.minY + body.minY) / 2,
                         width: (b.maxX + body.maxX) / 2 - (b.minX + body.minX) / 2,
                         height: (b.maxY + body.maxY) / 2 - (b.minY + body.minY) / 2)
        return (body, body.insetBy(dx: 3.5, dy: 3.5).union(mid))
    }

    private static func drawOne(
        _ p: ConfirmPromptState,
        button: CGRect,
        hint: HintLayout,
        canvas: CGSize,
        now: Double,
        dark: Bool,
        reduceMotion: Bool,
        context: inout GraphicsContext
    ) {
        let m = motion(p, now: now, reduceMotion: reduceMotion)
        guard m.visibility > 0.01 else { return }
        let appear = reduceMotion ? 1.0 : ease((now - p.createdAtSec) / 0.22)
        let resolvedFor = p.resolvedAtSec.map { now - $0 } ?? 0
        let (visibility, progress, press, done, shake) = (m.visibility, m.progress, m.press, m.done, m.shake)

        let (baseWell, baseRim) = drawnWell(WellLayout(button: button, rect: button.insetBy(dx: -9, dy: -9)), canvas: canvas)
        let scale = reduceMotion ? 1.0 : (0.92 + 0.08 * appear) * (1 - 0.03 * press)
        let well = CGRect(
            x: baseWell.midX - baseWell.width * scale / 2 + shake,
            y: baseWell.midY - baseWell.height * scale / 2 + 1.5 * press,
            width: baseWell.width * scale,
            height: baseWell.height * scale
        )
        let corner = min(15, well.height / 2)
        let wellPath = Path(roundedRect: well, cornerRadius: corner, style: .continuous)
        let innerPath = Path(roundedRect: button.insetBy(dx: -1.5, dy: -1.5).offsetBy(dx: shake, dy: 1.5 * press),
                             cornerRadius: max(6, corner - 6), style: .continuous)
        let accent = p.accentColor.swiftUIColor

        // 1. Recessed Dock-style well bezel (even-odd ring so the real underlying app button stays crystal clear)
        context.drawLayer { layer in
            layer.opacity = visibility
            var bezel = Path()
            bezel.addPath(wellPath)
            bezel.addPath(innerPath)
            let wellFill = dark ? Color(white: 0.16).opacity(0.9) : Color(red: 0.90, green: 0.92, blue: 0.96).opacity(0.9)
            layer.drawLayer { lifted in
                lifted.addFilter(.shadow(color: .black.opacity(dark ? 0.45 : 0.16), radius: 10, x: 0, y: 4))
                lifted.fill(bezel, with: .color(wellFill), style: FillStyle(eoFill: true))
            }

            // Recessed lip: shade along the top inner edge of the opening, light catching the lower lip.
            layer.stroke(
                innerPath,
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(dark ? 0.6 : 0.26), .clear, .white.opacity(dark ? 0.22 : 0.9)]),
                    startPoint: CGPoint(x: well.midX, y: button.minY - 2),
                    endPoint: CGPoint(x: well.midX, y: button.maxY + 2)
                ),
                lineWidth: 1.5
            )
            // Outer bevel: bright top edge, darker base, so the well reads as a pressed-in tray.
            layer.stroke(
                wellPath,
                with: .linearGradient(
                    Gradient(colors: [.white.opacity(dark ? 0.28 : 0.95), .black.opacity(dark ? 0.5 : 0.14)]),
                    startPoint: CGPoint(x: well.midX, y: well.minY),
                    endPoint: CGPoint(x: well.midX, y: well.maxY)
                ),
                lineWidth: 1
            )

            // Countdown sweeping around the rim from the top centre, over a faint track.
            // The rim keeps its resting inset from the (possibly screen-clamped) well as the well scales in.
            let rimRect = CGRect(x: well.minX + (baseRim.minX - baseWell.minX) * scale,
                                 y: well.minY + (baseRim.minY - baseWell.minY) * scale,
                                 width: well.width - (baseWell.width - baseRim.width) * scale,
                                 height: well.height - (baseWell.height - baseRim.height) * scale)
            let rimPath = topCentred(rimRect, radius: max(4, corner - 3.5))
            let sweepColor = p.allowsAction ? approvedGreen : accent
            layer.stroke(rimPath, with: .color(sweepColor.opacity(dark ? 0.22 : 0.16)), lineWidth: 2.5)
            layer.stroke(
                rimPath.trimmedPath(from: 0, to: progress),
                with: .color(sweepColor.opacity(1 - done * 0.4)),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )

        // Approved emerald pulse expanding from the well
            if p.allowsAction, resolvedFor < 0.52 {
                let t = ease(resolvedFor / 0.52)
                let expanded = well.insetBy(dx: -14 * t, dy: -14 * t)
                let pulsePath = Path(roundedRect: expanded, cornerRadius: corner + 8 * t, style: .continuous)
                layer.stroke(
                    pulsePath,
                    with: .color(approvedGreen.opacity(0.68 * (1 - t))),
                    style: StrokeStyle(lineWidth: 3 * (1 - t) + 0.5)
                )
            }
        }

        // 2. The key bar right below the well (or above near the bottom of the screen): same words and order as the strip.
        let hintRect = hint.rect.offsetBy(dx: shake, dy: 0)
        context.drawLayer { layer in
            layer.opacity = visibility * (1 - done * 0.65)
            drawPanel(hintRect, corner: min(14, hintRect.height / 2), dark: dark, context: &layer)
            drawKeys(p, bar: hint.offsetBy(dx: shake, dy: 0), m: m, now: now, dark: dark, reduceMotion: reduceMotion,
                     context: &layer)
        }
    }
}

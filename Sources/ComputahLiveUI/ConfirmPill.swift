import ComputahLiveCore
import SwiftUI

/// Draws confirmation prompts in Computah Live's recessed Dock-well language:
/// - A recessed glass well frames the target button (hollow interior so the real control stays sharp).
/// - A countdown ring sweeps smoothly around the well's rim in the agent's accent color.
/// - A quiet "tab to …" hint sits cleanly underneath (or above near the screen edge).
/// - Pressing Tab depresses the keycap and pulses the well inward with an emerald confirmation check;
///   Esc gives a brief "no" shake and unwinds.
enum ConfirmPill {
    static func draw(_ prompts: [ConfirmPromptState], now: Double, canvas: CGSize, dark: Bool = false,
                     reduceMotion: Bool = false,
                     toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) {
        let bounds = CGRect(origin: .zero, size: canvas)
        for prompt in prompts {
            let target = toLocal(prompt.anchorCG)
            guard bounds.contains(target) else { continue }
            let localTargetRect = prompt.targetRectCG.map { r in
                CGRect(origin: toLocal(r.origin), size: r.size)
            }
            drawOne(prompt, target: target, targetRect: localTargetRect, now: now, canvas: canvas, dark: dark,
                    reduceMotion: reduceMotion, context: &context)
        }
    }

    /// Regions currently occupied by active confirmation wells and their "tab to …" hints,
    /// so helper cursor tags step clear of confirmation instructions.
    static func occupiedRects(
        _ prompts: [ConfirmPromptState],
        canvas: CGSize,
        toLocal: (CGPoint) -> CGPoint
    ) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: canvas)
        var rects: [CGRect] = []
        for prompt in prompts {
            let target = toLocal(prompt.anchorCG)
            guard bounds.contains(target) else { continue }
            let button = prompt.targetRectCG.map { CGRect(origin: toLocal($0.origin), size: $0.size) }
                ?? CGRect(x: target.x - 62, y: target.y - 19, width: 124, height: 38)
            let well = button.insetBy(dx: -9, dy: -9)
            rects.append(well)
            let hintWidth: CGFloat = max(140, well.width)
            let hintHeight: CGFloat = 34
            let belowY = well.maxY + 8
            let hintY = belowY + hintHeight <= canvas.height - 10 ? belowY : well.minY - 8 - hintHeight
            rects.append(CGRect(x: well.midX - hintWidth / 2, y: hintY, width: hintWidth, height: hintHeight))
        }
        return rects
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

    private static func drawOne(
        _ p: ConfirmPromptState,
        target: CGPoint,
        targetRect: CGRect?,
        now: Double,
        canvas: CGSize,
        dark: Bool,
        reduceMotion: Bool,
        context: inout GraphicsContext
    ) {
        let appear = reduceMotion ? 1.0 : ease((now - p.createdAtSec) / 0.22)
        let resolvedFor = p.resolvedAtSec.map { now - $0 } ?? 0
        let exit = p.outcome == .waiting ? 0 : ease((resolvedFor - 0.34) / 0.26)
        let cancelled = p.outcome == .cancelled || p.outcome == .elapsed
        let visibility = appear * (1 - (cancelled ? ease((resolvedFor - (p.outcome == .cancelled ? 0.12 : 0)) / 0.22) : exit))
        guard visibility > 0.01 else { return }

        let progress = p.allowsAction ? 1.0 : p.progress(at: now)
        let press = (p.allowsAction && !reduceMotion) ? sin(.pi * min(1, resolvedFor / 0.18)) : 0
        let done = p.allowsAction ? (reduceMotion ? 1.0 : ease(resolvedFor / 0.22)) : 0
        let shake = (p.outcome == .cancelled && !reduceMotion && resolvedFor < 0.3)
            ? 5 * sin(resolvedFor * 42) * (1 - resolvedFor / 0.3) : 0

        // Target button rect: explicit rect when known, otherwise a crisp button-sized frame centered on target.
        let button = targetRect ?? CGRect(x: target.x - 62, y: target.y - 19, width: 124, height: 38)
        let baseWell = button.insetBy(dx: -9, dy: -9)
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
        let approvedGreen = Color(red: 0.20, green: 0.72, blue: 0.42)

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
            let rimRect = well.insetBy(dx: 3.5, dy: 3.5)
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

        // 2. Quiet "tab to …" hint pill right below the well (or above if near the bottom of the screen)
        let phrase = phrasing(p.text)
        let ink = dark ? Color.white : Color(white: 0.12)
        let keyText = context.resolve(Text("tab").font(.system(size: 11, weight: .semibold)).foregroundColor(ink.opacity(0.9)))
        let keyTextSize = keyText.measure(in: CGSize(width: 80, height: 24))
        let keycapSize = CGSize(width: keyTextSize.width + 12, height: 19)
        let actionText = context.resolve(Text(phrase.action).font(.system(size: 12.5, weight: .semibold)).foregroundColor(ink))
        let actionSize = actionText.measure(in: CGSize(width: 240, height: 24))
        let detail = phrase.detail.map {
            context.resolve(Text($0).font(.system(size: 11.5)).foregroundColor(ink.opacity(0.62)))
        }
        let detailSize = detail?.measure(in: CGSize(width: 250, height: 48)) ?? .zero

        let padX: CGFloat = 10
        let rowW = keycapSize.width + 6 + actionSize.width
        let hintW = padX * 2 + max(rowW, detailSize.width)
        let hintH: CGFloat = detail == nil ? 28 : 28 + detailSize.height + 4
        let fitsBelow = well.maxY + 8 + hintH <= canvas.height - 8
        let hintY = fitsBelow ? well.maxY + 8 : max(8, well.minY - 8 - hintH)
        let hintX = min(max(8, well.midX - hintW / 2 + shake), canvas.width - hintW - 8)
        let hintRect = CGRect(x: hintX, y: hintY, width: hintW, height: hintH)

        context.drawLayer { layer in
            layer.opacity = visibility * (1 - done * 0.65)
            let pillPath = Path(roundedRect: hintRect, cornerRadius: min(14, hintRect.height / 2), style: .continuous)
            layer.drawLayer { shadowed in
                shadowed.addFilter(.shadow(color: .black.opacity(dark ? 0.4 : 0.16), radius: 8, x: 0, y: 3))
                shadowed.fill(pillPath, with: .color(dark ? Color(white: 0.14).opacity(0.94) : Color.white.opacity(0.94)))
            }
            layer.stroke(pillPath, with: .color(dark ? .white.opacity(0.14) : .black.opacity(0.08)), lineWidth: 0.5)

            let rowY = detail == nil ? hintRect.midY : hintRect.minY + 14
            if p.allowsAction {
                // Approved: crisp emerald check badge replaces the keycap
                let badgeR: CGFloat = 8.5 * (0.75 + 0.25 * pop(resolvedFor / 0.2))
                let c = CGPoint(x: hintRect.minX + padX + badgeR, y: rowY)
                layer.fill(Path(ellipseIn: CGRect(x: c.x - badgeR, y: c.y - badgeR, width: badgeR * 2, height: badgeR * 2)),
                           with: .color(approvedGreen))
                let mark = layer.resolve(Text(Image(systemName: "checkmark"))
                    .font(.system(size: 9.5, weight: .bold)).foregroundColor(.white))
                layer.draw(mark, at: c, anchor: .center)
                layer.draw(actionText, at: CGPoint(x: c.x + badgeR + 6, y: rowY), anchor: .leading)
            } else {
                let lip: CGFloat = 1.5 * (1 - press)
                let keyRect = CGRect(
                    x: hintRect.minX + padX,
                    y: rowY - keycapSize.height / 2 + press,
                    width: keycapSize.width,
                    height: keycapSize.height
                )
                layer.fill(Path(roundedRect: keyRect.offsetBy(dx: 0, dy: lip), cornerRadius: 5, style: .continuous),
                           with: .color(.black.opacity(dark ? 0.5 : 0.2)))
                layer.fill(Path(roundedRect: keyRect, cornerRadius: 5, style: .continuous),
                           with: .color(dark ? Color(white: 0.3) : .white))
                layer.stroke(Path(roundedRect: keyRect.insetBy(dx: 0.4, dy: 0.4), cornerRadius: 4.6, style: .continuous),
                             with: .color(dark ? .white.opacity(0.16) : .black.opacity(0.12)), lineWidth: 0.8)
                layer.draw(keyText, at: CGPoint(x: keyRect.midX, y: keyRect.midY), anchor: .center)
                layer.draw(actionText, at: CGPoint(x: keyRect.maxX + 6, y: rowY), anchor: .leading)
            }

            if let detail {
                layer.draw(detail, in: CGRect(x: hintRect.minX + padX, y: rowY + 12,
                                              width: detailSize.width + 1, height: detailSize.height + 1))
            }
        }
    }
}

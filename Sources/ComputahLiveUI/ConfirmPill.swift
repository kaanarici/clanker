import ComputahLiveCore
import SwiftUI

/// Draws confirmation prompts: a soft breathing ring on the target, and a white pill beside it with a
/// countdown ring, a Tab keycap and the action ("Tab to post").
/// - It springs up out of the target.
/// - Approving presses the keycap down, fills the ring into a disc with a checkmark, sends a blue
///   "go" ring out of the target,
///   then the pill lifts away.
/// - Esc gives a small "no" shake as it shrinks; running out of time just unwinds and fades.
enum ConfirmPill {
    static func draw(_ prompts: [ConfirmPromptState], now: Double, canvas: CGSize,
                     toLocal: (CGPoint) -> CGPoint, context: inout GraphicsContext) {
        let bounds = CGRect(origin: .zero, size: canvas)
        for prompt in prompts {
            let target = toLocal(prompt.anchorCG)
            guard bounds.contains(target) else { continue }   // only on the display that holds the target
            drawOne(prompt, target: target, now: now, canvas: canvas, context: &context)
        }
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
            // Lowercase a leading verb ("Send email" -> "send email") but keep names like "PDF".
            let first = words[0]
            let lowered = first.count > 1 && first.dropFirst().allSatisfy(\.isLowercase) ? first.lowercased() : String(first)
            return ("to " + ([lowered] + words.dropFirst().map(String.init)).joined(separator: " "), nil)
        }
        return ("to confirm", raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func ease(_ t: Double) -> Double { let c = min(1, max(0, t)); return 1 - pow(1 - c, 3) }
    /// Ease out with a small overshoot (a spring that settles once).
    private static func pop(_ t: Double) -> Double {
        let c = min(1, max(0, t)), k = 1.7
        return 1 + (k + 1) * pow(c - 1, 3) + k * pow(c - 1, 2)
    }

    private static func drawOne(_ p: ConfirmPromptState, target: CGPoint, now: Double, canvas: CGSize,
                                context: inout GraphicsContext) {
        let appear = ease((now - p.createdAtSec) / 0.22)
        let resolvedFor = p.resolvedAtSec.map { now - $0 } ?? 0
        let exit = p.outcome == .waiting ? 0 : ease((resolvedFor - 0.3) / 0.28)
        let cancelled = p.outcome == .cancelled || p.outcome == .elapsed
        let visibility = appear * (1 - (cancelled ? ease((resolvedFor - (p.outcome == .cancelled ? 0.12 : 0)) / 0.22) : exit))
        guard visibility > 0.01 else { return }
        let progress = p.allowsAction ? 1 : p.progress(at: now)

        // The target: a soft ring that breathes while waiting.
        let breathe = p.outcome == .waiting ? 0.5 + 0.5 * sin(now * 4.2) : 1
        let r = 15 + 3 * breathe
        let ring = Path(ellipseIn: CGRect(x: target.x - r, y: target.y - r, width: r * 2, height: r * 2))
        context.drawLayer { layer in
            layer.opacity = visibility
            layer.stroke(ring, with: .color(.black.opacity(0.18)), lineWidth: 4)
            layer.stroke(ring, with: .color(.white.opacity(0.9)), lineWidth: 2)
        }
        // Approved: one blue ring goes out from the target.
        if p.allowsAction, resolvedFor < 0.5 {
            let t = ease(resolvedFor / 0.5)
            let gr = r + 26 * t
            context.stroke(Path(ellipseIn: CGRect(x: target.x - gr, y: target.y - gr, width: gr * 2, height: gr * 2)),
                           with: .color(LiveVisualTokens.accent.opacity(0.8 * (1 - t))), lineWidth: 3 * (1 - t) + 0.5)
        }

        // The pill, above the target (below it when there's no room), kept on screen.
        let font = Font.system(size: 14, weight: .medium)
        let phrase = phrasing(p.text)
        let text = context.resolve(Text(phrase.action).font(font).foregroundColor(Color(white: 0.08)))
        let textSize = text.measure(in: CGSize(width: 360, height: 40))
        let detail = phrase.detail.map {
            context.resolve(Text($0).font(.system(size: 12.5)).foregroundColor(Color(white: 0.35)))
        }
        // The sentence wraps within 260 pt (at most three lines) so the pill stays compact.
        let detailSize = detail?.measure(in: CGSize(width: 260, height: 60)) ?? .zero
        let key = context.resolve(Text("Tab").font(.system(size: 12, weight: .semibold)).foregroundColor(Color(white: 0.15)))
        let keySize = key.measure(in: CGSize(width: 100, height: 40))
        let keycap = CGSize(width: keySize.width + 14, height: 22)
        let icon: CGFloat = 18, padX: CGFloat = 12, gap: CGFloat = 8
        let rowWidth = icon + gap + keycap.width + 6 + textSize.width
        let width = padX + max(rowWidth, detailSize.width) + padX + 2
        let height: CGFloat = detail == nil ? 36 : 36 + detailSize.height + 6
        let above = target.y - r - 12 - height >= 8
        var origin = CGPoint(x: target.x - width / 2, y: above ? target.y - r - 12 - height : target.y + r + 12)
        origin.x = min(max(8, origin.x), canvas.width - width - 8)
        // Springs up out of the target; lifts away once approved; a small shake for "no".
        let grow = pop((now - p.createdAtSec) / 0.32)
        let scale = (0.82 + 0.18 * grow) * (cancelled ? 1 - ease(resolvedFor / 0.3) * 0.25 : 1)
        let rise = (1 - ease((now - p.createdAtSec) / 0.28)) * (above ? 8 : -8) - (p.allowsAction ? 10 * exit : 0)
        let shake = p.outcome == .cancelled && resolvedFor < 0.3 ? 5 * sin(resolvedFor * 42) * (1 - resolvedFor / 0.3) : 0
        let pill = CGRect(x: origin.x + width * (1 - scale) / 2 + shake, y: origin.y + height * (1 - scale) / 2 + rise,
                          width: width * scale, height: height * scale)

        context.drawLayer { layer in
            layer.opacity = visibility
            layer.drawLayer { shadowed in
                shadowed.addFilter(.shadow(color: .black.opacity(0.2), radius: 10, x: 0, y: 3))
                shadowed.fill(Path(roundedRect: pill, cornerRadius: min(pill.height / 2, 18), style: .continuous),
                              with: .color(Color(white: 0.985)))
            }
            // Countdown ring: a faint track and an arc that sweeps clockwise from the top.
            let rowY = detail == nil ? pill.midY : pill.minY + 18 * scale
            let c = CGPoint(x: pill.minX + padX * scale + icon * scale / 2, y: rowY)
            let rr = icon * scale / 2 - 1.5
            layer.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                         with: .color(.black.opacity(0.12)), lineWidth: 2.5)
            var arc = Path()
            arc.addArc(center: c, radius: rr, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * progress), clockwise: false)
            layer.stroke(arc, with: .color(Color(white: 0.08)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            if p.allowsAction {
                // The ring fills into a solid disc and the system checkmark wipes in, left to right.
                let fill = pop(resolvedFor / 0.22)
                let dr = (rr + 1.25) * (0.7 + 0.3 * fill)
                layer.fill(Path(ellipseIn: CGRect(x: c.x - dr, y: c.y - dr, width: dr * 2, height: dr * 2)),
                           with: .color(Color(white: 0.08).opacity(min(1, fill))))
                let mark = layer.resolve(Text(Image(systemName: "checkmark"))
                    .font(.system(size: dr * 1.0, weight: .bold)).foregroundColor(.white))
                let size = mark.measure(in: CGSize(width: 100, height: 100))
                let wipe = ease((resolvedFor - 0.06) / 0.2)
                layer.drawLayer { m in
                    m.clip(to: Path(CGRect(x: c.x - size.width / 2 - 1, y: c.y - size.height, width: (size.width + 2) * wipe, height: size.height * 2)))
                    m.draw(mark, at: c, anchor: .center)
                }
            }
            // The key to press: a keycap with a lip that goes down when Tab is pressed.
            let pressed = p.allowsAction ? 1 - ease((resolvedFor - 0.12) / 0.2) : 0
            let lip: CGFloat = 2 * (1 - pressed)
            let keyBase = CGRect(x: c.x + icon * scale / 2 + gap, y: rowY - keycap.height / 2,
                                 width: keycap.width, height: keycap.height)
            let keyRect = keyBase.offsetBy(dx: 0, dy: -lip / 2 + 1)
            layer.fill(Path(roundedRect: keyRect.offsetBy(dx: 0, dy: lip), cornerRadius: 6, style: .continuous),
                       with: .color(Color(white: 0.78)))
            layer.fill(Path(roundedRect: keyRect, cornerRadius: 6, style: .continuous),
                       with: .linearGradient(Gradient(colors: [Color(white: 0.97), Color(white: 0.90)]),
                                             startPoint: CGPoint(x: keyRect.midX, y: keyRect.minY), endPoint: CGPoint(x: keyRect.midX, y: keyRect.maxY)))
            layer.stroke(Path(roundedRect: keyRect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 5.5, style: .continuous),
                         with: .color(.black.opacity(0.10)), lineWidth: 1)
            layer.draw(key, at: CGPoint(x: keyRect.midX, y: keyRect.midY), anchor: .center)
            layer.draw(text, at: CGPoint(x: keyBase.maxX + 6, y: rowY), anchor: .leading)
            if let detail {
                layer.draw(detail, in: CGRect(x: pill.minX + padX * scale, y: rowY + 14,
                                              width: detailSize.width + 1, height: detailSize.height + 1))
            }
        }
    }
}

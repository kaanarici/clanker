import AppKit
import ClankerCore
import SwiftUI

/// The pill's words. Listening breathes. Speech is one line that inks in at a soft right edge and glides
/// left at an even pace, in a pill that holds one width while you talk. A task title comes into focus
/// from a blur. The pill sizes to what it's becoming, never to what's leaving, and the pill clips, so
/// nothing spills out as it narrows. With Reduce Motion, plain crossfades.
struct PillLabel: View {
    let content: PillContent
    let fontSize: CGFloat
    let shimmer: Bool
    let reduceMotion: Bool
    let animated: Bool
    /// Changes when the words so far were reworded, so the line dissolves to its new wording.
    var rewrites = 0

    static func speechWidth(_ fontSize: CGFloat) -> CGFloat { fontSize * 13 }

    /// The spoken line's natural width, and one follower that eases toward it every display frame. The
    /// pill's width, the line's slide and both edge fades are all read from that one value in the same
    /// frame, so they can never drift apart.
    @State private var lineWidth: CGFloat = 0
    @State private var follower = LineFollower()
    @State private var settled = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !(isHearing && animated) || settled)) { tl in
            let shown = isHearing && animated ? stepFollower(at: tl.date.timeIntervalSinceReferenceDate) : lineWidth
            sizer(shown: shown).hidden()
                .overlay { ZStack { visible(shown: shown) } }
        }
        .font(.system(size: fontSize, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .onChange(of: isHearing, initial: true) { _, hearing in
            settled = false
            if hearing { follower.reset(to: fontSize * 3) }
        }
        .onChange(of: lineWidth) { _, _ in
            if settled { settled = false }
        }
        .onChange(of: animated) { _, _ in
            if settled { settled = false }
        }
    }

    private func stepFollower(at t: Double) -> CGFloat {
        let shown = follower.step(toward: lineWidth, at: t)
        if !settled && follower.isSettled(at: lineWidth) {
            DispatchQueue.main.async {
                if follower.isSettled(at: lineWidth) { settled = true }
            }
        }
        return shown
    }

    /// The pill's width while hearing: the shown part of the line, from a short minimum up to its room.
    private func hearingWidth(_ shown: CGFloat) -> CGFloat {
        min(Self.speechWidth(fontSize), max(fontSize * 3, shown))
    }

    private var isHearing: Bool { if case .hearing = content { true } else { false } }

    /// Lays the pill out for the incoming state only; outgoing content dissolves over it.
    @ViewBuilder private func sizer(shown: CGFloat) -> some View {
        switch content {
        case .listening: Text("Listening")
        case .hearing: Color.clear.frame(width: hearingWidth(shown), height: fontSize)
        case .status(let title): status(title, shimmer: false)
        }
    }

    @ViewBuilder private func visible(shown: CGFloat) -> some View {
        switch content {
        case .listening:
            Breathing(animated: animated) { Text("Listening") }.fixedSize().transition(dissolve)
        case .hearing(let line):
            SpeechLine(text: line, fontSize: fontSize, shown: shown, width: hearingWidth(shown), natural: $lineWidth)
                .id(rewrites)
                .transition(dissolve)
        case .status(let title):
            status(title, shimmer: shimmer && animated).id(title).transition(dissolve)
        }
    }

    @ViewBuilder
    private func status(_ title: String, shimmer: Bool) -> some View {
        switch title {
        case "Muted":
            Text(title).opacity(0.7).fixedSize()
        default:
            // A long title ends on a whole word; the full title shows on hover.
            let shown = Self.fit(title, fontSize: fontSize, width: fontSize * 17)
            ShimmerText(shown, active: shimmer)
                .fixedSize()
                .help(shown == title ? "" : title)
        }
    }

    /// The title, or as many whole words of it as fit the width followed by an ellipsis.
    static func fit(_ title: String, fontSize: CGFloat, width: CGFloat) -> String {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        func fits(_ s: String) -> Bool { (s as NSString).size(withAttributes: [.font: font]).width <= width }
        if fits(title) { return title }
        var words = title.split(separator: " ")
        while words.count > 1 {
            words.removeLast()
            let s = words.joined(separator: " ").trimmingCharacters(in: .punctuationCharacters) + "…"
            if fits(s) { return s }
        }
        // One very long word: cut it where it fits.
        var cut = String(words.first ?? "")
        while cut.count > 1 && !fits(cut + "…") { cut.removeLast() }
        return cut + "…"
    }

    /// The old words leave quickly and the new ones only start arriving once they're mostly gone, so two
    /// lines never sit garbled on top of each other.
    private var dissolve: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .modifier(active: Emerge(scale: 0.96, blur: 6, offsetY: 0, anchor: .center), identity: .identity)
                .animation(.spring(response: 0.42, dampingFraction: 0.9).delay(0.1)),
            // Leaving is quicker than arriving, so the old words are gone before the new ones settle.
            removal: .modifier(active: Emerge(scale: 1.02, blur: 6, offsetY: 0, anchor: .center), identity: .identity)
                .animation(.easeOut(duration: 0.12))
        )
    }
}

/// The round mic beside the pill's right end: shown while muted (slashed) or while the pointer is over the
/// composer, to mute with. Muted, the agent hears only silence.
struct PillMicButton: View {
    let mic: PillMic
    let fontSize: CGFloat
    let side: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: mic == .muted ? "mic.slash.fill" : "mic.fill")
                .font(.system(size: fontSize * 0.85, weight: .medium))
                .foregroundStyle(mic == .live(speaking: true) ? LiveVisualTokens.accent : Color.primary.opacity(mic == .muted ? 0.9 : 0.7))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: side, height: side)
                .contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .help(mic == .muted ? "Unmute microphone" : "Mute microphone")
        .accessibilityLabel(mic == .muted ? "Unmute microphone" : "Mute microphone")
    }
}

/// The mic in the bar while it is listening: four small bars that rise with the voice.
struct VoiceBars: View {
    @Environment(\.colorScheme) private var colorScheme
    let bands: [Float]
    let still: Bool

    static func height(_ i: Int, bands: [Float]) -> CGFloat {
        let pair = bands.dropFirst(i * 2).prefix(2)
        return 6 + 8 * CGFloat(min(1, max(0, pair.max() ?? 0)))
    }

    var body: some View {
        HStack(spacing: 2.2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(colorScheme == .dark ? Color.white : .black).frame(width: 2, height: still ? 9 : Self.height(i, bands: bands))
            }
        }
        .animation(still ? nil : .easeOut(duration: 0.09), value: bands)
    }
}

/// Speech as one line. It's revealed by a soft right edge that follows the transcript on the pill's one
/// follower: while words are still arriving the edge fades them in, and once they've all arrived it's
/// crisp. Past the pill's room the line slides left under that same edge and older words fade out at
/// the left. Named apps show their icon, sized to sit inside the line so it never changes height.
struct SpeechLine: View {
    let text: String
    let fontSize: CGFloat
    /// How much of the line is shown, and the pill's width for it: both from the pill's follower.
    let shown: CGFloat
    let width: CGFloat
    @Binding var natural: CGFloat

    /// Plenty for one utterance; past this the oldest words, long out of sight, are let go.
    private static let keep = 80
    @State private var lineCache = LineCache()

    private final class LineCache {
        var text = ""
        var fontSize: CGFloat = 0
        var rendered = Text(verbatim: "")
    }

    var body: some View {
        let scroll = max(0, shown - width)
        let feather = min(fontSize * 2, width / 2)
        // The right edge fades exactly like the left: fully soft whenever words run past it, easing off over
        // the last few points as the line catches up, so a settled line ends crisp.
        let arriving = min(1, max(0, (natural - shown) / 3))
        let leaving = min(1, scroll / feather)
        renderedLine()
            .fixedSize()
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { natural = $0 }
            .offset(x: -scroll)
            .frame(width: width, alignment: .leading)
            .clipped()
            .mask {
                LinearGradient(stops: [
                    .init(color: .black.opacity(1 - leaving), location: 0),
                    .init(color: .black, location: feather / width),
                    .init(color: .black, location: 1 - feather / width),
                    .init(color: .black.opacity(1 - arriving), location: 1),
                ], startPoint: .leading, endPoint: .trailing)
            }
    }

    private func renderedLine() -> Text {
        if lineCache.text == text && lineCache.fontSize == fontSize {
            return lineCache.rendered
        }
        let all = text.split(separator: " ").map(String.init)
        let rendered = line(all, from: max(0, all.count - Self.keep))
        lineCache.text = text
        lineCache.fontSize = fontSize
        lineCache.rendered = rendered
        return rendered
    }

    /// The words, with a named app's icon before its name.
    private func line(_ all: [String], from first: Int) -> Text {
        let apps = Dictionary(AppLexicon.shared.matches(in: all).filter { $0.words.lowerBound >= first }.map { ($0.words.lowerBound, $0) },
                              uniquingKeysWith: { a, _ in a })
        var out = Text(verbatim: "")
        var i = first
        while i < all.count {
            if i > first { out = Text("\(out)\(Text(verbatim: apps[i] != nil ? " \u{200A}" : " "))") }
            if let app = apps[i] {
                let icon = Self.appIcon(AppLexicon.shared.icon(app.name, size: Self.iconSide(fontSize)), fontSize: fontSize)
                out = Text("\(out)\(icon)\u{2009}\(Text(verbatim: all[app.words].joined(separator: " ")))")
                i = app.words.upperBound
            } else {
                out = Text("\(out)\(Text(verbatim: all[i]))")
                i += 1
            }
        }
        return out
    }
}

extension SpeechLine {
    /// Sits on the baseline a little taller than the capitals and below the line's ascent. Any baseline
    /// offset would make the line taller (and the words hop when the icon appears), so there's none.
    static func iconSide(_ fontSize: CGFloat) -> CGFloat { (fontSize * 0.82).rounded() }

    static func appIcon(_ image: NSImage, fontSize: CGFloat) -> Text {
        Text(Image(nsImage: image))
    }
}

/// A critically damped spring, stepped once per display frame. Re-targeting keeps its velocity, so bursts
/// of recognition blend into one even motion.
final class LineFollower {
    private var x: CGFloat = 0
    private var v: CGFloat = 0
    private var last: Double?

    func reset(to value: CGFloat) {
        x = value
        v = 0
        last = nil
    }

    /// Nothing left to slide, so nothing to redraw.
    func isSettled(at target: CGFloat) -> Bool { last != nil && abs(target - x) < 0.25 && abs(v) < 1 }

    func step(toward target: CGFloat, at t: Double) -> CGFloat {
        let dt = CGFloat(min(1.0 / 30, max(0, t - (last ?? t))))
        last = t
        let w: CGFloat = 9
        v += (w * w * (target - x) - 2 * w * v) * dt
        x += v * dt
        return x
    }
}

/// Text that breathes softly, as if waiting to hear you.
private struct Breathing<Content: View>: View {
    let animated: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if animated {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                content.opacity(0.72 + 0.2 * sin(t * 2 * .pi / 3.2))
            }
        } else {
            content.opacity(0.82)
        }
    }
}

/// Text with a soft highlight sweeping across it while something is in progress.
struct ShimmerText: View {
    let text: String
    let active: Bool

    init(_ text: String, active: Bool) {
        self.text = text
        self.active = active
    }

    /// Always the same view: the sweep pauses and flattens when inactive, so turning it on or off never
    /// swaps one text for another mid-animation (which leaves a ghost of the old one fading behind).
    var body: some View {
        TimelineView(.animation(paused: !active)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
            let x = -0.4 + 1.8 * t
            Text(text).foregroundStyle(LinearGradient(
                stops: [
                    .init(color: .primary.opacity(active ? 0.84 : 1), location: 0),
                    .init(color: .primary, location: 0.5),
                    .init(color: .primary.opacity(active ? 0.84 : 1), location: 1)
                ],
                startPoint: UnitPoint(x: x - 0.35, y: 0.5),
                endPoint: UnitPoint(x: x + 0.35, y: 0.5)
            ))
        }
    }
}

/// Scale + blur + offset + fade used for things that bloom into place.
struct Emerge: ViewModifier {
    var scale: CGFloat
    var blur: CGFloat
    var offsetY: CGFloat
    var anchor: UnitPoint
    var opacity: Double = 0
    var offsetX: CGFloat = 0

    static let identity = Emerge(scale: 1, blur: 0, offsetY: 0, anchor: .center, opacity: 1)

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: anchor)
            .blur(radius: blur)
            .offset(x: offsetX, y: offsetY)
            .opacity(opacity)
    }
}

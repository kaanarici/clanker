import AppKit
import ClankerCore
import SwiftUI

/// Helpers as teammates: small tinted glass marbles (miniature orbs) resting on a ring over the main
/// orb's shoulders. They are an overlay on the orb, so the orb and its pill never shift. A helper's
/// cursor launches out of its marble and shrinks back into it. Hovering a marble opens a small glass
/// tag with its name and a quiet × that stops just that helper.
struct TeammateMarbles: View {
    let helpers: [HelperSummary]
    var animated = true
    var externalHover: String? = nil
    var useExternalHover = false
    /// Where each marble rests from the orb's centre: its shoulders by default, beside the bar when typing.
    var offset: (Int, Int) -> CGVector = TeammateSlots.offset(index:count:)
    let onStop: (String) -> Void
    @State private var localHoveredID: String?

    init(
        helpers: [HelperSummary],
        animated: Bool = true,
        externalHover: String? = nil,
        useExternalHover: Bool = false,
        initialHover: String? = nil,
        offset: @escaping (Int, Int) -> CGVector = TeammateSlots.offset(index:count:),
        onStop: @escaping (String) -> Void
    ) {
        self.offset = offset
        self.helpers = helpers
        self.animated = animated
        self.externalHover = externalHover
        self.useExternalHover = useExternalHover
        self.onStop = onStop
        _localHoveredID = State(initialValue: initialHover)
    }

    private var hoveredID: String? {
        useExternalHover ? externalHover : localHoveredID
    }

    var body: some View {
        ZStack {
            ForEach(Array(helpers.enumerated()), id: \.element.id) { index, helper in
                let o = offset(index, helpers.count)
                // The sphere stays on its slot; the tag opens away from it on whichever side has room.
                let outward = VoiceOrb.tagOpensOutward(dx: o.dx, name: helper.name)
                let right = (o.dx >= 0) == outward
                marble(helper, tagOnRight: right, lift: VoiceOrb.tagLift(dy: o.dy, outward: outward, editor: VoiceOrb.besideEditor(dx: o.dx)))
                    .frame(width: 0, height: TeammateSlots.marbleDiameter, alignment: right ? .leading : .trailing)
                    .offset(x: right ? -TeammateSlots.marbleDiameter / 2 : TeammateSlots.marbleDiameter / 2)
                    .offset(x: o.dx, y: o.dy)
                    .zIndex(hoveredID == helper.id ? 1 : 0)
                    .transition(.asymmetric(
                        // Splits off the main orb and rolls out to its slot.
                        insertion: .modifier(active: MarbleSpread(t: 0, offset: o), identity: MarbleSpread(t: 1, offset: .zero)),
                        // Waits a beat for its cursor to land, then folds away.
                        removal: .scale(scale: 0.2).combined(with: .opacity).animation(.easeIn(duration: 0.18).delay(0.22))
                    ))
            }
        }
        .animation(animated ? .spring(response: 0.5, dampingFraction: 0.72) : nil, value: helpers.map(\.id))
        .animation(animated ? .spring(response: 0.26, dampingFraction: 0.84) : nil, value: hoveredID)
    }

    private func marble(_ helper: HelperSummary, tagOnRight right: Bool, lift: CGFloat) -> some View {
        let hover = hoveredID == helper.id
        return HStack(spacing: 6) {
            if !right && hover { tag(helper).offset(y: -lift) }
            // Each part hit-tests where it is drawn: a lifted tag's Stop works, and the glass it rose
            // off stays reachable between them.
            sphere(helper)
                .scaleEffect(hover ? 1.14 : 1)
                .contentShape(Rectangle())
            if right && hover { tag(helper).offset(y: -lift) }
        }
        .fixedSize()
        .onHover { inside in
            guard !useExternalHover else { return }
            let update = {
                localHoveredID = inside ? helper.id : (localHoveredID == helper.id ? nil : localHoveredID)
            }
            if animated {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.84), update)
            } else {
                update()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Helper \(helper.name)")
    }

    private func sphere(_ helper: HelperSummary) -> some View {
        let d = TeammateSlots.marbleDiameter
        let tint = helper.color.swiftUIColor
        return LuminousVoiceOrbView(voiceLevel: 0.15, isListening: false, phase: 0.8, size: d, animated: animated)
            .hueRotation(helper.color.hueAngle)
            .saturation(helper.phase == .done ? 0.55 : 1.1)
            .background {
                // Coloured light spilling onto the glass under it.
                Circle().fill(tint.opacity(0.45)).blur(radius: 5).scaleEffect(1.25)
            }
            .overlay {
                if helper.phase == .waitingForConfirm { WaitingRing(tint: tint, animated: animated) }
            }
            .frame(width: d, height: d)
    }

    func tag(_ helper: HelperSummary) -> some View {
        HStack(spacing: 6) {
            Text(helper.name)
                .font(.system(size: VoiceOrb.tagFontSize, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                // Never wider than the poll's hit area and the panel's room for it; a very wide name truncates.
                .frame(maxWidth: VoiceOrb.tagSpan(name: helper.name) - 35, alignment: .leading)
            Button { onStop(helper.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Stop \(helper.name)")
            .accessibilityLabel("Stop helper \(helper.name)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: VoiceOrb.tagHeight)
        .liveGlass(Capsule(), interactive: true)
        .transition(.scale(scale: 0.6, anchor: .center).combined(with: .opacity))
    }
}

/// Pulls a marble back to the main orb's centre, small and clear, so inserting it rolls it out to its slot.
private struct MarbleSpread: ViewModifier {
    var t: CGFloat
    let offset: CGVector
    func body(content: Content) -> some View {
        content
            .scaleEffect(0.3 + 0.7 * t)
            .opacity(Double(min(1, t * 1.6)))
            .offset(x: -offset.dx * (1 - t), y: -offset.dy * (1 - t))
    }
}

/// A slow breathing ring while a helper waits for the user to confirm.
private struct WaitingRing: View {
    let tint: Color
    let animated: Bool
    @State private var on = false
    var body: some View {
        Circle()
            .strokeBorder(tint.opacity(on ? 0.0 : 0.85), lineWidth: 1.5)
            .scaleEffect(on ? 1.7 : 1.05)
            .onAppear {
                guard animated else { return }
                withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { on = true }
            }
    }
}

// MARK: - Inline Action Review Card

/// A quiet row under the composer: what will happen and where, then [tab] Allow [esc] Cancel, the same words and
/// order as the overlay's key bar. It never takes focus; Tab and Esc reach the controller whatever is focused.
/// Long text shortens from the middle so the action and its destination both stay visible, and a disclosure
/// opens the whole decision in place (bounded, scrolling past ~10 lines) while the keys stay put.
public struct ActionReviewCardView: View {
    public let review: ActionReviewRequest
    public var onApprove: () -> Void
    public var onCancel: () -> Void
    /// The person scrolled or paged the long list themselves; never layout, redraw or hover.
    public var onScroll: (() -> Void)?
    @State private var expanded: Bool
    @Environment(\.liveStaticRender) private var isStatic

    /// How the row first appears. A reusable row starts compact; the composer, where this is the decision being
    /// asked right now, opens in full whenever the compact row would cut the action or leave out its destination.
    public enum InitialDetail: Sendable { case compact, fullWhenClipped }

    public init(review: ActionReviewRequest, expanded: Bool = false, initialDetail: InitialDetail = .compact,
                onApprove: @escaping () -> Void, onCancel: @escaping () -> Void, onScroll: (() -> Void)? = nil) {
        self.review = review
        self.onScroll = onScroll
        self._expanded = State(initialValue: expanded)
        self.onApprove = onApprove
        self.onCancel = onCancel
        if initialDetail == .fullWhenClipped, overflows { self._expanded = State(initialValue: true) }
    }

    static let width: CGFloat = 380
    static let primaryFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let detailFont = NSFont.systemFont(ofSize: 11.5)
    static let fullMaxHeight: CGFloat = 170
    static let detailLineHeight = NSLayoutManager().defaultLineHeight(for: detailFont)
    static let disclosureWidth: CGFloat = 22
    /// [tab] Allow [esc] Cancel as KeyHintButton lays them out.
    static let keysWidth: CGFloat = {
        func button(_ key: String, _ label: String, _ weight: NSFont.Weight) -> CGFloat {
            7 + ConfirmPill.measure(key, font: .systemFont(ofSize: 9.5, weight: .semibold)).width + 8 + 5
                + ConfirmPill.measure(label, font: .systemFont(ofSize: 12, weight: weight)).width + 10
        }
        return button("tab", "Allow", .semibold) + 2 + button("esc", "Cancel", .medium)
    }()
    /// Room for the one-line text at rest: the row minus its padding, gaps, disclosure and keys.
    static let textWidth: CGFloat = width - 14 - 6 - 8 * 2 - disclosureWidth - keysWidth

    /// The title names the action; the summary only adds a second line when it says something more.
    var headline: String {
        let title = review.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? review.summary : title
    }

    var detail: String? {
        let summary = review.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty || summary == headline ? nil : summary
    }

    /// What the row shows: a generic kind heading ("Keyboard shortcut", "Hotkey") gives way to the summary
    /// that names the action, so the row reads "Quit app (⌘Q)?" rather than a label above it.
    var lines: (primary: String, secondary: String?) {
        guard let detail else { return (headline, nil) }
        let generic = ["keyboard shortcut", review.kind.rawValue.lowercased()]
        return generic.contains(headline.lowercased()) ? (detail, nil) : (headline, detail)
    }

    /// Where it lands: the reviewed window, unless the text already names it. "Quit app (⌘Q)?" alone never says which.
    /// A whole-screen snapshot ("screen-…") carries a display name, not a window, so it names no destination.
    var destination: String? {
        guard !review.sourceObservation.snapshotID.hasPrefix("screen-") else { return nil }
        let window = review.sourceObservation.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !window.isEmpty, ![lines.primary, lines.secondary].contains(where: { $0?.localizedCaseInsensitiveContains(window) == true })
        else { return nil }
        return "In \(window)"
    }

    /// The row at rest: the action, then a second line with more detail or, failing that, the destination.
    var shown: (primary: String, secondary: String?) { (lines.primary, lines.secondary ?? destination) }

    /// Everything the decision says; always reachable through the disclosure, the tooltip and VoiceOver.
    var fullDecision: String { [lines.primary, lines.secondary, destination].compactMap { $0 }.joined(separator: "\n") }

    /// The lines the row at rest cuts or leaves out; the disclosure shows exactly these, in full.
    var hiddenLines: [String] {
        let fits = { (text: String, font: NSFont) in ConfirmPill.measure(text, font: font).width <= Self.textWidth }
        var hidden = fits(shown.primary, Self.primaryFont) ? [] : [shown.primary]
        if let second = shown.secondary, !fits(second, Self.detailFont) { hidden.append(second) }
        if lines.secondary != nil, let destination { hidden.append(destination) }
        return hidden
    }

    /// True when the row at rest cannot show the whole decision, so it offers the disclosure.
    var overflows: Bool { !hiddenLines.isEmpty }

    /// Opened, the top line is only ever an intact heading: the action when it fits whole, otherwise a plain
    /// "Confirm action". Nothing clipped is repeated above the full text.
    var expandedHeading: String {
        ConfirmPill.measure(lines.primary, font: Self.primaryFont).width <= Self.textWidth ? lines.primary : "Confirm action"
    }

    /// Opened, the body is the rest of the decision in full, once: everything the heading does not already say.
    var expandedBody: String {
        let all = [lines.primary, lines.secondary, destination].compactMap { $0 }
        return (expandedHeading == lines.primary ? Array(all.dropFirst()) : all).joined(separator: "\n")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    // The action reads from its verb; the second line keeps both ends of a long window name.
                    Text(expanded ? expandedHeading : shown.primary)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .truncationMode(.tail)
                    if !expanded, let detail = shown.secondary {
                        Text(detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            // A window name keeps both ends; a sentence reads from its start.
                            .truncationMode(lines.secondary == nil ? .middle : .tail)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(fullDecision)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Confirm: \(fullDecision.replacingOccurrences(of: "\n", with: ". "))")

                if overflows || expanded {
                    Button { expanded.toggle() } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.disclosureWidth, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityLabel(expanded ? "Hide full action" : "Show full action")
                }

                HStack(spacing: 2) {
                    KeyHintButton(key: "tab", label: "Allow", prominent: true, action: onApprove)
                    KeyHintButton(key: "esc", label: "Cancel", prominent: false, action: onCancel)
                }
            }
            .frame(minHeight: 40)

            if expanded {
                Group {
                    if Self.textHeight(expandedBody) <= Self.fullMaxHeight {
                        fullText(expandedBody)
                    } else {
                        // Past the cap the list scrolls behind a scroller that stays drawn, so the overflow shows and a
                        // click reaches all of it even without a wheel; where it lands stays in view underneath.
                        let split = expandedSplit
                        let room = max(60, Self.fullMaxHeight - (split.pinned.map { Self.textHeight($0) + 4 } ?? 0))
                        // Whole lines only, so neither resting end shows a line sliced through its middle.
                        let cap = (room / Self.detailLineHeight).rounded(.down) * Self.detailLineHeight
                        VStack(alignment: .leading, spacing: 4) {
                            // Image renders can't draw AppKit views.
                            if isStatic { ScrollView { fullText(split.text) }.frame(height: cap) }
                            else { ScrollingText(text: split.text, onScroll: onScroll).frame(height: cap) }
                            if let pinned = split.pinned { fullText(pinned) }
                        }
                    }
                }
                .frame(maxHeight: Self.fullMaxHeight, alignment: .top)
                .padding(.trailing, 8)
                .padding(.bottom, 12)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 40)
        .frame(maxWidth: Self.width)
        .liveGlass(RoundedRectangle(cornerRadius: expanded ? 18 : 100, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Confirmation")
    }

    /// The opened body split into what may scroll and the destination line that never does.
    var expandedSplit: (text: String, pinned: String?) {
        guard let destination, expandedBody.hasSuffix("\n" + destination) else { return (expandedBody, nil) }
        return (String(expandedBody.dropLast(destination.count + 1)), destination)
    }

    static func textHeight(_ text: String) -> CGFloat { ConfirmPill.wrapped(text, font: detailFont, width: width - 28).height }

    private func fullText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

/// Read-only text in a native scroll view whose scroller is always drawn: a knob that shows there is more and a
/// track that pages on click, so the whole list is reachable by mouse with or without a wheel.
struct ScrollingText: NSViewRepresentable {
    let text: String
    var onScroll: (() -> Void)?

    /// Reports only input the person gave: one call per wheel or trackpad gesture (momentum excluded) and one per
    /// click or drag on the scroller. Programmatic scrolling, layout and hover never reach these overrides.
    final class UserScrollView: NSScrollView {
        var onScroll: (() -> Void)?
        override func scrollWheel(with event: NSEvent) {
            super.scrollWheel(with: event)
            if event.phase == .began || event.phase.isEmpty && event.momentumPhase.isEmpty { onScroll?() }
        }
    }

    final class QuietScroller: NSScroller {
        var onScroll: (() -> Void)?
        override class var isCompatibleWithOverlayScrollers: Bool { false }
        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            onScroll?()
        }
        override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: slotRect.insetBy(dx: 4, dy: 2), xRadius: 3.5, yRadius: 3.5).fill()
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        // AppKit's own text setup, moved into a scroll view that can tell the person's input from layout.
        let stock = NSTextView.scrollableTextView()
        let scroll = UserScrollView(frame: stock.frame)
        scroll.hasVerticalScroller = true
        let view = stock.documentView as! NSTextView
        scroll.documentView = view
        scroll.verticalScroller = QuietScroller()
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        scroll.drawsBackground = false
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.font = .systemFont(ofSize: 11.5)
        view.textColor = .textColor
        view.setAccessibilityLabel("Full action")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        if view.string != text { view.string = text }
        (scroll as? UserScrollView)?.onScroll = onScroll
        (scroll.verticalScroller as? QuietScroller)?.onScroll = onScroll
    }
}

/// A small capsule that shows its key, for a click that does what the key does.
private struct KeyHintButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let key: String
    let label: String
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(key)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 4)
                    .frame(height: 15)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.tertiary, lineWidth: 0.8))
                    .foregroundStyle(prominent ? AnyShapeStyle(face.opacity(0.6)) : AnyShapeStyle(.secondary))
                Text(label).font(.system(size: 12, weight: prominent ? .semibold : .medium))
            }
            .foregroundStyle(prominent ? AnyShapeStyle(face) : AnyShapeStyle(.primary))
            .padding(.leading, 7)
            .padding(.trailing, 10)
            .frame(height: 28)
            .background { if prominent { Capsule().fill(fill) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .accessibilityLabel(label)
        .accessibilityHint("Or press \(key == "tab" ? "Tab" : "Escape")")
    }

    /// Inverted per appearance like the Stop button, so the yes stays readable on any glass.
    private var fill: Color { colorScheme == .dark ? .white : .black }
    private var face: Color { colorScheme == .dark ? LiveVisualTokens.stopFace : .white }
}

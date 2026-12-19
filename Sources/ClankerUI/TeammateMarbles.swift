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

public struct ActionReviewCardView: View {
    public let review: ActionReviewRequest
    public var onApprove: () -> Void
    public var onCancel: () -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Confirm before continuing")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Text(review.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .liveGlass(Capsule(), interactive: true)
                Button("Approve", action: onApprove)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LiveVisualTokens.stopFace)
                    .padding(.horizontal, 16)
                    .frame(height: 28)
                    .background(Capsule().fill(.white))
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 340)
        .liveGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

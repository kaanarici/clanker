import SwiftUI

/// The glanceable card shown while a dialog in another app blocks the task, and the
/// small working pill it settles into once the dismissal is verified.
/// Return asks for a recheck; Escape stops. Neither button acts on the other app.
public struct DialogInterventionView: View {
    public let phase: InterventionPhase
    public var icon: Image?
    public var onRecheck: () -> Void
    public var onStop: () -> Void

    /// For rendering checks; the live view follows the system setting.
    public var forceReducedMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { forceReducedMotion || systemReduceMotion }

    public init(phase: InterventionPhase, icon: Image? = nil, forceReducedMotion: Bool = false,
                onRecheck: @escaping () -> Void, onStop: @escaping () -> Void) {
        self.phase = phase
        self.icon = icon
        self.forceReducedMotion = forceReducedMotion
        self.onRecheck = onRecheck
        self.onStop = onStop
    }

    public var body: some View {
        // Each transition carries its own animation: a Group hands `.animation` to its children,
        // so without that the card-to-pill swap snapped instead of animating.
        Group {
            if let (dialog, state) = cardContent {
                // One branch for every card state, so a state change updates the card in place.
                InterventionCard(dialog: dialog, state: state, icon: icon, reduceMotion: reduceMotion,
                                 onRecheck: onRecheck, onStop: onStop)
                    .transition(handoff)
            } else if case let .working(app) = phase {
                WorkingPill(appName: app, icon: icon, reduceMotion: reduceMotion)
                    .transition(handoff)
            } else {
                StoppedPill()
                    .transition(handoff)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.38, dampingFraction: 0.86),
                   value: phaseKey)
    }

    private var cardContent: (BlockingDialog, CardState)? {
        switch phase {
        case let .blocked(dialog, note): (dialog, .waiting(note))
        case let .checking(dialog): (dialog, .checking)
        case let .resuming(dialog): (dialog, .resuming)
        case .working, .stopped: nil
        }
    }

    /// The leaving surface is gone before the arriving one shows, so their text never overlaps.
    private var handoff: AnyTransition {
        let arrive: AnyTransition = reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .top))
        return .asymmetric(
            insertion: arrive.animation((reduceMotion ? Animation.easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.9)).delay(0.11)),
            removal: .opacity.animation(.easeIn(duration: 0.1)))
    }

    private var phaseKey: String {
        switch phase {
        case .working: "working"
        case .stopped: "stopped"
        case let .blocked(_, note): "blocked-\(String(describing: note))"
        case .checking: "checking"
        case .resuming: "resuming"
        }
    }
}

public extension DialogInterventionView {
    /// The size the card really lays out at for this dialog: the tallest of its card states,
    /// so a placement made while blocked still holds while checking and resuming.
    @MainActor static func cardSize(for dialog: BlockingDialog, icon: Image? = nil) -> CGSize {
        [InterventionPhase.blocked(dialog, note: .stillOpen), .checking(dialog), .resuming(dialog)].reduce(.zero) { size, phase in
            let fit = NSHostingView(rootView: DialogInterventionView(phase: phase, icon: icon, onRecheck: {}, onStop: {})).fittingSize
            return CGSize(width: max(size.width, fit.width), height: max(size.height, fit.height))
        }
    }
}

/// Offers its content at most `max` points of width and takes only what the content uses.
struct WidthCap: Layout {
    let max: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: min(proposal.width ?? max, max), height: proposal.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

enum CardState: Equatable {
    case waiting(InterventionNote?)
    case checking
    case resuming
}

/// Text and fill colours with a measured contrast of at least 4.5:1 on the card fill in both
/// appearances. The system's secondary label, orange and green come out near 2–4:1 on a light card.
/// Hues stay the system's meaning: blue acts, orange needs attention, green is done.
enum Ink {
    static let secondary = adaptive(light: 0x55_55_5A, dark: 0xB8_B8_BD)
    static let attention = adaptive(light: 0xA3_4A_00, dark: 0xFF_AD_3D)
    static let success = adaptive(light: 0x1A_76_33, dark: 0x5B_DB_7A)
    /// Fill behind white button text.
    static let action = adaptive(light: 0x00_62_CC, dark: 0x00_62_CC)
    static let quietFill = adaptive(light: 0xE6_E6_E9, dark: 0x3A_3A_3E)
    static let quietFillPressed = adaptive(light: 0xD4_D4_D8, dark: 0x4A_4A_4F)
    /// Keyboard focus ring, at least 3:1 on the card. The system ring measured about 2.2:1 (light)
    /// and 2.6:1 (dark) here, and in dark it ran into the blue fill of Check again.
    static let focusRing = adaptive(light: 0x00_62_CC, dark: 0x4D_A3_FF)

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

struct InterventionCard: View {
    let dialog: BlockingDialog
    let state: CardState
    let icon: Image?
    let reduceMotion: Bool
    let onRecheck: () -> Void
    let onStop: () -> Void
    /// The button holding keyboard focus. Read here, on the buttons themselves: inside a button style,
    /// `isFocused` reports a focused ancestor instead and would ring both buttons.
    @FocusState private var focus: CardAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                AppTile(appName: dialog.appName, icon: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(dialog.appName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Ink.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(headline)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(spokenHeadline)
                    Text(state == .resuming ? "Continuing with the remaining steps." : dialog.instruction)
                        .font(.callout)
                        .foregroundStyle(Ink.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)

            footer
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
        .background(CardSurface())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Clanker needs you")
        .onChange(of: state) { _, new in
            if let line = announcement(new) {
                AccessibilityNotification.Announcement(line).post()
            }
        }
    }

    private func announcement(_ state: CardState) -> String? {
        switch state {
        case .waiting(.stillOpen?): "The dialog is still open."
        case .waiting(.inconclusive?): "Couldn’t confirm the dialog closed."
        case .resuming: "Dialog closed. Clanker is back to work."
        default: nil
        }
    }

    /// "Answer", not "Close": the instruction usually asks for a choice (Save or Don't Save),
    /// and closing the window would contradict it.
    private var headline: String {
        if state == .resuming { return "Back to work" }
        guard let title = dialog.dialogTitle, !title.isEmpty else { return "Answer the open dialog" }
        return "Answer “\(Self.shortened(title))”"
    }

    private var spokenHeadline: String {
        if state == .resuming { return "Back to work" }
        guard let title = dialog.dialogTitle, !title.isEmpty else { return "Answer the open dialog in \(dialog.appName)" }
        return "Answer \(title)"
    }

    /// Cuts a long dialog title at a word so the closing quote stays visible within two lines.
    static func shortened(_ title: String, limit: Int = 48) -> String {
        guard title.count > limit else { return title }
        let cut = title.prefix(limit)
        let word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 8) {
            status
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
            if state != .resuming {
                Button("Stop", role: .cancel, action: onStop)
                    .buttonStyle(CardButtonStyle(prominent: false, focused: focus == .stop))
                    .focusEffectDisabled()
                    .focused($focus, equals: .stop)
                    .keyboardShortcut(.cancelAction)
                    .help("Stop the task. Nothing in \(dialog.appName) is changed.")
                // `.disabled` alone still lets Space through when this button held focus as checking began.
                Button {
                    if state != .checking { onRecheck() }
                } label: {
                    Text("Check again")
                        .frame(minWidth: 86)
                }
                .buttonStyle(CardButtonStyle(prominent: true, focused: focus == .recheck))
                .focusEffectDisabled()
                .focused($focus, equals: .recheck)
                .keyboardShortcut(.defaultAction)
                .disabled(state == .checking)
                .help("Clanker continues only after it sees the dialog closed.")
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .waiting(nil):
            Label("Paused", systemImage: "pause.circle")
                .foregroundStyle(Ink.secondary)
        case .waiting(.stillOpen?):
            Label("Still open", systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(Ink.attention)
                .accessibilityLabel("The dialog is still open")
        case .waiting(.inconclusive?):
            Label("Couldn’t confirm", systemImage: "questionmark.circle")
                .foregroundStyle(Ink.secondary)
                .accessibilityLabel("Couldn’t confirm the dialog closed")
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking…")
            }
            .foregroundStyle(Ink.secondary)
            .accessibilityElement(children: .combine)
        case .resuming:
            Label("Dialog closed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Ink.success)
        }
    }
}

/// Draws the card's buttons with fixed, measured colours. The system's bordered styles go grey
/// in a panel that is never key, and a disabled one drops its label to about 2:1.
/// Prominent: white on blue. Quiet or unavailable: no accent fill, label still at least 4.5:1.
/// `focused` draws a keyboard focus ring outside the button with a gap; pair it with
/// `.focusEffectDisabled()` on the button so the fainter system ring doesn't draw as well.
struct CardButtonStyle: ButtonStyle {
    let prominent: Bool
    var focused = false
    func makeBody(configuration: Configuration) -> some View {
        CardButton(configuration: configuration, prominent: prominent, focused: focused)
    }
}

enum CardAction: Hashable { case stop, recheck }

private struct CardButton: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    let focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let accent = prominent && isEnabled
        configuration.label
            .font(.body.weight(prominent ? .semibold : .regular))
            .lineLimit(1)
            .foregroundStyle(accent ? Color.white : isEnabled ? Color.primary : Ink.secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(accent ? Ink.action : configuration.isPressed ? Ink.quietFillPressed : Ink.quietFill)
                    .brightness(accent && configuration.isPressed ? -0.08 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            // An overlay, so layout is unchanged; 1.5 pt of card shows between fill and ring.
            .overlay {
                if focused && isEnabled {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .strokeBorder(Ink.focusRing, lineWidth: 2)
                        .padding(-3.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct AppTile: View {
    let appName: String
    let icon: Image?

    var body: some View {
        Group {
            if let icon {
                icon.resizable().interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Ink.quietFill)
                    .overlay(
                        Text(String(appName.prefix(1)).uppercased())
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(Ink.secondary)
                    )
            }
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }
}

struct CardSurface: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        shape
            .fill(Color(nsColor: scheme == .dark ? .controlBackgroundColor : .windowBackgroundColor))
            .overlay(shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.16 : 0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 14, y: 6)
    }
}

struct WorkingPill: View {
    let appName: String?
    let icon: Image?
    let reduceMotion: Bool
    @State private var lit = false

    var body: some View {
        HStack(spacing: 8) {
            if let icon {
                icon.resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            } else {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .opacity(lit ? 1 : 0.45)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                    .onAppear {
                        guard !reduceMotion else { lit = true; return }
                        withAnimation(.easeInOut(duration: 0.9).repeatForever()) { lit = true }
                    }
            }
            // Only the text is capped (pill at most 340 wide); the capsule always hugs its content.
            WidthCap(max: 290) {
                Text(appName.map { "Working in \($0)" } ?? "Working")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(PillSurface())
        .accessibilityElement(children: .combine)
    }
}

struct StoppedPill: View {
    var body: some View {
        Label("Stopped", systemImage: "stop.circle")
            .font(.callout.weight(.medium))
            .foregroundStyle(Ink.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(PillSurface())
            .accessibilityLabel("Task stopped")
    }
}

/// Circular capsule on purpose: a `.continuous` capsule's hairline stroke draws a flat
/// one-pixel segment past each rounded end, which shows as a sliver beside the pill.
struct PillSurface: View {
    var body: some View {
        Capsule(style: .circular).fill(Color(nsColor: .windowBackgroundColor))
            .overlay(Capsule(style: .circular).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }
}

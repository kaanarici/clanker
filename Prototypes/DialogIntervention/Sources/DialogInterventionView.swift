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
        Group {
            switch phase {
            case let .working(app):
                WorkingPill(appName: app, icon: icon, reduceMotion: reduceMotion)
                    .transition(entering)
            case .stopped:
                StoppedPill()
                    .transition(entering)
            case let .blocked(dialog, note):
                card(dialog, state: .waiting(note))
            case let .checking(dialog):
                card(dialog, state: .checking)
            case let .resuming(dialog):
                card(dialog, state: .resuming)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.38, dampingFraction: 0.86),
                   value: phaseKey)
    }

    private var entering: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94, anchor: .top))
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

    private func card(_ dialog: BlockingDialog, state: CardState) -> some View {
        InterventionCard(dialog: dialog, state: state, icon: icon, reduceMotion: reduceMotion,
                         onRecheck: onRecheck, onStop: onStop)
            .transition(entering)
    }
}

enum CardState: Equatable {
    case waiting(InterventionNote?)
    case checking
    case resuming
}

struct InterventionCard: View {
    let dialog: BlockingDialog
    let state: CardState
    let icon: Image?
    let reduceMotion: Bool
    let onRecheck: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                AppTile(appName: dialog.appName, icon: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(dialog.appName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(headline)
                        .font(.headline)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(state == .resuming ? "Continuing with the remaining steps." : dialog.instruction)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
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

    private var headline: String {
        if state == .resuming { return "Back to work" }
        if let title = dialog.dialogTitle, !title.isEmpty { return "Close “\(title)”" }
        return "Close the open dialog"
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 8) {
            status
                .frame(maxWidth: .infinity, alignment: .leading)
            if state != .resuming {
                Button("Stop", role: .cancel, action: onStop)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.regular)
                    .help("Stop the task. Nothing in \(dialog.appName) is changed.")
                Button(action: onRecheck) {
                    Text("Check again")
                        .frame(minWidth: 86)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(state == .checking)
                .help("Clanker continues only after it sees the dialog closed.")
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .waiting(nil):
            Label("Paused", systemImage: "pause.circle")
                .foregroundStyle(.secondary)
        case .waiting(.stillOpen?):
            Label("Still open", systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
                .accessibilityLabel("The dialog is still open")
        case .waiting(.inconclusive?):
            Label("Couldn’t confirm", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Couldn’t confirm the dialog closed")
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking…")
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        case .resuming:
            Label("Dialog closed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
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
                    .fill(.quaternary)
                    .overlay(
                        Text(String(appName.prefix(1)).uppercased())
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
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
            Text(appName.map { "Working in \($0)" } ?? "Working")
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: 340)
        .fixedSize(horizontal: true, vertical: false)
        .background(Capsule(style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3))
        .accessibilityElement(children: .combine)
    }
}

struct StoppedPill: View {
    var body: some View {
        Label("Stopped", systemImage: "stop.circle")
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule(style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3))
            .accessibilityLabel("Task stopped")
    }
}

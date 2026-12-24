import ClankerCore
import SwiftUI

/// What the pill shows. Speech is one line that glides in from the right, never a jumping string.
enum PillContent: Equatable {
    case listening
    case hearing(String)
    case status(String)

    /// What the pill animates on: a change of state or title. New words while hearing are not a change of
    /// state; the speech line moves those itself, frame by frame.
    var motionKey: String {
        switch self {
        case .listening: "listening"
        case .hearing: "hearing"
        case .status(let title): "status:" + title
        }
    }
}

/// The mic beside the pill: live, to mute with, or muted.
enum PillMic: Equatable {
    case live(speaking: Bool)
    case muted
}

/// What the status pill says, in plain words. Problems (offline, no key, the limit…) are shown by the
/// issue banner instead; the pill only says what the agent is doing.
enum StatusLine {
    /// "Thinking" only appears before the task has a title, so steps never flip the pill back to it.
    /// Speech wins while the user is talking; a finished task goes straight back to rest.
    static func content(
        listening: Bool,
        muted: Bool = false,
        speaking: Bool,
        running: Bool,
        taskLabel: String,
        liveTranscript: String = ""
    ) -> PillContent {
        let spoken = spokenLine(liveTranscript)
        if listening, !spoken.isEmpty, speaking || !running { return .hearing(spoken) }
        if running { return .status(hasTitle(taskLabel) ? plain(taskLabel) : "Thinking") }
        if muted { return .status("Muted") }
        if listening { return .listening }
        // A finished task simply comes to rest; there's no separate "Done" state.
        return .status(hasTitle(taskLabel) ? plain(taskLabel) : "Ready")
    }

    static func mic(_ voice: VoiceState, speaking: Bool) -> PillMic? {
        switch voice {
        case .listening: .live(speaking: speaking)
        case .muted: .muted
        default: nil
        }
    }

    /// Live, the mic is out only while the pointer is near; muted, it stays so nobody talks to a closed mic.
    static func shownMic(_ mic: PillMic?, hovering: Bool) -> PillMic? {
        mic == .muted || hovering ? mic : nil
    }

    /// The pill's words for VoiceOver and tests.
    static func text(_ content: PillContent) -> String {
        switch content {
        case .listening: "Listening"
        case .hearing(let s): s
        case .status(let s): s
        }
    }

    /// A real title, not the resting labels the core uses between tasks.
    static func hasTitle(_ label: String) -> Bool {
        !["Ready", "Done"].contains(plain(label))
    }

    /// What's being said, as one line; the pill keeps only what it can still show.
    static func spokenLine(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// No codes or underscores ever reach the pill.
    static func plain(_ s: String) -> String {
        let words = s.replacingOccurrences(of: "_", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? "Ready" : words
    }

    /// The orb and pill look muted (not alarming) while the connection or controls are down.
    static func muted(_ issue: LiveIssue?) -> Bool {
        switch issue?.kind {
        case .offline, .reconnecting, .connectionFailed, .serviceUnavailable, .driverRestarting: true
        default: false
        }
    }

    /// "$4.12 of $30 spent"
    static func spend(_ spent: Double, of cap: Double) -> String {
        "\(dollars(spent)) of \(dollars(cap)) spent"
    }

    static func dollars(_ v: Double) -> String {
        v.rounded() == v && v >= 1 ? String(format: "$%.0f", v) : String(format: "$%.2f", v)
    }
}

/// One calm banner for whatever needs the user's attention: a title, an optional line of detail, up to
/// two buttons, and a × when it can be dismissed. A slow connection is just a quiet line. No motion
/// beyond a short fade.
package struct IssueBanner: View {
    let issue: LiveIssue
    let perform: (LiveIssue.Action) -> Void
    let dismiss: () -> Void

    package init(issue: LiveIssue, perform: @escaping (LiveIssue.Action) -> Void, dismiss: @escaping () -> Void) {
        self.issue = issue
        self.perform = perform
        self.dismiss = dismiss
    }

    package var body: some View {
        if issue.kind == .slowConnection {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark").font(.system(size: 11)).foregroundStyle(.quiet).accessibilityHidden(true)
                Text(issue.title).font(.system(size: 12, weight: .medium))
                if issue.dismissible { closeButton(size: 9) }
            }
            .padding(.leading, 12)
            .padding(.trailing, issue.dismissible ? 6 : 12)
            .frame(height: 28)
            // Its own glass: bare words are lost over a page of text.
            .liveGlass(Capsule())
            .accessibilityElement(children: .contain)
        } else {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: Self.symbol(issue.kind))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Self.attention(issue.kind) ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.quiet))
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = issue.detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.quiet)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                ForEach(Array(issue.actions.prefix(2).enumerated()), id: \.offset) { _, action in
                    Button(Self.label(action)) { perform(action) }
                        .buttonStyle(.setup(.secondary, small: true))
                }
                if issue.dismissible { closeButton(size: 10) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(width: ActionReviewCardView.width)
            .liveGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityLabel([issue.title, issue.detail].compactMap { $0 }.joined(separator: ". "))
        }
    }

    private func closeButton(size: CGFloat) -> some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: size, weight: .bold)).frame(width: 18, height: 18).contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .foregroundStyle(.quiet)
        .accessibilityLabel("Dismiss")
    }

    static func label(_ action: LiveIssue.Action) -> String {
        switch action {
        case .retry: "Try again"
        case .cancelReconnect: "Cancel"
        case .openMicrophoneSettings, .openSpeechSettings, .openScreenRecordingSettings, .openAccessibilitySettings: "Open Settings"
        case .openSpendLimit: "Change limit"
        case .enterKey: "Enter key"
        case .chooseModel: "Change model"
        }
    }

    static func symbol(_ kind: LiveIssue.Kind) -> String {
        switch kind {
        case .offline, .connectionFailed: "wifi.slash"
        case .slowConnection: "wifi.exclamationmark"
        case .reconnecting: "arrow.triangle.2.circlepath"
        case .serviceUnavailable: "cloud"
        case .keyMissing, .keyRejected: "key"
        case .limitReached: "dollarsign.circle"
        case .microphoneOff, .speechUnavailable: "mic.slash"
        case .screenRecordingOff: "rectangle.dashed"
        case .accessibilityOff: "cursorarrow.click.2"
        case .captureFailed: "camera.metering.unknown"
        case .displayChanged: "display.2"
        case .requestTooLong: "text.badge.minus"
        case .driverRestarting: "arrow.clockwise"
        case .modelUnavailable: "slider.horizontal.3"
        case .appStillOpen: "macwindow"
        case .navigationUnconfirmed: "hand.point.up.left"
        case .notHeard: "ear"
        case .notFinished: "exclamationmark.circle"
        }
    }

    /// Things only the user can fix get a warm tint; connection weather stays grey.
    static func attention(_ kind: LiveIssue.Kind) -> Bool {
        switch kind {
        case .modelUnavailable, .keyMissing, .keyRejected, .limitReached, .microphoneOff, .speechUnavailable, .screenRecordingOff, .accessibilityOff, .requestTooLong: true
        default: false
        }
    }
}

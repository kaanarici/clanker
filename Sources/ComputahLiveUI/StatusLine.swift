import ComputahLiveCore
import SwiftUI

/// What the status pill says, in plain words. Problems (offline, no key, the limit…) are shown by the
/// issue banner instead; the pill only says what the agent is doing.
enum StatusLine {
    static func text(
        listening: Bool,
        running: Bool,
        phase: AgentPhase,
        taskLabel: String,
        liveTranscript: String = ""
    ) -> String {
        let spoken = plainTranscript(liveTranscript)
        if listening, !spoken.isEmpty, !running { return spoken }
        if running, phase == .thinking { return !spoken.isEmpty && listening ? spoken : "Thinking…" }
        if running { return plain(taskLabel) }
        if listening { return "Listening" }
        return plain(taskLabel)
    }

    /// Shows the live trailing words the user is saying so the pill stays compact and legible.
    static func plainTranscript(_ s: String, maxChars: Int = 44) -> String {
        let words = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard words.count > maxChars else { return words }
        let suffix = words.suffix(maxChars)
        if let space = suffix.firstIndex(of: " ") {
            return "…" + suffix[suffix.index(after: space)...]
        }
        return "…" + suffix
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
struct IssueBanner: View {
    let issue: LiveIssue
    let perform: (LiveIssue.Action) -> Void
    let dismiss: () -> Void

    var body: some View {
        if issue.kind == .slowConnection {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark").font(.system(size: 11))
                Text(issue.title).font(.system(size: 12))
                if issue.dismissible { closeButton(size: 9) }
            }
            .foregroundStyle(Color.primary.opacity(0.72))
            .accessibilityElement(children: .combine)
        } else {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: Self.symbol(issue.kind))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Self.attention(issue.kind) ? AnyShapeStyle(Color.orange) : AnyShapeStyle(Color.primary.opacity(0.7)))
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                    if let detail = issue.detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.primary.opacity(0.72))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                ForEach(Array(issue.actions.prefix(2).enumerated()), id: \.offset) { _, action in
                    Button(Self.label(action)) { perform(action) }
                        .controlSize(.small)
                }
                if issue.dismissible { closeButton(size: 10) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(width: 340)
            .liveGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityLabel([issue.title, issue.detail].compactMap { $0 }.joined(separator: ". "))
        }
    }

    private func closeButton(size: CGFloat) -> some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: size, weight: .bold)).frame(width: 18, height: 18).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary.opacity(0.6))
        .accessibilityLabel("Dismiss")
    }

    static func label(_ action: LiveIssue.Action) -> String {
        switch action {
        case .retry: "Try Again"
        case .cancelReconnect: "Cancel"
        case .openMicrophoneSettings, .openScreenRecordingSettings, .openAccessibilitySettings: "Open Settings"
        case .openSpendLimit: "Change Limit"
        case .enterKey: "Enter Key"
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
        case .microphoneOff: "mic.slash"
        case .screenRecordingOff: "rectangle.dashed"
        case .accessibilityOff: "cursorarrow.click.2"
        case .captureFailed: "camera.metering.unknown"
        case .displayChanged: "display.2"
        case .requestTooLong: "text.badge.minus"
        case .driverRestarting: "arrow.clockwise"
        }
    }

    /// Things only the user can fix get a warm tint; connection weather stays grey.
    static func attention(_ kind: LiveIssue.Kind) -> Bool {
        switch kind {
        case .keyMissing, .keyRejected, .limitReached, .microphoneOff, .screenRecordingOff, .accessibilityOff, .requestTooLong: true
        default: false
        }
    }
}

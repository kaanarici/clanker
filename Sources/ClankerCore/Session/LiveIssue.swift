import Foundation

/// Something the person should know about right now: the connection, a permission, the key, the spend limit.
/// One at a time; the controller publishes it as `issue` and acts on its buttons through `perform(_:)`.
public struct LiveIssue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case offline, slowConnection, reconnecting(secondsLeft: Int), connectionFailed, serviceUnavailable,
             keyMissing, keyRejected, limitReached, microphoneOff, speechUnavailable, screenRecordingOff, accessibilityOff, captureFailed,
             displayChanged, requestTooLong, driverRestarting, modelUnavailable, appStillOpen, navigationUnconfirmed, notHeard, notFinished
    }

    public enum Action: Equatable, Sendable {
        case retry, cancelReconnect, openMicrophoneSettings, openSpeechSettings, openScreenRecordingSettings, openAccessibilitySettings,
             openSpendLimit, enterKey, chooseModel
    }

    public let kind: Kind
    public let title: String
    public let detail: String?
    public let actions: [Action]
    public let dismissible: Bool

    public init(kind: Kind, title: String, detail: String? = nil, actions: [Action] = [], dismissible: Bool = false) {
        (self.kind, self.title, self.detail, self.actions, self.dismissible) = (kind, title, detail, actions, dismissible)
    }

    /// The standard wording and buttons for each kind.
    public init(_ kind: Kind) {
        switch kind {
        case .offline:
            self.init(kind: kind, title: "You’re offline", detail: "The task is paused and picks up when you’re back online.")
        case .slowConnection:
            self.init(kind: kind, title: "Slow connection", detail: "Replies are taking longer than usual.", dismissible: true)
        case .reconnecting(let s):
            self.init(kind: kind, title: "Reconnecting in \(s)s", actions: [.cancelReconnect])
        case .connectionFailed:
            self.init(kind: kind, title: "Can’t connect", detail: "Check your internet connection.", actions: [.retry])
        case .serviceUnavailable:
            self.init(kind: kind, title: "The model isn’t available right now", detail: "Try again in a moment.", actions: [.retry])
        case .keyMissing: self = .keyMissing(for: .openAIResponses)
        case .keyRejected: self = .keyRejected(for: .openAIResponses)
        case .limitReached:
            self.init(kind: kind, title: "Spending limit reached", detail: "Raise the limit to continue this task.", actions: [.openSpendLimit])
        case .speechUnavailable:
            self.init(kind: kind, title: "Voice couldn’t start", detail: "Check your voice settings or type your request.", dismissible: true)
        case .microphoneOff:
            self.init(kind: kind, title: "Microphone access is off", detail: "Allow microphone access to use voice.", actions: [.openMicrophoneSettings])
        case .screenRecordingOff:
            self.init(kind: kind, title: "Screen Recording is off", detail: "Allow Screen Recording so it can see your screen.", actions: [.openScreenRecordingSettings])
        case .accessibilityOff:
            self.init(kind: kind, title: "Accessibility is off", detail: "Allow Accessibility so it can click and type.", actions: [.openAccessibilitySettings])
        case .captureFailed:
            self.init(kind: kind, title: "Couldn’t capture the screen", detail: "Try again in a moment.", actions: [.retry], dismissible: true)
        case .displayChanged:
            self.init(kind: kind, title: "Your displays changed", detail: "Continuing on the screens you have now.", dismissible: true)
        case .requestTooLong:
            self.init(kind: kind, title: "That request is too long", detail: "Shorten it and send it again.", dismissible: true)
        case .navigationUnconfirmed, .notHeard, .notFinished:
            self.init(kind: kind, title: "Couldn’t confirm a change", dismissible: true)
        case .appStillOpen:
            self.init(kind: kind, title: "The app is still open", detail: "Check the app for a save prompt.", dismissible: true)
        case .modelUnavailable:
            self.init(kind: kind, title: "Check your model", detail: "Choose a model that accepts screenshots and tool calls.", actions: [.chooseModel], dismissible: true)
        case .driverRestarting:
            self.init(kind: kind, title: "Restarting the controls", detail: "The task continues in a moment.")
        }
    }

    /// The provider's name, with OpenAI's for practice, and whether it is another one.
    private static func named(_ provider: ModelProviderKind) -> (name: String, isOther: Bool) {
        let isOther = provider != .openAIResponses && provider != .offlineRehearsal
        return (isOther ? provider.shortName : ModelProviderKind.openAIResponses.shortName, isOther)
    }

    public static func keyMissing(for provider: ModelProviderKind) -> LiveIssue {
        let (name, isOther) = named(provider)
        return LiveIssue(kind: .keyMissing, title: "Add your \(name) key",
                         detail: "A key is needed to see and act on your screen\(isOther ? " with \(name)" : "").", actions: [.enterKey])
    }

    public static func keyRejected(for provider: ModelProviderKind) -> LiveIssue {
        let (name, isOther) = named(provider)
        return LiveIssue(kind: .keyRejected, title: "Your \(name) key was rejected",
                         detail: isOther ? "Check your \(name) key or model settings to continue." : "Add a new key to continue.", actions: [.enterKey])
    }

    public static func quotaExhausted(for provider: ModelProviderKind) -> LiveIssue {
        let name = named(provider).name
        return LiveIssue(kind: .serviceUnavailable, title: "Your \(name) account is out of credit",
                         detail: "Add credit to your \(name) account, then try again.", actions: [.retry])
    }
}

public extension LiveIssue.Action {
    /// The System Settings page for a permission button, if this is one.
    var settingsURL: URL? {
        let page: String
        switch self {
        case .openSpeechSettings: page = "SpeechRecognition"
        case .openMicrophoneSettings: page = "Microphone"
        case .openScreenRecordingSettings: page = "ScreenCapture"
        case .openAccessibilitySettings: page = "Accessibility"
        default: return nil
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(page)")
    }
}

public extension Notification.Name {
    /// Posted by `perform(.enterKey)` and `perform(.openSpendLimit)` so the UI opens the right place.
    static let liveIssueEnterKey = Notification.Name("ComputahLive.issue.enterKey")
    static let openClankerSettings = Notification.Name("ComputahLive.openSettings")
}

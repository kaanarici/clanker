import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

/// The composer in every state a person meets, in every look, and the moments between states.
@MainActor
extension Shots {
    static let running: (LiveCompanionController) -> Void = { $0.isSessionRunning = true; $0.taskLabel = "Renaming the Q4 deck" }
    static let voice: (LiveCompanionController) -> Void = { $0.voiceState = .listening; $0.isCompactVoiceMode = true; $0.voiceLevel = 0.3 }
    static let bands: [Float] = [0.2, 0.5, 0.9, 0.7, 0.4, 0.8, 0.3, 0.1]

    static func dock(_ c: LiveCompanionController, editing: Bool = false, hovering: Bool = false, top: CGFloat = 30, light: Bool = false) -> some View {
        let flight = ComposerFlight()
        flight.hovering = hovering
        return ZStack(alignment: .top) {
            backdrop(light: light)
            ComposerDockView(controller: c, initialEditing: editing, flight: flight, onHide: {}).padding(.top, top)
        }
    }

    private struct State {
        let name: String
        var editing = false, hovering = false
        var configure: (LiveCompanionController) -> Void = { _ in }
    }

    private static func speaking(_ words: String) -> (LiveCompanionController) -> Void {
        { voice($0); $0.isUserSpeaking = true; $0.voiceBands = bands; $0.liveTranscript = words }
    }

    private static let states = [
        State(name: "bar"),
        State(name: "bar_hover", hovering: true),
        State(name: "bar_text", editing: true) { $0.promptText = "Rename the Q4 deck" },
        State(name: "bar_long_text", editing: true) { $0.promptText = "Find the three cheapest flights to Lisbon next Tuesday, put them in a table in Numbers, and send it to the team before noon with a short note" },
        State(name: "bar_working", editing: true, configure: running),
        State(name: "bar_listening", editing: true) { $0.voiceState = .listening; $0.voiceBands = bands; $0.isSessionRunning = true },
        State(name: "pill_ready") { $0.isCompactVoiceMode = true },
        State(name: "pill_working", configure: running),
        State(name: "pill_working_hover", hovering: true, configure: running),
        State(name: "voice_listening", configure: voice),
        State(name: "voice_hover", hovering: true, configure: voice),
        State(name: "voice_muted") { voice($0); $0.voiceState = .muted },
        State(name: "voice_first_word", configure: speaking("Do")),
        State(name: "voice_long", configure: speaking("can you open Safari and check the Figma file then put a summary")),
        State(name: "voice_thinking") { voice($0); $0.isSessionRunning = true },
        State(name: "voice_long_title") { voice($0); $0.isSessionRunning = true; $0.taskLabel = "Comparing flight prices across three airline websites for next Tuesday" },
    ]

    static func composer(in dir: URL) async throws {
        for look in Look.allCases {
            try await grabTogether(states.map { s in
                ("\(s.name)_\(look)", CGSize(width: 420, height: 180), AnyView(dock(controller(s.configure), editing: s.editing, hovering: s.hovering, light: look.isLight)))
            }, look, in: dir)
            try await grabTogether(editors(look) + cards(look) + [problems(look), settings(look)], look, in: dir)
        }
    }

    /// All of one look at once: each window waits for its glass once, together.
    static func grabTogether(_ views: [(name: String, size: CGSize, view: AnyView)], _ look: Look, in dir: URL) async throws {
        let windows = views.filter { wanted($0.name) }.map { (name: $0.name, window: window($0.view, $0.size, look)) }
        guard !windows.isEmpty else { return }
        try await Task.sleep(for: .milliseconds(1500))
        try await grab(windows, in: dir)
    }

    /// The editor empty, holding long Markdown with apps named with and without `@`, and with the app list open.
    private static func editors(_ look: Look) -> [(String, CGSize, AnyView)] {
        let long = """
        # Launch plan for Friday

        Pull the **final numbers** from the Q4 deck in Keynote and turn them into a *short* summary in Safari.

        ## Steps
        - Open @Keynote and export slides 3–7 as PNGs
        - Check the totals with `=SUM(B2:B40)` in @Numbers
        - Draft the note in @Notes, link the [release brief](https://example.com/brief)
        1. Send it to the team before *noon*
        2. Then block an hour for questions
        """
        // Near the end of a full page, so the list opens over words.
        let mention = long + "\n\nKeep the title, the source line and the last three rows of the table as they are, leave the colours alone, and then put it all in @"
        return [("empty", ""), ("markdown", long), ("mention", mention)].map { name, text in
            ("editor_\(name)_\(look)", CGSize(width: 760, height: 540), AnyView(ZStack {
                backdrop(light: look.isLight)
                ExpandedComposerView(text: .constant(text), onSend: {}, onCollapse: {})
            }))
        }
    }

    /// The approval card as the composer shows it: a line, a line and a place, and a decision too long for a row.
    private static func cards(_ look: Look) -> [(String, CGSize, AnyView)] {
        let c = controller()
        let cases = [("short", "Close Spotify", "Close Spotify"),
                     ("place", "Keyboard shortcut", "Send the message (Return)?"),
                     ("long", "Send email", "Send the reply with 3 attachments to all 37 recipients of the thread, including partners-emea@acme-distribution.example and everyone on the launch list")]
        return cases.map { name, title, summary in
            let review = ActionReviewRequest(commandID: name, kind: .click, title: title, summary: summary, targetDescription: "",
                                             sourceObservation: c.publishFreshFixtureObservation())
            return ("card_\(name)_\(look)", CGSize(width: 460, height: 260), AnyView(dock(controller(running), editing: true, light: look.isLight)
                .overlay(alignment: .top) {
                    ActionReviewCardView(review: review, initialDetail: .fullWhenClipped, onApprove: {}, onCancel: {}).padding(.top, 145)
                }))
        }
    }

    /// Every problem the banner can show.
    private static func problems(_ look: Look) -> (String, CGSize, AnyView) {
        let kinds: [LiveIssue.Kind] = [.offline, .slowConnection, .reconnecting(secondsLeft: 7), .connectionFailed, .serviceUnavailable,
                                       .keyMissing, .keyRejected, .limitReached, .microphoneOff, .screenRecordingOff, .accessibilityOff,
                                       .captureFailed, .displayChanged, .requestTooLong, .driverRestarting, .modelUnavailable]
        return ("problems_\(look)", CGSize(width: 400, height: 1260), AnyView(ZStack {
            backdrop(light: look.isLight)
            VStack(spacing: 10) {
                ForEach(Array(kinds.enumerated()), id: \.offset) { _, kind in IssueBanner(issue: LiveIssue(kind), perform: { _ in }, dismiss: {}) }
            }
        }))
    }

    /// Everything in Settings at full length, with the options that open more rows switched on.
    private static func settings(_ look: Look) -> (String, CGSize, AnyView) {
        let c = controller {
            $0.preferences.model = .defaultConfiguration(for: .openAIResponses)
            // The wake word's options without opening the microphone.
            $0.wakeWordEngine.permissionProblem = { "Needs Mic & Speech permission" }
            $0.preferences.wakeWordEnabled = true
            $0.preferences.preferredExcludedApplicationIDs = ["com.apple.Notes"]
            $0.appNotes = ["Mail": ["Sign with my first name"]]
        }
        return ("settings_\(look)", CGSize(width: 460, height: 1240), AnyView(ZStack {
            backdrop(light: look.isLight)
            SettingsPopover(controller: c, maxHeight: 1200).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).environment(\.appearsActive, true)
        }))
    }

    // MARK: In motion

    static func motion(in dir: URL) async throws {
        let size = CGSize(width: 420, height: 180), moments = [0.0, 0.05, 0.1, 0.16, 0.24, 0.34, 0.5, 0.8]
        let changes: [(String, from: (LiveCompanionController) -> Void, to: (LiveCompanionController) -> Void)] = [
            ("mic_on", { _ in }, voice),
            ("mic_off", voice, { $0.voiceState = .off; $0.isCompactVoiceMode = false }),
            ("fold", { _ in }, { $0.isCompactVoiceMode = true }),
            ("unfold", { $0.isCompactVoiceMode = true }, { $0.isCompactVoiceMode = false }),
        ]
        for reduce in [false, true] {
            for (name, from, to) in changes {
                let c = controller { $0.preferences.reduceMotionOverride = reduce; from($0) }
                try await transition(dock(c), "motion_\(name)\(reduce ? "_reduced" : "")", size, at: moments, in: dir) { to(c) }
            }
        }
        // The cursor leaving the orb, where it rests as the orb's mark between tasks.
        CursorHome.shared.isHome = true
        try await transition(dock(controller { voice($0); running($0) }), "motion_mark_leave", size, at: moments, in: dir) { CursorHome.shared.isHome = false }
        CursorHome.shared.isHome = true
    }
}

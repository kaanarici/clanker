import AppKit
import ClankerCore
import SwiftUI

/// The orb only with voice: typed bar, typed work pill with Stop, helpers beside each, the Dock flight
/// with and without voice, and the mic coming on and going off as frames.
@MainActor
extension LiveDesignShots {
    public static func generateVoiceOrbShots(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        let stage = CGSize(width: 520, height: 200)

        func composer(_ ctrl: LiveCompanionController, editing: Bool = false, flight: ComposerFlight = ComposerFlight(),
                      helpers: [HelperSummary]? = nil, hover: String? = nil, light: Bool = false, editor: Bool = false) -> some View {
            var view = ComposerDockView(controller: ctrl, initialEditing: editing, flight: flight, onHide: {})
            view.previewHelpers = helpers
            view.previewHover = hover
            view.previewEditorOpen = editor
            return ZStack(alignment: .top) {
                if let backdrop { Color.clear.overlay { Image(nsImage: backdrop).resizable().scaledToFill() } } else if light { lightWallpaper } else { wallpaper }
                view.padding(.top, 30)
            }
            .environment(\.colorScheme, light ? .light : .dark)
        }
        func still(_ name: String, editing: Bool = false, size: CGSize = stage, helpers: [HelperSummary]? = nil,
                   hover: String? = nil, hovering: Bool = false, light: Bool = false, editor: Bool = false,
                   _ configure: (LiveCompanionController) -> Void) async throws {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            configure(ctrl)
            let f = ComposerFlight()
            f.hovering = hovering
            let url = dir.appendingPathComponent("vo_\(name).png")
            try await capture(composer(ctrl, editing: editing, flight: f, helpers: helpers, hover: hover, light: light, editor: editor), size: size, to: url)
            urls.append(url)
        }
        let running: (LiveCompanionController) -> Void = { $0.isSessionRunning = true; $0.taskLabel = "Renaming the Q4 deck" }
        let voice: (LiveCompanionController) -> Void = { $0.voiceState = .listening; $0.isCompactVoiceMode = true; $0.voiceLevel = 0.3 }
        let team = [
            HelperSummary(id: "h0", name: "Research", task: "", color: .teal, phase: .acting),
            HelperSummary(id: "h1", name: "Inbox", task: "", color: .amber, phase: .waitingForConfirm),
            HelperSummary(id: "h2", name: "Calendar", task: "", color: .violet, phase: .thinking),
        ]

        try await still("typed_idle") { _ in }
        try await still("typed_typing", editing: true) { $0.promptText = "Rename the Q4 deck" }
        try await still("typed_hover", hovering: true) { _ in }
        try await still("typed_working_bar", editing: true, running)
        try await still("typed_working_pill", running)
        try await still("typed_working_pill_light", light: true, running)
        try await still("typed_working_pill_hover", hovering: true, running)
        try await still("typed_folded_ready") { $0.isCompactVoiceMode = true }
        try await still("typed_helpers", helpers: team, running)
        try await still("typed_helpers_hover", helpers: team, hover: "h0", running)
        try await still("typed_helpers_bar", editing: true, helpers: Array(team.prefix(2))) { $0.promptText = "Rename the Q4 deck" }
        // The expanded editor reaches almost to the panel's edges: a hovered name and its Stop open back over
        // the editor's end, at either end, rather than off the panel. The stage is the panel's width.
        let wide = CGSize(width: ComposerPanelController.panelSize.width, height: 500)
        let long = [team[0], HelperSummary(id: "h1", name: "Quarterly inbox swee", task: "", color: .amber, phase: .acting)]
        let draft: (LiveCompanionController) -> Void = { $0.promptText = "Rename the Q4 deck" }
        try await still("typed_editor_hover_right", size: wide, helpers: long, hover: "h0", editor: true, draft)
        try await still("typed_editor_hover_left", size: wide, helpers: long, hover: "h1", editor: true, draft)
        try await still("typed_editor_hover_left_light", size: wide, helpers: long, hover: "h1", light: true, editor: true, draft)
        try await still("typed_helpers_hover_left", helpers: team, hover: "h1", running)
        try await still("voice_listening", voice)
        try await still("voice_working", { voice($0); running($0) })
        // The pill's whole outline on real glass at its narrowest and widest, with the mic out and muted.
        for light in [false, true] {
            let tag = light ? "_light" : ""
            let speak: (LiveCompanionController, String) -> Void = { voice($0); $0.isUserSpeaking = true; $0.liveTranscript = $1 }
            try await still("voice_narrow\(tag)", light: light) { speak($0, "Do") }
            try await still("voice_wide\(tag)", light: light) { speak($0, "can you open Safari and check the Figma file then put a summary") }
            try await still("voice_hover\(tag)", hovering: true, light: light, voice)
            try await still("voice_muted\(tag)", light: light) { voice($0); $0.voiceState = .muted }
            try await still("voice_narrow_hover\(tag)", hovering: true, light: light) { speak($0, "Do") }
        }
        try await still("typed_listening_light", editing: true, light: true) { $0.voiceState = .listening; $0.voiceBands = [0.2, 0.5, 0.9, 0.7, 0.4, 0.8, 0.3, 0.1]; $0.isSessionRunning = true }
        try await still("typed_idle_light", light: true) { _ in }
        try await still("voice_helpers", helpers: team, { voice($0); running($0) })

        // The Dock flight, typed and with voice: the orb leaves the tile either way; typed, the bar takes
        // over from it as it lands.
        for (name, configure) in [("typed", { (_: LiveCompanionController) in }), ("voice", voice)] {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            configure(ctrl)
            let steps: [CGFloat] = [0.3, 0.6, 0.72, 0.8, 0.88, 0.94, 1.0]
            let row = HStack(spacing: 0) {
                ForEach(steps, id: \.self) { p in
                    let f = ComposerFlight()
                    let _ = { f.progress = p; f.velocity = 0 }()
                    ZStack(alignment: .top) {
                        wallpaper
                        ComposerDockView(controller: ctrl, flight: f).padding(.top, 30).frame(width: 360)
                    }
                    .frame(width: 360, height: 130)
                    .clipped()
                }
            }
            let url = dir.appendingPathComponent("vo_flight_\(name).png")
            try await capture(row, size: CGSize(width: 360 * CGFloat(steps.count), height: 130), to: url)
            urls.append(url)
        }

        // The mic coming on from the typed bar, and going off again, in real time; then the same with Reduce Motion.
        let delays = [0.0, 0.05, 0.1, 0.16, 0.24, 0.34, 0.5, 0.8]
        for reduce in [false, true] {
            let tag = reduce ? "_reduced" : ""
            let on = LiveCompanionController(deltaIntervalMS: 0)
            on.preferences.reduceMotionOverride = reduce
            urls += try await captureTransition(composer(on), size: stage, delays: delays, to: dir, name: "vo_mic_on\(tag)") {
                voice(on)
            }
            let off = LiveCompanionController(deltaIntervalMS: 0)
            off.preferences.reduceMotionOverride = reduce
            voice(off)
            urls += try await captureTransition(composer(off), size: stage, delays: delays, to: dir, name: "vo_mic_off\(tag)") {
                off.voiceState = .off
                off.isCompactVoiceMode = false
            }
        }
        return urls
    }
}

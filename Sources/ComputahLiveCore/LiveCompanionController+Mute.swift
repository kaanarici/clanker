import Foundation

extension LiveCompanionController {
    /// Mutes or unmutes the mic without stopping voice or the task. While muted the model hears silence,
    /// so talking to someone else can't interrupt it.
    public func toggleMicMute() {
        guard voiceState == .listening || voiceState == .muted else { return }
        let mute = voiceState == .listening
        audioPipeline.setMuted(mute)
        voiceState = mute ? .muted : .listening
        if mute {
            isUserSpeaking = false
            liveTranscript = ""
        }
    }
}

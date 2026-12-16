import AVFoundation

@MainActor
protocol ReplySpeech: AnyObject {
    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void)
    func stop()
}

/// Playback is local. Callbacks from a stopped utterance cannot unmute a newer reply.
@MainActor
final class MacReplySpeech: NSObject, ReplySpeech, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var finished: (@MainActor () -> Void)?

    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        current = utterance
        self.finished = finished
        synth.delegate = self
        synth.speak(utterance)
    }

    func stop() {
        current = nil
        finished = nil
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        complete(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        complete(ObjectIdentifier(utterance))
    }

    private nonisolated func complete(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, let current, ObjectIdentifier(current) == id else { return }
            let callback = finished
            self.current = nil
            finished = nil
            callback?()
        }
    }
}

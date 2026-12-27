import AVFoundation

@MainActor
protocol ReplySpeech: AnyObject {
    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void)
    func stop()
}

private final class TaggedUtterance: AVSpeechUtterance {
    let token: UInt64

    init(string: String, token: UInt64) {
        self.token = token
        super.init(string: string)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// Playback is local. Callbacks from a stopped utterance cannot unmute a newer reply.
@MainActor
final class MacReplySpeech: NSObject, ReplySpeech, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var nextToken: UInt64 = 0
    private var activeToken: UInt64?
    private var finished: (@MainActor () -> Void)?

    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finished()
            return
        }
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        nextToken &+= 1
        let token = nextToken
        let utterance = TaggedUtterance(string: text, token: token)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        activeToken = token
        self.finished = finished
        synth.delegate = self
        synth.speak(utterance)
    }

    func stop() {
        activeToken = nil
        finished = nil
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard let token = (utterance as? TaggedUtterance)?.token else { return }
        complete(token)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard let token = (utterance as? TaggedUtterance)?.token else { return }
        complete(token)
    }

    private nonisolated func complete(_ token: UInt64) {
        Task { @MainActor [weak self] in
            guard let self, self.activeToken == token else { return }
            let callback = finished
            self.activeToken = nil
            finished = nil
            callback?()
        }
    }
}

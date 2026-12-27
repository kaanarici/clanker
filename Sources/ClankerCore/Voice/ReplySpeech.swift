import AVFoundation
import ObjectiveC

@MainActor
protocol ReplySpeech: AnyObject {
    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void)
    func stop()
}

/// Playback is local. Callbacks from a stopped utterance cannot unmute a newer reply.
@MainActor
final class MacReplySpeech: NSObject, ReplySpeech, AVSpeechSynthesizerDelegate {
    private nonisolated(unsafe) static var tokenKey: UInt8 = 0
    private let synth = AVSpeechSynthesizer()
    private var nextToken: UInt64 = 0
    private var activeToken: UInt64?
    private var finished: (@MainActor () -> Void)?

    func speak(_ text: String, language: String, finished: @escaping @MainActor () -> Void) {
        if activeToken != nil || synth.isSpeaking || synth.isPaused {
            stop()
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finished()
            return
        }
        nextToken &+= 1
        let token = nextToken
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        objc_setAssociatedObject(utterance, &Self.tokenKey, NSNumber(value: token), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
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
        guard let token = (objc_getAssociatedObject(utterance, &Self.tokenKey) as? NSNumber)?.uint64Value else { return }
        complete(token)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard let token = (objc_getAssociatedObject(utterance, &Self.tokenKey) as? NSNumber)?.uint64Value else { return }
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

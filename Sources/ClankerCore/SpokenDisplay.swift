import Foundation

/// What the pill shows of someone's speech: tidied as it arrives and rewritten more plainly at each pause.
/// For the eye only. The model always gets the words as they were said.
struct SpokenDisplay: Equatable {
    private(set) var text = ""
    /// Counts rewrites, so the pill can dissolve to the new wording instead of jumping to it.
    private(set) var rewrites = 0
    private var raw: [Substring] = []
    /// The words so far that already have a plainer wording.
    private var rewritten: (raw: [String], text: String)?

    static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.rewrites == b.rewrites }

    mutating func hear(_ transcript: String) {
        raw = transcript.split(whereSeparator: \.isWhitespace)
        // The transcriber may revise earlier words; then the plainer wording no longer stands for them.
        if let done = rewritten, raw.count >= done.raw.count, zip(raw, done.raw).allSatisfy({ Self.bare($0) == Self.bare($1) }) {
            let rest = Self.tidy(raw.dropFirst(done.raw.count).joined(separator: " "), startsSentence: false)
            text = rest.isEmpty ? done.text : done.text + " " + rest
        } else {
            rewritten = nil
            text = Self.tidy(transcript)
        }
    }

    /// A plainer wording for `transcript`, if that is still how the sentence starts.
    mutating func rewrite(_ transcript: String, as plainer: String) {
        let said = transcript.split(whereSeparator: \.isWhitespace)
        guard !plainer.isEmpty, plainer != text, raw.count >= said.count, zip(raw, said).allSatisfy({ Self.bare($0) == Self.bare($1) }) else { return }
        rewritten = (said.map(String.init), plainer)
        rewrites += 1
        hear(raw.joined(separator: " "))
    }

    private static func bare(_ word: some StringProtocol) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "hmm", "mm", "mhm"]

    /// Drops hesitation sounds and stutters ("the the"), and nothing that could carry meaning.
    static func tidy(_ said: String, startsSentence: Bool = true) -> String {
        var out: [Substring] = []
        for word in said.split(whereSeparator: \.isWhitespace) {
            let w = bare(word)
            if fillers.contains(w) { continue }
            if let last = out.last, !w.isEmpty, bare(last) == w, w.count <= 4, !["no", "very", "bye", "that", "had"].contains(w), w.allSatisfy(\.isLetter) {
                out[out.count - 1] = word
                continue
            }
            out.append(word)
        }
        guard let first = out.first else { return "" }
        if startsSentence { out[0] = Substring(first.prefix(1).uppercased() + first.dropFirst()) }
        return out.joined(separator: " ")
    }
}

extension LiveCompanionController {
    /// How long the words must stand still before they are worth rewriting.
    static let rewritePauseNS: UInt64 = 280_000_000

    /// Live words from the transcriber: shown tidied at once, and rewritten plainly when the person pauses.
    func showSpoken(_ transcript: String) {
        liveTranscript = transcript
        guard transcript.split(whereSeparator: \.isWhitespace).count >= 5, let rewriteSpeech else { return speechRewrite = nil }
        speechRewrite = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.rewritePauseNS)
            guard !Task.isCancelled, let plainer = await rewriteSpeech(transcript), !Task.isCancelled, let self else { return }
            self.spoken.rewrite(transcript, as: plainer)
        }
    }

    var smallModelKey: String? {
        guard preferences.model.provider == .openAIResponses, preferences.model.allowNetworkTransmission,
              budget?.allowsMore != false, let key = effectiveOpenAIAPIKey, !key.isEmpty else { return nil }
        return key
    }

    /// Asks the small model, with the OpenAI key already in use. Nil when there is none: tidying still works.
    var rewriteSpeech: (@Sendable (String) async -> String?)? {
        if let rewriteSpeechOverride { return rewriteSpeechOverride }
        guard let key = smallModelKey else { return nil }
        let summarizer = pillSummarizer
        return { await summarizer.rewriteSpeech($0, apiKey: key) }
    }
}

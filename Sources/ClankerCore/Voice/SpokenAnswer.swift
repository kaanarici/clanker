import Foundation

/// What someone said while a card waits. Everyday words are read here, at once; the rest goes to a small
/// model that sees only the card and the words. The agent that asked never decides.
public enum SpokenAnswer: String, Equatable, Sendable {
    case yes, no, unclear

    private static let approvals: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "confirm", "confirmed", "approve", "approved", "proceed", "absolutely", "definitely",
        "of course", "go ahead", "go for it", "please do", "do it", "do that", "do this", "i approve", "i confirm", "i agree", "sounds good", "looks good",
        "all good", "that's fine", "that's ok", "that's okay", "that's good", "it's fine", "it's ok", "it's okay", "no problem", "why not"]
    private static let refusals: Set<String> = [
        "no", "nope", "nah", "cancel", "stop", "abort", "deny", "don't", "do not", "please don't", "don't do it", "don't do that", "don't do this",
        "never mind", "nevermind", "no way", "not now", "not yet", "leave it", "skip it"]
    private static let neutral: Set<String> = [
        "oh", "ah", "um", "uh", "hmm", "well", "so", "and", "then", "just", "now", "please", "alright", "all right", "thanks", "thank you", "it", "that", "clanker"]
    /// Naming the action is a yes only when it is the card's action: "delete it" never answers a card about sending.
    private static let actions = ["send", "post", "delete", "submit", "publish", "buy", "close", "quit", "remove"]
    /// Words that turn a yes into a condition or a change. No reading of the rest makes that an approval.
    private static let reservations: Set<String> = [
        "no", "not", "don't", "never", "can't", "but", "instead", "wait", "except", "unless", "if", "after", "until", "before", "later"]

    private static func split(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'").split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { ["dont": "don't", "thats": "that's", "cant": "can't"][String($0)] ?? String($0) }
    }

    public static func read(_ text: String, card: String) -> SpokenAnswer {
        guard !text.contains("?") else { return .unclear }
        let named = Set(split(card)), verbs = actions.filter(named.contains)
        var words = split(text)[...], yes = false, no = false
        while !words.isEmpty {
            // The longest phrase first, so "don't do it" is never read as "do it".
            guard let n = (1...min(4, words.count)).reversed().first(where: { n in
                let phrase = words.prefix(n).joined(separator: " ")
                if refusals.contains(phrase) { no = true; return true }
                if approvals.contains(phrase) || verbs.contains(where: { ["\($0) it", "\($0) that", "\($0) this"].contains(phrase) }) { yes = true; return true }
                return neutral.contains(phrase)
            }) else { return .unclear }
            words = words.dropFirst(n)
        }
        return yes == no ? .unclear : (yes ? .yes : .no)
    }

    /// The small model's reading of `said`, held to one rule: its yes never stands over a condition.
    public static func checked(_ reading: SpokenAnswer?, said: String) -> SpokenAnswer {
        reading == .yes && (said.contains("?") || !reservations.isDisjoint(with: split(said))) ? .unclear : reading ?? .unclear
    }
}

extension LiveCompanionController {
    /// True when the words belong to the waiting card, so they don't also become a new request.
    func answerCard(with utterance: TranscriptUtterance) -> Bool {
        guard activeConfirm != nil || pendingReview != nil else { return false }
        let card = activeConfirm.flatMap { overlayEngine.confirmState(id: $0.id) }
        var said = utterance
        // More words while the last ones were still being read are one answer: "yeah that works… actually, wait".
        if let earlier = wordsForCard, earlier.cardID == card?.id { said = earlier.said.joined(with: utterance) }
        wordsForCard = nil
        cardReading = nil
        // Words begun before the card was up were about something else. A no still counts.
        let sawCard = card.map { Double(said.speechOnsetNS) / 1e9 >= $0.createdAtSec } ?? false
        switch SpokenAnswer.read(said.text, card: card?.text ?? "") {
        case .no:
            if let card { settle(card.id, approved: false) } else { denyPendingReview() }
        case .yes:
            if let card, sawCard { settle(card.id, approved: true) }
        case .unclear:
            guard let card, sawCard, let readAnswer else { return false }
            wordsForCard = (card.id, said)
            cardReading = Task { @MainActor [weak self] in
                let answer = SpokenAnswer.checked(await readAnswer(said.text, card.text), said: said.text)
                // Still talking, or the card was already answered/dismissed: never steer from stale words.
                guard !Task.isCancelled, let self, !self.isUserSpeaking,
                      self.activeConfirm?.id == card.id,
                      self.overlayEngine.confirmState(id: card.id)?.outcome == .waiting else { return }
                self.wordsForCard = nil
                Self.log("voice: answer read as \(answer.rawValue)")
                switch answer {
                case .yes: self.settle(card.id, approved: true)
                case .no: self.settle(card.id, approved: false)
                case .unclear: self.takeSpokenRequest(said)
                }
            }
            return true
        }
        liveTranscript = ""
        return true
    }

    private func settle(_ id: String, approved: Bool) {
        _ = overlayEngine.resolveConfirm(id: id, approved: approved)
        liveTranscript = ""
        redrawOverlay()
    }

    private var readAnswer: (@Sendable (_ said: String, _ card: String) async -> SpokenAnswer?)? {
        if let readAnswerOverride { return readAnswerOverride }
        guard let key = smallModelKey else { return nil }
        let model = pillSummarizer
        return { await model.readAnswer($0, card: $1, apiKey: key) }
    }
}

private extension TranscriptUtterance {
    func joined(with next: TranscriptUtterance) -> TranscriptUtterance {
        TranscriptUtterance(itemID: next.itemID, text: "\(text) \(next.text)", words: words + next.words, isFinal: true,
                            speechOnsetNS: speechOnsetNS, completedNS: next.completedNS)
    }
}

import Foundation

/// Whole-word match of any wake phrase in a transcript, with a cooldown so repeated partial results
/// for one utterance fire once.
public struct WakeWordMatcher: Sendable {
    private static let defaultWord = "computer"
    public static let defaultPhrases = [defaultWord]

    public private(set) var phrases: [String]
    public var cooldown: TimeInterval
    private var tokenized: [[String]]
    private var lastFiredAt: Date?

    public init(phrases: [String] = defaultPhrases, cooldown: TimeInterval = 2.5) {
        self.cooldown = cooldown
        self.phrases = []
        self.tokenized = []
        setPhrases(phrases)
    }

    public mutating func setPhrases(_ list: [String]) {
        let cleaned = Self.parse(list.joined(separator: ","))
        phrases = cleaned
        tokenized = cleaned.map { Self.tokens($0) }.sorted { $0.count > $1.count }
    }

    public static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    /// Comma-separated wake phrases, normalized and deduplicated; empty falls back to "computer".
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        let list = text.split(separator: ",")
            .map { tokens(String($0)).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return list.isEmpty ? defaultPhrases : list
    }

    /// The wake phrase in `transcript`, if there is one.
    public func match(_ transcript: String) -> String? {
        let words = Self.tokens(transcript)
        for phrase in tokenized where phrase.count <= words.count {
            // The default is also a common noun. Accept a direct address, not a passing mention.
            if phrase == [Self.defaultWord] {
                // The recognizer can include the previous sentence in the same segment.
                let address = words.drop(while: { ["hey", "hi", "ok", "okay", "um", "uh", "oh", "well", "please"].contains($0) })
                if address.starts(with: phrase) || words.contains(["hey", Self.defaultWord]) { return phrase[0] }
            } else if words.contains(phrase) {
                return phrase.joined(separator: " ")
            }
        }
        return nil
    }

    /// The phrase heard, unless one already fired within the cooldown.
    public mutating func consider(_ transcript: String, at now: Date) -> String? {
        if let last = lastFiredAt {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0 && elapsed < cooldown { return nil }
        }
        guard let found = match(transcript) else { return nil }
        lastFiredAt = now
        return found
    }
}

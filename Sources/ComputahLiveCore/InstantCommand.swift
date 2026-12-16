import Foundation

/// A small vocabulary of reversible navigation actions. Never infer a target,
/// repeat a click, send arbitrary keys or parse a fragment of a longer request.
enum InstantCommand: Equatable {
    case scroll(direction: String, amount: Double)
    case tab(previous: Bool)

    init?(_ input: String) {
        let phrase = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = (phrase.hasSuffix(".") ? phrase.dropLast() : phrase[...]).split(whereSeparator: \.isWhitespace)
        switch words {
        case ["next", "tab"]: self = .tab(previous: false)
        case ["previous", "tab"]: self = .tab(previous: true)
        default:
            guard words.count >= 2, words[0] == "scroll", ["up", "down"].contains(words[1]) else { return nil }
            let amount: Double
            switch Array(words.dropFirst(2)) {
            case []: amount = 3
            case ["a", "bit"]: amount = 1
            default:
                guard words.count == 3, let count = Int(words[2]), (1...10).contains(count) else { return nil }
                amount = Double(count)
            }
            self = .scroll(direction: String(words[1]), amount: amount)
        }
    }

    func update(for observation: Observation, revision: UInt64, namespace: UInt64, generation: UInt64) -> CommandUpdate {
        let id = UUID().uuidString
        let payload: CommandPayload
        let kind: CommandKind
        switch self {
        case let .scroll(direction, amount):
            kind = .scroll
            payload = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)], scrollDirection: direction, scrollAmount: amount, toolCallID: id)
        case let .tab(previous):
            kind = .hotkey
            payload = CommandPayload(hotkeyChord: previous ? "ctrl+shift+tab" : "ctrl+tab", toolCallID: id)
        }
        return CommandUpdate(connectionNamespace: namespace, sequenceID: revision, commandID: id,
                             op: .ready, kind: kind, sourceFrameID: observation.frameID,
                             steeringRevision: revision, displayGeneration: generation, payload: payload)
    }
}

import Foundation

/// What someone means when they talk over work in progress, read from the live words as they arrive.
public enum SpokenCue: Equatable, Sendable {
    /// More detail, a next step, or talk that isn't about the task: work carries on.
    case none
    /// "No, the other one", "actually…", "not that": nothing more happens until the sentence is in.
    case correct
    /// Only "wait" or "hold on" so far: stay put until they speak again.
    case pause
    /// "Go on", "continue": pick the work back up.
    case resume

    private static let fillers: Set<String> = ["um", "uh", "oh", "hey", "hmm", "er", "ah", "sorry", "please", "so", "well", "ok", "okay", "clanker"]
    private static let pauses = ["wait a second", "wait a minute", "wait a sec", "just a second", "one second", "hold on", "hang on", "hold up", "wait", "pause"]
    private static let resumes: Set<String> = ["go on", "continue", "carry on", "keep going", "go ahead", "resume"]
    private static let corrections = ["no", "nope", "stop", "cancel", "actually", "not that", "not this", "not there", "not the",
                                      "never mind", "nevermind", "scratch that", "undo that", "i meant", "i mean", "don't", "do not",
                                      "dont", "instead", "wrong", "correction"]
    /// Openers that only look like a correction.
    private static let harmless = ["no problem", "no worries", "no rush", "no need", "wait for", "wait until", "wait till",
                                   "don't forget", "do not forget", "actually good", "actually great", "actually nice", "don't worry", "do not worry",
                                   "don't stop", "do not stop", "don't cancel", "do not cancel"]

    /// The sentence in pieces, without the small words people start with.
    private static func clauses(_ words: String) -> [String] {
        words.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { ",.!?;:—–\n".contains($0) })
            .map { clause -> String in
                let w = clause.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
                return w.drop(while: fillers.contains).joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }

    static func isStop(_ words: String) -> Bool {
        switch clauses(words).joined(separator: " ") {
        case "stop", "stop please", "stop now", "stop drawing", "stop drawing please", "stop drawing now", "cancel drawing": true
        default: false
        }
    }

    public static func read(_ words: String) -> SpokenCue {
        let clauses = clauses(words)
        guard !clauses.isEmpty else { return .none }
        let whole = clauses.joined(separator: " ")
        if resumes.contains(whole) { return .resume }
        if clauses.allSatisfy({ pauses.contains($0) || $0.split(separator: " ").allSatisfy { $0 == "wait" } }) { return .pause }
        for clause in clauses where !harmless.contains(where: { starts(clause, $0) }) {
            if corrections.contains(where: { starts(clause, $0) }) || pauses.contains(where: { starts(clause, $0) })
                || clause.hasSuffix(" instead") { return .correct }
        }
        return .none
    }

    private static let nods: Set<String> = ["mm", "mhm", "mm hm", "mm hmm", "mmhmm", "huh", "yeah", "yep", "yes", "right", "cool", "nice", "great", "good",
                                            "very good", "perfect", "sure", "alright", "all right", "awesome", "wow", "got it", "i see", "thanks", "thank you"]

    /// "Mm-hm", "okay, great", "got it": someone following along, with nothing in it to act on.
    static func isNod(_ words: String) -> Bool { !words.isEmpty && clauses(words).allSatisfy(nods.contains) }

    private static func starts(_ clause: String, _ phrase: String) -> Bool {
        clause == phrase || clause.hasPrefix(phrase + " ")
    }
}

enum StatusTitle {
    /// A task's own title, not one of the resting or passing labels.
    static func isSet(_ label: String) -> Bool { !label.isEmpty && !["Ready", "Done", "Listening", "Thinking"].contains(label) }
}

/// Listening while it works: a correction stops the next action while it is still being said, and whatever
/// was queued under the old instruction goes back to the model as not done.
extension LiveCompanionController {
    public var isHeldForSpeech: Bool { speechHoldUntilNS != nil }

    /// Speech counts as steering only over a running task that isn't waiting on a yes or no.
    private var canSteerBySpeech: Bool {
        isSessionRunning && !stoppedByUser && nativeAdapter == nil && activeConfirm == nil && pendingReview == nil
            && pendingVoiceContinuation == nil
    }

    /// Live words, many times a second while someone talks.
    func noticeSpokenWords(_ partial: String) {
        guard canSteerBySpeech else { return }
        if speechHoldUntilNS == .max { return }
        switch SpokenCue.read(partial) {
        case .correct, .pause:
            if speechHoldUntilNS == nil { Self.log("voice: held work for a correction") }
            speechHoldUntilNS = LiveClock.monotonicNanoseconds() + speechHoldGraceNS
        case .none, .resume:
            // "Don't…" became "don't forget to save": nothing to wait for after all.
            if speechHoldUntilNS != nil { releaseSpeechHold() }
        }
    }

    /// The finished sentence. True when it was only "wait" or "go on" and needs no model turn.
    func handleSpokenSteer(_ words: String) -> Bool {
        guard canSteerBySpeech else { return false }
        switch SpokenCue.read(words) {
        case .pause:
            if labelBeforeHold == nil { labelBeforeHold = taskLabel }
            speechHoldUntilNS = .max
            pillSummaryTask = nil
            taskLabel = "Paused, say “go on”"
        case .resume where speechHoldUntilNS != nil:
            releaseSpeechHold()
        case .correct:
            speechCorrections += 1
            return false
        case .none where speechHoldUntilNS == nil && SpokenCue.isNod(words):
            break
        default:
            // Words after a "wait" are the correction it was waiting for.
            if speechHoldUntilNS == .max { speechCorrections += 1 }
            return false
        }
        liveTranscript = ""
        refreshUIState()
        return true
    }

    /// The words landed: say so for a moment, then go back to the task's own title. It is still one task.
    func noteSteer(_ note: String) {
        let title = labelBeforeHold ?? labelBeforeNote ?? taskLabel
        labelBeforeHold = nil
        labelBeforeNote = title
        taskLabel = note
        let duration = steerNoteDuration
        steerNoteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            if self.taskLabel == note { self.taskLabel = title }
            self.labelBeforeNote = nil
        }
    }

    func releaseSpeechHold() {
        speechHoldUntilNS = nil
        if let label = labelBeforeHold, taskLabel.hasPrefix("Paused") { taskLabel = label }
        labelBeforeHold = nil
    }

    /// Before any action: waits while a correction is being said.
    func waitWhileHeldForSpeech() async {
        guard speechHoldUntilNS != nil else { return }
        actionsHeldForSpeech += 1
        defer { actionsHeldForSpeech -= 1 }
        while let until = speechHoldUntilNS, !stoppedByUser, !Task.isCancelled {
            if LiveClock.monotonicNanoseconds() >= until, !isUserSpeaking { return releaseSpeechHold() }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

import CoreGraphics
import Foundation

/// Serializes all observation registration, streaming command ingestion, steering invalidation,
/// physical input takeover, Action review gating, and Computah action validation.
public final class LiveSessionCoordinator: @unchecked Sendable {
    private let lock = NSLock()

    // Independent monotonic generations & revisions (guarded by `lock` for cross-thread readers)
    private var _stateEpoch: UInt64 = 0
    private var _steeringRevision: UInt64 = 0
    private var _displayGeneration: UInt64 = 0
    private var _connectionNamespace: UInt64 = 1

    private var _preferences: CompanionPreferences
    private var _isPausedForLockOrSecureInput: Bool = false

    public var stateEpoch: UInt64 { withLock { _stateEpoch } }
    public var steeringRevision: UInt64 { withLock { _steeringRevision } }
    public var displayGeneration: UInt64 { withLock { _displayGeneration } }
    public var connectionNamespace: UInt64 { withLock { _connectionNamespace } }
    public var preferences: CompanionPreferences { withLock { _preferences } }
    public var isPausedForLockOrSecureInput: Bool { withLock { _isPausedForLockOrSecureInput } }

    /// The screenshots a command may still be grounded on, oldest first.
    private var observations: [Observation] = []
    private let maxRetainedObservations = 2048
    private var retiredCaptureNTPBefore: Int64 = 0
    private var _latestObservation: Observation?
    public var latestObservation: Observation? { withLock { _latestObservation } }

    // Ordering & deduplication per connection namespace
    public enum Origin: Sendable { case provider, instant }
    private var lastSequence: [Origin: UInt64] = [:]
    private var consumedCommandIDs: Set<String> = []
    private var inFlightDispatchedCommandIDs: Set<String> = []
    private var orphanedCommandIDsAfterDisconnect: Set<String> = []

    private var _activePreviews: [String: ActivePreviewCommand] = [:]
    public var activePreviews: [String: ActivePreviewCommand] { withLock { _activePreviews } }
    /// The one question waiting for the person, and the action their yes lets go.
    private var waiting: (review: ActionReviewRequest, action: ValidatedActionProposal)?
    public var pendingReview: ActionReviewRequest? { withLock { waiting?.review } }
    var pendingReviewToolCallID: String? { withLock { waiting.map { $0.action.payload.toolCallID ?? $0.review.commandID } } }
    public var pendingReviewTargetPointCG: CGPoint? { withLock { waiting?.action.targetPointCG } }

    // When the person last used the mouse or keyboard themselves.
    private var lastPhysicalPointerNS: UInt64 = 0
    private var lastPhysicalKeyboardNS: UInt64 = 0
    private var lastPhysicalClickNS: UInt64 = 0

    // Labels of controls whose click is destructive or external and always requires Action Review.
    private static let guardedKeywords: Set<String> = [
        "send", "delete", "trash", "erase", "purchase", "buy",
        "pay", "checkout", "publish", "post", "transfer", "wire", "discard",
        "gönder", "sil", "öde", "yayınla", "paylaş",
        "enviar", "borrar", "eliminar", "comprar", "pagar", "publicar", "excluir", "apagar",
        "envoyer", "supprimer", "acheter", "payer", "publier",
        "senden", "löschen", "kaufen", "bezahlen", "veröffentlichen",
        "invia", "elimina", "acquista", "paga", "pubblica"
    ]
    /// Words that are harmless apart.
    private static let guardedPhrases = ["place order", "place your order", "order now", "confirm order", "complete order", "don't save", "don’t save"]
    /// Names that are the whole button. "Close" alone is not one: it puts away popups and panels all day.
    private static let guardedNames: Set<String> = [
        "quit", "quit anyway", "force quit", "close window", "çık", "beenden", "quitter", "salir", "sair", "esci", "終了", "退出", "종료"]
    // Written without spaces, so any place in the name counts.
    private static let guardedParts = ["发送", "刪除", "删除", "购买", "支付", "发布", "送信", "削除", "購入", "投稿", "보내기", "삭제", "구매", "결제"]

    /// The keys that come next go to an Open or Save panel.
    private var _inFilePanel = false
    var inFilePanel: Bool {
        get { withLock { _inFilePanel } }
        set { withLock { _inFilePanel = newValue } }
    }

    var inputClock: @Sendable () -> UInt64

    public convenience init(preferences: CompanionPreferences = CompanionPreferences()) {
        self.init(preferences: preferences, inputClock: { LiveClock.monotonicNanoseconds() })
    }

    init(preferences: CompanionPreferences, inputClock: @escaping @Sendable () -> UInt64) {
        self.inputClock = inputClock
        self._preferences = preferences
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Preferences & Environment State

    public func updatePreferences(_ newPrefs: CompanionPreferences) {
        withLock { _preferences = newPrefs }
    }

    public func setScreenLockOrSecureInput(_ active: Bool) {
        withLock {
            _isPausedForLockOrSecureInput = active
            if active { retireEpochLocked() }
        }
    }

    public func registerDisplayReconfiguration() {
        withLock {
            _displayGeneration += 1
            retireEpochLocked()
        }
    }

    /// Starts a fresh connection namespace on reconnect. Any in-flight unacknowledged side effects
    /// from the prior connection are permanently marked orphaned and can NEVER be replayed.
    @discardableResult
    public func beginNewConnectionNamespace() -> UInt64 {
        withLock {
            orphanedCommandIDsAfterDisconnect.formUnion(inFlightDispatchedCommandIDs)
            inFlightDispatchedCommandIDs.removeAll()
            // A pending approval belongs to the connection that requested it.
            dropUnfinishedLocked()
            _connectionNamespace += 1
            lastSequence.removeAll()
            consumedCommandIDs.removeAll()
            return _connectionNamespace
        }
    }

    public func registerObservation(_ observation: Observation) {
        withLock {
            _latestObservation = observation
            observations.append(observation)
            if observations.count > maxRetainedObservations { observations.removeFirst() }
        }
    }

    // MARK: - Immediate Local Takeover, Steering & Cancellation

    /// Triggered synchronously when the user speaks/types a steering instruction (e.g. "actually, the other one").
    /// Cancels active previews and bumps `steeringRevision` BEFORE any network cancellation.
    @discardableResult
    public func steer() -> UInt64 {
        withLock {
            _steeringRevision += 1
            dropUnfinishedLocked()
            return _steeringRevision
        }
    }

    /// Triggered synchronously by physical mouse move, click, keystroke, Escape, or Stop button.
    /// Immediately halts strokes, releases held inputs, interrupts typing, and requires a fresh observation.
    public func physicalTakeover(reason: InterruptionReason) {
        withLock {
            let nowNS = inputClock()
            switch reason {
            case .physicalPointerMoved: lastPhysicalPointerNS = nowNS
            case .physicalClick: (lastPhysicalClickNS, lastPhysicalPointerNS) = (nowNS, nowNS)
            case .physicalKeystroke, .escapeKey, .stopShortcut: lastPhysicalKeyboardNS = nowNS
            default: break
            }
            _steeringRevision += 1
            retireEpochLocked()
        }
    }

    /// Nothing planned on a screenshot taken before now goes ahead.
    private func retireEpochLocked() {
        _stateEpoch += 1
        if let latest = _latestObservation { retiredCaptureNTPBefore = max(retiredCaptureNTPBefore, latest.captureNTPMS + 1) }
        dropUnfinishedLocked()
    }

    private func dropUnfinishedLocked() {
        _activePreviews.removeAll()
        waiting = nil
    }

    // MARK: - Streamed Command Ingestion

    /// Ingests an incremental `CommandUpdate` (`begin`, `delta`, `ready`, `cancelled`).
    /// Note: `begin` and `delta` NEVER dispatch OS input; only `ready` can produce a `ValidatedActionProposal`
    /// and only after re-validating against `liveObservation`.
    /// A local action (`.instant`) counts by itself, so it never consumes the provider's next sequence ID.
    public func ingest(_ update: CommandUpdate, liveObservation: Observation? = nil, origin: Origin = .provider) -> CommandIngestionOutcome {
        withLock {
            if let reason = whyOutOfDateLocked(update, origin: origin) { return .rejected(commandID: update.commandID, reason: reason) }
            let isReady = update.op == .ready

            // Session commands need no screenshot.
            var outcome: CommandIngestionOutcome?
            if update.kind == .clearAnnotations, isReady {
                _activePreviews.removeAll()
                outcome = .annotationsCleared(update.payload)
            } else if update.kind == .task, let title = update.payload.taskTitle, !title.isEmpty {
                outcome = .taskStatusUpdated(title)
            } else if update.kind == .cancelConfirmation {
                outcome = isReady ? .reviewCancelled(waiting?.review.commandID ?? update.commandID) : .taskStatusUpdated("Cancelling confirmation")
                if isReady { waiting = nil }
            } else if update.op == .cancelled {
                _activePreviews[update.commandID] = nil
                consumedCommandIDs.insert(update.commandID)
                outcome = .cancelled(commandID: update.commandID)
            }
            if outcome == nil, let reason = whyUngroundedLocked(update) { return .rejected(commandID: update.commandID, reason: reason) }

            lastSequence[origin] = update.sequenceID
            // Consumed once, even if what follows refuses it.
            if isReady { consumedCommandIDs.insert(update.commandID) }
            if let outcome { return outcome }
            guard let source = sourceLocked(update) else { return .rejected(commandID: update.commandID, reason: .unknownSourceObservation) }
            return isReady ? finishLocked(update, source: source, liveObservation: liveObservation) : .previewUpdated(previewLocked(update, source: source))
        }
    }

    private func sourceLocked(_ update: CommandUpdate) -> Observation? { observations.last { $0.frameID == update.sourceFrameID } }

    /// From an old connection, a replay, or an instruction or screen layout that no longer holds.
    private func whyOutOfDateLocked(_ update: CommandUpdate, origin: Origin) -> SessionRejectionReason? {
        if update.connectionNamespace != _connectionNamespace { return .staleConnectionNamespace }
        if orphanedCommandIDsAfterDisconnect.contains(update.commandID) { return .unacknowledgedReconnectReplayBlocked }
        if consumedCommandIDs.contains(update.commandID) { return .duplicateOrOutOfOrderSequence }
        if _isPausedForLockOrSecureInput { return .secureInputOrLocked }
        if update.sequenceID <= lastSequence[origin] ?? 0 { return .duplicateOrOutOfOrderSequence }
        if update.steeringRevision != _steeringRevision { return .staleSteeringRevision }
        return update.displayGeneration != _displayGeneration ? .staleDisplayGeneration : nil
    }

    private func whyUngroundedLocked(_ update: CommandUpdate) -> SessionRejectionReason? {
        guard let source = sourceLocked(update) else { return .unknownSourceObservation }
        if source.epoch != _stateEpoch || source.captureNTPMS < retiredCaptureNTPBefore { return .staleEpoch }
        return source.displayGeneration != _displayGeneration ? .staleDisplayGeneration : nil
    }

    /// What has streamed in so far. A delta may come without its beginning.
    private func previewLocked(_ update: CommandUpdate, source: Observation) -> ActivePreviewCommand {
        let next = update.payload
        var preview = ActivePreviewCommand(commandID: update.commandID, kind: update.kind, sourceObservation: source, payload: next)
        if update.op == .delta, let earlier = _activePreviews[update.commandID] {
            preview = earlier
            if update.kind == .showWidget {
                preview.payload = next
            } else {
                preview.payload.points += next.points
                preview.payload.inkKind = next.inkKind ?? earlier.payload.inkKind
                preview.payload.inkStyle = next.inkStyle ?? earlier.payload.inkStyle
                if let more = next.labelText { preview.payload.labelText = (earlier.payload.labelText ?? "") + more }
                if let more = next.text { preview.payload.text = (earlier.payload.text ?? "") + more }
            }
        }
        _activePreviews[update.commandID] = preview
        return preview
    }

    private func finishLocked(_ update: CommandUpdate, source: Observation, liveObservation: Observation?) -> CommandIngestionOutcome {
        let kind = update.kind
        let streamed = _activePreviews.removeValue(forKey: update.commandID)?.payload
        let payload = update.payload.completing(streamed, keepingItsPoints: kind != .showWidget)
        if kind.isAnnotationOnly {
            return .annotationCommitted(ActivePreviewCommand(commandID: update.commandID, kind: kind, sourceObservation: source, payload: payload))
        }
        func refused(_ reason: SessionRejectionReason) -> CommandIngestionOutcome { .rejected(commandID: update.commandID, reason: reason) }
        if _preferences.guideOnly && kind.actsInApps { return refused(.readOnlyModeActive) }
        if waiting != nil { return refused(.pendingReviewBlocksExecution) }
        if isInsideQuietPeriodLocked(for: kind) { return refused(.quietPeriodActive) }
        guard stillShowsLocked(source, in: liveObservation) else { return refused(.targetMovedOrContentChanged) }

        let action = ValidatedActionProposal(
            commandID: update.commandID, toolCallID: payload.toolCallID ?? "live-\(_connectionNamespace)-\(update.sequenceID)-\(update.commandID)",
            kind: kind, sourceObservation: source, payload: payload,
            targetPointCG: payload.pointsCG(on: source).last ?? payload.elementToken.flatMap { source.elementCenterCG(forToken: $0) },
            approvedByReview: nil)
        guard shouldRequireActionReviewLocked(kind: kind, payload: payload) else { return .actionReady(action) }

        let warning = kind == .hotkey ? payload.hotkeyChord.flatMap { Self.guardedHotkeySummary(for: $0, inFilePanel: _inFilePanel) } : nil
        // Keep the local warning first. The call may also name recipients or affected files.
        let detail = payload.reviewSummary.flatMap { warning != nil && ($0.isEmpty || $0 == warning) ? nil : $0 }
        let said = [warning, detail].compactMap { $0 }
        let review = ActionReviewRequest(
            commandID: update.commandID, kind: kind,
            title: payload.targetLabel ?? (warning != nil ? "Keyboard shortcut" : kind.rawValue.capitalized),
            summary: said.isEmpty ? "Review before executing \(kind.rawValue) on \(payload.targetLabel ?? source.windowTitle)" : said.joined(separator: " "),
            sourceObservation: source)
        waiting = (review, action)
        return .reviewRequired(review)
    }

    /// Whether the window it was planned on is where it was, showing what it showed.
    private func stillShowsLocked(_ source: Observation, in live: Observation?) -> Bool {
        guard let live = live ?? _latestObservation else { return false }
        return live.epoch == _stateEpoch && source.matchesLiveTarget(live)
    }

    // MARK: - Action Review Resolution

    public func resolvePendingReview(decision: ReviewDecision, liveObservation: Observation? = nil) -> Result<ValidatedActionProposal, SessionRejectionReason> {
        withLock {
            guard var action = waiting?.action else { return .failure(.cancelled) }
            waiting = nil
            guard decision != .denied else { return .failure(.cancelled) }
            guard stillShowsLocked(action.sourceObservation, in: liveObservation) else { return .failure(.targetMovedOrContentChanged) }
            action.approvedByReview = decision
            return .success(action)
        }
    }

    // MARK: - Dispatch Lifecycle & Typing

    public func markActionDispatched(_ commandID: String, kind: CommandKind) {
        withLock { _ = inFlightDispatchedCommandIDs.insert(commandID) }
    }

    public func markActionCompleted(_ commandID: String) {
        withLock { _ = inFlightDispatchedCommandIDs.remove(commandID) }
    }

    // MARK: - Helpers

    /// A process-bound quit has no screenshot or focus target. Apply the same session
    /// and physical-input gates as a shortcut without allowing a provider to claim user intent.
    var allowsNamedAppQuit: Bool {
        withLock { !_preferences.guideOnly && !_isPausedForLockOrSecureInput && waiting == nil && !isInsideQuietPeriodLocked(for: .hotkey) }
    }

    private func isInsideQuietPeriodLocked(for kind: CommandKind) -> Bool {
        let nowNS = inputClock()
        func isRecent(_ inputNS: UInt64, _ quietMS: Int) -> Bool {
            inputNS > 0 && LiveClock.elapsedMilliseconds(since: inputNS, now: nowNS) < Double(quietMS)
        }
        return isRecent(lastPhysicalPointerNS, _preferences.pointerQuietPeriodMS) || isRecent(lastPhysicalClickNS, _preferences.clickQuietPeriodMS)
            || (kind == .text || kind == .hotkey) && isRecent(lastPhysicalKeyboardNS, _preferences.keyboardQuietPeriodMS)
    }

    /// A run's chords by the spellings the driver's normalize_key_chord accepts.
    private static func chords(in run: String?) -> [(mods: Set<String>, key: String)] {
        (run ?? "").split(separator: ",").compactMap { step in
            let tokens = step.lowercased().filter { !$0.isWhitespace }.split(separator: "+").map { token -> String in
                switch String(token) {
                case "command", "meta", "super", "super_l", "super_r", "win", "⌘": "cmd"
                case "option", "alt", "alt_l", "alt_r", "⌥": "opt"
                case "control", "control_l", "control_r", "⌃": "ctrl"
                case "shift_l", "shift_r", "⇧": "shift"
                case "delete", "del", "⌫", "forward_delete", "forward-delete", "forwarddelete", "fwd_delete", "fwddelete": "backspace"
                case "escape", "⎋": "esc"
                case "enter", "numpadenter", "kp_enter", "kpenter": "return"
                default: String(token)
                }
            }
            return tokens.last.map { (Set(tokens.dropLast()), $0) }
        }
    }

    /// Returns a human-readable confirmation prompt when a key chord (or any step in a comma-separated run)
    /// quits an app, closes a window/tab, deletes/empties Trash, or triggers a send shortcut.
    public static func guardedHotkeySummary(for chordRun: String, inFilePanel: Bool = false) -> String? {
        for (mods, key) in chords(in: chordRun) where mods.contains("cmd") {
            switch key {
            // With Option too: ⌥⌘Q quits, ⌥⌘W closes every window. ⌃⌘Q locks the screen, and the driver never sends it.
            case "q" where !mods.contains("ctrl"): return "Quit app (⌘Q)?"
            case "w": return "Close window or tab (⌘W)?"
            case "esc" where mods == ["cmd", "opt"]: return "Force quit app (⌥⌘⎋)?"
            case "backspace" where mods.contains("shift"): return "Empty Trash (⇧⌘⌫)?"
            case "backspace" where mods == ["cmd"]: return "Delete or move to Trash (⌘⌫)?"
            case "d" where mods == ["cmd", "shift"] && !inFilePanel: return "Send message or email (⇧⌘D)?"
            default: continue
            }
        }
        return nil
    }

    /// Whether pressing a control with this name sends, buys, posts or deletes something. A long name is a headline
    /// or a message that happens to use the word, not the button that does it.
    static func isConsequential(label: String) -> Bool {
        let words = label.lowercased().split { !$0.isLetter }.map(String.init)
        if guardedNames.contains(label.lowercased()) { return true }
        return words.count <= 5 && (words.contains { guardedKeywords.contains($0) } || guardedPhrases.contains(where: label.lowercased().contains)) || label.count <= 12 && guardedParts.contains(where: label.contains)
    }

    enum ReturnKey { case plain, withCommand }

    /// How a run of chords presses Return: alone or with ⌘ or ⌃, which is how most apps send. Nil when it doesn't.
    static func returnKey(in chordRun: String?) -> ReturnKey? {
        let found = chords(in: chordRun).filter { $0.key == "return" && $0.mods.isSubset(of: ["cmd", "ctrl"]) }
        return found.isEmpty ? nil : found.allSatisfy(\.mods.isEmpty) ? .plain : .withCommand
    }

    /// Whether a run ends on a shortcut that brings up an Open or Save panel, or the folder box in one.
    static func opensPanel(_ chordRun: String?) -> Bool {
        guard let last = chords(in: chordRun).last else { return false }
        return last.mods == ["cmd"] && ["o", "s"].contains(last.key) || last.mods == ["cmd", "shift"] && ["s", "g"].contains(last.key)
    }

    /// Whether a run presses this key with nothing held: Space, or Delete.
    static func presses(_ key: String, in chordRun: String?) -> Bool { chords(in: chordRun).contains { $0.key == key && $0.mods.isEmpty } }

    private static let messageWords: Set<String> = [
        "message", "messages", "imessage", "reply", "comment", "chat", "tweet", "mesaj", "yanıt", "yanıtla", "yorum", "sohbet",
        "mensaje", "respuesta", "responder", "comentario", "mensagem", "resposta", "comentário", "répondre", "réponse", "commentaire",
        "nachricht", "antwort", "antworten", "kommentar", "messaggio", "risposta", "rispondi", "commento"]

    /// The parts of a mail. Return in them is harmless; ⌘Return sends it from any of them.
    private static let mailWords: Set<String> = [
        "body", "subject", "recipients", "to", "cc", "bcc", "konu", "kime", "asunto", "para", "assunto", "objet", "à", "betreff", "an", "oggetto"]

    /// Whether Return in a field with this name sends what is in it: a chat, a reply, a comment. Not a search through messages.
    static func returnSends(from field: String, by key: ReturnKey = .plain) -> Bool {
        let words = Set(field.lowercased().split { !$0.isLetter }.map(String.init))
        if key == .withCommand, !words.isDisjoint(with: mailWords) { return true }
        guard words.isDisjoint(with: ["body", "subject", "search", "find", "filter", "ara", "buscar", "suche", "rechercher", "cerca"]) else { return false }
        return !words.isDisjoint(with: messageWords) || ["消息", "留言", "评论", "メッセージ", "コメント", "메시지", "댓글"].contains(where: field.contains)
    }

    func shouldRequireActionReview(kind: CommandKind, payload: CommandPayload) -> Bool {
        withLock { shouldRequireActionReviewLocked(kind: kind, payload: payload) }
    }

    private func shouldRequireActionReviewLocked(kind: CommandKind, payload: CommandPayload) -> Bool {
        if payload.requiresReview { return true }
        if kind == .hotkey, let chord = payload.hotkeyChord, Self.guardedHotkeySummary(for: chord, inFilePanel: _inFilePanel) != nil { return true }
        // Only what is being clicked or pressed counts; ordinary typed prose never triggers a review.
        guard kind.isClick else { return false }
        if let label = payload.targetLabel, Self.isConsequential(label: label) { return true }
        if let summary = payload.reviewSummary, Self.isConsequential(label: summary) { return true }
        let corpus = [payload.targetLabel, payload.reviewSummary].compactMap { $0?.lowercased() }.joined(separator: " ")
        return corpus.split { !$0.isLetter && !$0.isNumber }.contains { Self.guardedKeywords.contains(String($0)) }
    }
}

import CoreGraphics
import Foundation

/// The in-process practice driver: acts on the practice document and buttons with no real input.
public final class FixtureComputahDriver: ComputahDriverBridge, @unchecked Sendable {
    private let lock = NSLock()
    private var _documentText: String = "Quarterly review notes:\n- Export final deck"
    private var _executedToolCallIDs: Set<String> = []
    private var _perCharDelayMS: UInt64 = 12
    private var _simulateDisconnectAfterNextDispatch: Bool = false
    private var _onDocumentChanged: (@Sendable (String) -> Void)?

    public var documentText: String { lock.withLock { _documentText } }
    public var executedToolCallIDs: Set<String> { lock.withLock { _executedToolCallIDs } }
    public var perCharDelayMS: UInt64 {
        get { lock.withLock { _perCharDelayMS } }
        set { lock.withLock { _perCharDelayMS = newValue } }
    }
    public var simulateDisconnectAfterNextDispatch: Bool {
        get { lock.withLock { _simulateDisconnectAfterNextDispatch } }
        set { lock.withLock { _simulateDisconnectAfterNextDispatch = newValue } }
    }
    public var onDocumentChanged: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onDocumentChanged } }
        set { lock.withLock { _onDocumentChanged = newValue } }
    }

    public init() {}

    public func health() async -> ComputahHealthSummary {
        ComputahHealthSummary(
            ok: true, protocolVersion: 1, backend: "fixture-computah-driver",
            detail: "In-process controlled fixture enforcing lease, snapshot, content, and idempotency checks"
        )
    }

    public func resetDocument(_ text: String) {
        let callback = lock.withLock { () -> (@Sendable (String) -> Void)? in
            _documentText = text
            return _onDocumentChanged
        }
        callback?(text)
    }

    public func execute(
        proposal: ValidatedActionProposal,
        liveObservation: Observation,
        coordinator: LiveSessionCoordinator
    ) async -> ComputahActionReceipt {
        let startNS = LiveClock.monotonicNanoseconds()

        guard proposal.sourceObservation.matchesLiveTarget(liveObservation),
              liveObservation.epoch == coordinator.stateEpoch
        else {
            return ComputahActionReceipt(
                ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: "stale_input_context", message: "Refused: content or target changed in place before dispatch."
            )
        }

        let isDuplicate = lock.withLock { !_executedToolCallIDs.insert(proposal.toolCallID).inserted }
        if isDuplicate {
            return ComputahActionReceipt(
                ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: "duplicate_tool_call", message: "Refused duplicate execution of \(proposal.toolCallID)."
            )
        }

        coordinator.markActionDispatched(proposal.commandID, kind: proposal.kind)

        let shouldDisconnect = lock.withLock { () -> Bool in
            guard _simulateDisconnectAfterNextDispatch else { return false }
            _simulateDisconnectAfterNextDispatch = false
            return true
        }
        if shouldDisconnect {
            coordinator.beginNewConnectionNamespace()
            return ComputahActionReceipt(
                ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: "disconnected_after_dispatch",
                message: "Connection dropped after dispatch; side effect marked orphaned and will not replay."
            )
        }

        switch proposal.kind {
        case .text:
            let rawText = proposal.payload.text ?? ""
            var committed = ""
            let startEpoch = coordinator.stateEpoch
            let startSteering = coordinator.steeringRevision

            for ch in rawText {
                if coordinator.stateEpoch != startEpoch || coordinator.steeringRevision != startSteering {
                    return ComputahActionReceipt(
                        ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                        elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                        refusalCode: "interrupted_while_typing",
                        message: "Typing halted immediately after \(committed.count) chars due to user takeover/steering.",
                        typedTextCommitted: committed
                    )
                }
                committed.append(ch)
                let (updatedDoc, callback, delayMS) = lock.withLock { () -> (String, (@Sendable (String) -> Void)?, UInt64) in
                    _documentText.append(ch)
                    return (_documentText, _onDocumentChanged, _perCharDelayMS)
                }
                callback?(updatedDoc)
                if delayMS > 0 { try? await Task.sleep(nanoseconds: delayMS * 1_000_000) }
            }

            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Typed \(committed.count) chars into fixture document.", typedTextCommitted: committed
            )

        case .click, .doubleClick, .rightClick:
            let label = proposal.payload.targetLabel ?? proposal.payload.elementToken ?? "point"
            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Clicked \(label)"
            )

        default:
            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Executed \(proposal.kind.rawValue)"
            )
        }
    }

    public func emergencyStop(leaseID: String?, reason: String) async {}
}

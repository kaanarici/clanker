import CoreGraphics
import Foundation

/// The in-process practice driver: acts on the practice document and buttons with no real input.
public final class FixtureComputahDriver: ComputahDriverBridge, @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var documentText: String = "Quarterly review notes:\n- Export final deck"
    public private(set) var clickedButtons: [String] = []
    public private(set) var executedToolCallIDs: Set<String> = []
    public private(set) var totalActionsDispatched: Int = 0
    public private(set) var lastStopReason: String?

    public var perCharDelayMS: UInt64 = 12
    public var simulateDisconnectAfterNextDispatch: Bool = false

    public var onDocumentChanged: (@Sendable (String) -> Void)?
    public var onButtonClicked: (@Sendable (String) -> Void)?

    public init() {}

    public func health() async -> ComputahHealthSummary {
        ComputahHealthSummary(
            ok: true, protocolVersion: 1, backend: "fixture-computah-driver",
            detail: "In-process controlled fixture enforcing lease, snapshot, crop-hash, and idempotency checks"
        )
    }

    public func resetDocument(_ text: String) {
        lock.withLock { documentText = text; clickedButtons.removeAll() }
        onDocumentChanged?(text)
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

        let isDuplicate = lock.withLock { () -> Bool in
            if executedToolCallIDs.contains(proposal.toolCallID) { return true }
            executedToolCallIDs.insert(proposal.toolCallID)
            totalActionsDispatched += 1
            return false
        }
        if isDuplicate {
            return ComputahActionReceipt(
                ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                refusalCode: "duplicate_tool_call", message: "Refused duplicate execution of \(proposal.toolCallID)."
            )
        }

        coordinator.markActionDispatched(proposal.commandID, kind: proposal.kind, plannedText: proposal.payload.text)

        let shouldDisconnect = lock.withLock { () -> Bool in
            guard simulateDisconnectAfterNextDispatch else { return false }
            simulateDisconnectAfterNextDispatch = false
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
                guard let safeChunk = coordinator.sanitizeAndRecordTypingChunk(commandID: proposal.commandID, rawChunk: String(ch)) else {
                    return ComputahActionReceipt(
                        ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                        elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                        refusalCode: "interrupted_while_typing", message: "Typing tracker marked interrupted.",
                        typedTextCommitted: committed
                    )
                }
                committed.append(safeChunk)
                let updatedDoc = lock.withLock { () -> String in
                    documentText.append(safeChunk)
                    return documentText
                }
                onDocumentChanged?(updatedDoc)
                if perCharDelayMS > 0 { try? await Task.sleep(nanoseconds: perCharDelayMS * 1_000_000) }
            }

            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID, kind: .text, executionMS: elapsed, sourceObservation: proposal.sourceObservation)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Typed \(committed.count) chars into fixture document.", typedTextCommitted: committed
            )

        case .click, .doubleClick, .rightClick:
            let label = proposal.payload.targetLabel ?? proposal.payload.elementToken ?? "point"
            lock.withLock { clickedButtons.append(label) }
            onButtonClicked?(label)
            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID, kind: proposal.kind, executionMS: elapsed, sourceObservation: proposal.sourceObservation)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Clicked \(label)"
            )

        default:
            let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
            coordinator.markActionCompleted(proposal.commandID, kind: proposal.kind, executionMS: elapsed, sourceObservation: proposal.sourceObservation)
            return ComputahActionReceipt(
                ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                elapsedMS: elapsed, message: "Executed \(proposal.kind.rawValue)"
            )
        }
    }

    public func emergencyStop(leaseID: String?, reason: String) async {
        lock.withLock { lastStopReason = reason }
    }
}

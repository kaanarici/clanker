import CoreGraphics

/// A window in another app that blocks the task until a person answers it.
/// The prototype never acts on it; it only asks a person to.
public struct BlockingDialog: Equatable, Sendable {
    public var appName: String
    public var dialogTitle: String?
    /// One sentence telling the person what to do, e.g. "Choose Save or Don't Save."
    public var instruction: String

    public init(appName: String, dialogTitle: String? = nil, instruction: String) {
        self.appName = appName
        self.dialogTitle = dialogTitle
        self.instruction = instruction
    }
}

/// Identifies one dismissal check. A result only counts for the check that asked for it.
public struct CheckTicket: Equatable, Hashable, Sendable {
    public let epoch: UInt64
    public let sequence: UInt64
}

public enum VerificationResult: Equatable, Sendable {
    /// The verifier saw the exact dialog gone and its parent window in front.
    case dismissed
    case stillOpen
    /// The verifier could not tell (window list unavailable, focus moved, timed out).
    case inconclusive
}

public enum InterventionNote: Equatable, Sendable {
    case stillOpen
    case inconclusive
}

public enum InterventionPhase: Equatable, Sendable {
    case working(appName: String?)
    case blocked(BlockingDialog, note: InterventionNote?)
    case checking(BlockingDialog)
    /// Verified closed; the card settles into the working pill.
    case resuming(BlockingDialog)
    case stopped
}

public enum InterventionEvent: Equatable, Sendable {
    case taskStarted(epoch: UInt64, appName: String?)
    case dialogBlocked(BlockingDialog, epoch: UInt64)
    case recheckRequested
    case verification(VerificationResult, ticket: CheckTicket)
    case stopRequested
    case resumeSettled(epoch: UInt64)
}

/// Requests for the integrator. The model never performs them itself.
public enum InterventionEffect: Equatable, Sendable {
    case verifyDismissal(CheckTicket)
    case cancelVerification(CheckTicket)
    /// Continue only the remaining steps. Emitted solely after a verified dismissal.
    case resumeTask(epoch: UInt64)
    case stopTask(epoch: UInt64)
}

/// Pure state for the blocking-dialog intervention. Every event carries or implies
/// the task epoch; anything from an older epoch, or anything after Stop, is ignored.
public struct DialogInterventionModel: Equatable, Sendable {
    public private(set) var phase: InterventionPhase = .working(appName: nil)
    public private(set) var epoch: UInt64 = 0
    private var stoppedEpoch: UInt64?
    private var pendingCheck: CheckTicket?
    private var sequence: UInt64 = 0

    public init() {}

    public var isStopped: Bool { stoppedEpoch == epoch && phase == .stopped }

    @discardableResult
    public mutating func send(_ event: InterventionEvent) -> [InterventionEffect] {
        switch event {
        case let .taskStarted(newEpoch, app):
            guard newEpoch > epoch else { return [] }
            let cancel = pendingCheck.map { [InterventionEffect.cancelVerification($0)] } ?? []
            epoch = newEpoch
            stoppedEpoch = nil
            pendingCheck = nil
            phase = .working(appName: app)
            return cancel

        case let .dialogBlocked(dialog, eventEpoch):
            guard eventEpoch == epoch, stoppedEpoch != epoch else { return [] }
            switch phase {
            case .working, .blocked, .resuming:
                phase = .blocked(dialog, note: nil)
            case .checking, .stopped:
                break
            }
            return []

        case .recheckRequested:
            guard stoppedEpoch != epoch, case let .blocked(dialog, _) = phase else { return [] }
            sequence += 1
            let ticket = CheckTicket(epoch: epoch, sequence: sequence)
            pendingCheck = ticket
            phase = .checking(dialog)
            return [.verifyDismissal(ticket)]

        case let .verification(result, ticket):
            guard ticket == pendingCheck, ticket.epoch == epoch, stoppedEpoch != epoch,
                  case let .checking(dialog) = phase else { return [] }
            pendingCheck = nil
            switch result {
            case .dismissed:
                phase = .resuming(dialog)
                return [.resumeTask(epoch: epoch)]
            case .stillOpen:
                phase = .blocked(dialog, note: .stillOpen)
            case .inconclusive:
                phase = .blocked(dialog, note: .inconclusive)
            }
            return []

        case .stopRequested:
            guard stoppedEpoch != epoch else { return [] }
            var effects: [InterventionEffect] = pendingCheck.map { [.cancelVerification($0)] } ?? []
            effects.append(.stopTask(epoch: epoch))
            pendingCheck = nil
            stoppedEpoch = epoch
            phase = .stopped
            return effects

        case let .resumeSettled(eventEpoch):
            guard eventEpoch == epoch, stoppedEpoch != epoch, case let .resuming(dialog) = phase else { return [] }
            phase = .working(appName: dialog.appName)
            return []
        }
    }
}

/// Places the card beside the dialog without covering it, inside the visible screen.
/// Rects use top-left origin, y down.
public enum InterventionPlacement {
    public static func frame(for card: CGSize, avoiding dialog: CGRect, in visible: CGRect,
                             margin: CGFloat = 12, gap: CGFloat = 14) -> CGRect {
        let inner = visible.insetBy(dx: margin, dy: margin)
        let size = CGSize(width: min(card.width, inner.width), height: min(card.height, inner.height))
        func clamped(_ origin: CGPoint) -> CGRect {
            CGRect(x: min(max(origin.x, inner.minX), inner.maxX - size.width),
                   y: min(max(origin.y, inner.minY), inner.maxY - size.height),
                   width: size.width, height: size.height)
        }
        let candidates = [
            CGPoint(x: dialog.midX - size.width / 2, y: dialog.maxY + gap),
            CGPoint(x: dialog.midX - size.width / 2, y: dialog.minY - gap - size.height),
            CGPoint(x: dialog.maxX + gap, y: dialog.midY - size.height / 2),
            CGPoint(x: dialog.minX - gap - size.width, y: dialog.midY - size.height / 2),
        ]
        for origin in candidates {
            let rect = clamped(origin)
            if !rect.intersects(dialog.insetBy(dx: -gap / 2, dy: -gap / 2)) { return rect }
        }
        // No room beside it: the top-right corner, the least likely spot for a centred dialog's buttons.
        return clamped(CGPoint(x: inner.maxX - size.width, y: inner.minY))
    }
}

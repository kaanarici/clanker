import CoreGraphics
import Foundation

// MARK: - Multi-Cursor Identity & Palette

/// Identity color for the main agent (cobalt) and concurrent helper shards (teal, amber, violet).
public enum AgentColor: String, Codable, Equatable, Sendable, CaseIterable {
    case cobalt
    case teal
    case amber
    case violet

    /// Palette allocated in order to spawned helpers (cap = 3 concurrent helpers).
    public static let helperPalette: [AgentColor] = [.teal, .amber, .violet]

    public var hex: String {
        switch self {
        case .cobalt: return "#2B6AF5"
        case .teal:   return "#129E95"
        case .amber:  return "#E58D1B"
        case .violet: return "#8B5CF6"
        }
    }

    /// Hue rotation applied to the base cobalt marble cursor to tint a helper shard.
    public var hueRotationDegrees: Double {
        switch self {
        case .cobalt: return 0
        case .teal:   return -38
        case .amber:  return 158
        case .violet: return 58
        }
    }

    public var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .cobalt: return (0.17, 0.42, 0.96)
        case .teal:   return (0.07, 0.62, 0.58)
        case .amber:  return (0.90, 0.55, 0.11)
        case .violet: return (0.55, 0.36, 0.96)
        }
    }
}

/// Where each helper's glass marble rests around the main orb, as an offset from the orb's centre
/// (points, y down). Marbles sit on a ring just outside the orb, over its shoulders, so neither the
/// orb nor the pill under it ever moves; the slots rebalance as helpers come and go.
public enum TeammateSlots {
    public static let marbleDiameter: CGFloat = 20
    /// Orb radius (29) + a hairline gap + marble radius.
    public static let ring: CGFloat = 43

    private static let angles: [Double] = [-28, 208, 12]

    public static func offset(index: Int, count: Int) -> CGVector {
        let last = min(max(1, count), angles.count) - 1
        let angle = angles[min(max(0, index), last)] * .pi / 180
        return CGVector(dx: ring * cos(angle), dy: ring * sin(angle))
    }

    public static func point(around orb: CGPoint, index: Int, count: Int) -> CGPoint {
        let o = offset(index: index, count: count)
        return CGPoint(x: orb.x + o.dx, y: orb.y + o.dy)
    }
}

public enum HelperPhase: String, Codable, Equatable, Sendable {
    case spawning
    case thinking
    case acting
    case waitingForConfirm
    case done
    case stopping
}

/// Lightweight status published on `LiveCompanionController` for the composer orb dots and stop controls.
public struct HelperSummary: Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var task: String
    public var color: AgentColor
    public var phase: HelperPhase

    public init(id: String, name: String, task: String, color: AgentColor, phase: HelperPhase) {
        (self.id, self.name, self.task, self.color, self.phase) = (id, name, task, color, phase)
    }
}

/// Per-frame visual state of one helper shard cursor on the overlay stage.
public struct HelperCursorState: Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var color: AgentColor
    public var phase: HelperPhase
    public var cursor: CursorState
    public var ripples: [ClickRipple]
    public var spawnedAtSec: Double
    public var phaseChangedAtSec: Double
    public var orbOriginCG: CGPoint?
    public var returningToOrb: Bool
    public var returnStartedAtSec: Double?

    /// Tag appears on spawn (first 1.8 s), while waiting for an answer, or on completion.
    public func tagVisibility(at nowSec: Double) -> Double {
        if returningToOrb {
            guard let start = returnStartedAtSec else { return 0 }
            return max(0, 1 - (nowSec - start) / 0.22)
        }
        switch phase {
        case .waitingForConfirm, .done:
            return min(1, max(0, (nowSec - phaseChangedAtSec) / 0.2))
        case .stopping:
            return 0
        case .spawning, .thinking, .acting:
            let age = nowSec - spawnedAtSec
            let intro = min(1, max(0, (age - 0.08) / 0.2))
            let tuck = 1 - min(1, max(0, (age - 1.65) / 0.28))
            return intro * tuck
        }
    }
}

/// Whose turn it is to ask the person something: one card at a time, so `Tab` always means that card. The main agent goes
/// before waiting helpers, and helpers go in the order they came.
public actor ConfirmTurn {
    private var active: (token: UUID, ownerID: String)?
    private var waiting: [(token: UUID, ownerID: String, isMain: Bool, answer: CheckedContinuation<UUID?, Never>)] = []

    public init() {}

    /// Number of callers currently queued behind the active confirmation holder.
    public var waitingCount: Int { waiting.count }

    /// Acquires exclusive ownership of the confirmation slot and returns a unique lease token, or `nil` if cancelled.
    public func acquireToken(ownerID: String, isMain: Bool) async -> UUID? {
        guard !Task.isCancelled else { return nil }
        let token = UUID()
        if active == nil {
            active = (token, ownerID)
            return token
        }
        let granted: UUID? = await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                if Task.isCancelled {
                    answer.resume(returning: nil)
                    return
                }
                let place = isMain ? waiting.firstIndex { !$0.isMain } ?? waiting.endIndex : waiting.endIndex
                waiting.insert((token, ownerID, isMain, answer), at: place)
            }
        } onCancel: {
            Task { await self.giveUp([token]) }
        }
        if let granted, Task.isCancelled {
            release(token: granted)
            return nil
        }
        return granted
    }

    /// False if cancelled while waiting.
    public func acquire(ownerID: String, isMain: Bool) async -> Bool {
        await acquireToken(ownerID: ownerID, isMain: isMain) != nil
    }

    public func release(token: UUID) {
        guard active?.token == token else { return }
        advance()
    }

    public func release(ownerID: String) {
        guard active?.ownerID == ownerID else { return }
        advance()
    }

    /// Drops only queued waiters for `ownerID` without revoking an active holder out-of-band.
    /// Active holders release their own token as they unwind on `@MainActor`, preserving mutex exclusivity.
    public func cancelWaiting(for ownerID: String) {
        giveUp(Set(waiting.filter { $0.ownerID == ownerID }.map(\.token)))
    }

    public func cancelAll(for ownerID: String) {
        cancelWaiting(for: ownerID)
        if active?.ownerID == ownerID { advance() }
    }

    private func advance() {
        let next = waiting.isEmpty ? nil : waiting.removeFirst()
        active = next.map { ($0.token, $0.ownerID) }
        next?.answer.resume(returning: next?.token)
    }

    private func giveUp(_ tokens: Set<UUID>) {
        let leaving = waiting.filter { tokens.contains($0.token) }
        waiting.removeAll { tokens.contains($0.token) }
        leaving.forEach { $0.answer.resume(returning: nil) }
    }
}

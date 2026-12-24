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

    static func angles(count: Int) -> [Double] {
        switch count {
        case 1: return [-28]
        case 2: return [-28, 208]
        default: return [-28, 208, 12]
        }
    }

    public static func offset(index: Int, count: Int) -> CGVector {
        let all = angles(count: max(1, count))
        let deg = all[min(max(0, index), all.count - 1)] * .pi / 180
        return CGVector(dx: ring * cos(deg), dy: ring * sin(deg))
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
    case waitingForQueue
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
    public var statusNote: String?

    public init(
        id: String,
        name: String,
        task: String,
        color: AgentColor,
        phase: HelperPhase = .spawning,
        statusNote: String? = nil
    ) {
        self.id = id
        self.name = name
        self.task = task
        self.color = color
        self.phase = phase
        self.statusNote = statusNote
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

    public init(
        id: String,
        name: String,
        color: AgentColor,
        phase: HelperPhase,
        cursor: CursorState,
        ripples: [ClickRipple] = [],
        spawnedAtSec: Double,
        phaseChangedAtSec: Double? = nil,
        orbOriginCG: CGPoint? = nil,
        returningToOrb: Bool = false,
        returnStartedAtSec: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.phase = phase
        self.cursor = cursor
        self.ripples = ripples
        self.spawnedAtSec = spawnedAtSec
        self.phaseChangedAtSec = phaseChangedAtSec ?? spawnedAtSec
        self.orbOriginCG = orbOriginCG
        self.returningToOrb = returningToOrb
        self.returnStartedAtSec = returnStartedAtSec
    }

    /// Tag appears on spawn (first 1.8 s), whenever waiting on the queue/confirm, or on completion.
    public func tagVisibility(at nowSec: Double) -> Double {
        if returningToOrb {
            guard let start = returnStartedAtSec else { return 0 }
            return max(0, 1 - (nowSec - start) / 0.22)
        }
        switch phase {
        case .waitingForQueue, .waitingForConfirm, .done:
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

// MARK: - Foreground & Confirm Arbitrator

/// Coordinates scarce macOS physical resources across the main agent and concurrent helper agents:
/// - Overlays, screenshots, and background AX actions run in parallel.
/// - Foreground actions (real mouse/keyboard focus) and `Tab` confirm prompts serialize globally
///   with main-agent priority and FIFO ordering among helpers.
public actor ForegroundArbitrator {
    /// One owner at a time; the rest wait in line, the main agent first.
    private struct Turnstile {
        var owner: String?
        var waiting: [(token: UUID, ownerID: String, isMain: Bool, answer: CheckedContinuation<Bool, Never>)] = []

        mutating func take(_ ownerID: String) -> Bool {
            guard owner == nil || owner == ownerID else { return false }
            owner = ownerID
            return true
        }

        mutating func wait(_ token: UUID, _ ownerID: String, isMain: Bool, _ answer: CheckedContinuation<Bool, Never>) {
            let place = isMain ? waiting.firstIndex { !$0.isMain } ?? waiting.endIndex : waiting.endIndex
            waiting.insert((token, ownerID, isMain, answer), at: place)
        }

        mutating func release(_ ownerID: String) {
            guard owner == ownerID else { return }
            let next = waiting.isEmpty ? nil : waiting.removeFirst()
            owner = next?.ownerID
            next?.answer.resume(returning: true)
        }

        mutating func giveUp(where leaves: (UUID, String) -> Bool) {
            let leaving = waiting.filter { leaves($0.token, $0.ownerID) }
            waiting.removeAll { leaves($0.token, $0.ownerID) }
            leaving.forEach { $0.answer.resume(returning: false) }
        }
    }

    private enum Shared: CaseIterable { case foreground, confirm }
    private var lines: [Shared: Turnstile] = [:]

    public init() {}

    /// Exclusive foreground focus. False if cancelled while waiting.
    public func acquireForeground(ownerID: String, isMain: Bool) async -> Bool {
        await acquire(.foreground, ownerID, isMain)
    }

    public func releaseForeground(ownerID: String) { lines[.foreground]?.release(ownerID) }

    /// The one confirmation prompt, so `Tab` is always unambiguous. False if cancelled while waiting.
    public func acquireConfirm(ownerID: String, isMain: Bool) async -> Bool {
        await acquire(.confirm, ownerID, isMain)
    }

    public func releaseConfirm(ownerID: String) { lines[.confirm]?.release(ownerID) }

    /// Releases every lock and cancels every queued waiter belonging to `ownerID`.
    public func cancelAll(for ownerID: String) {
        for line in Shared.allCases {
            lines[line]?.giveUp { $1 == ownerID }
            lines[line]?.release(ownerID)
        }
    }

    private func acquire(_ line: Shared, _ ownerID: String, _ isMain: Bool) async -> Bool {
        if lines[line, default: Turnstile()].take(ownerID) { return true }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { lines[line, default: Turnstile()].wait(token, ownerID, isMain: isMain, $0) }
        } onCancel: {
            Task { await self.giveUp(line, token) }
        }
    }

    private func giveUp(_ line: Shared, _ token: UUID) {
        lines[line]?.giveUp { waiting, _ in waiting == token }
    }
}

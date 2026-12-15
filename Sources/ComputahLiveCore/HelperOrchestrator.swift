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

    public var isTerminal: Bool {
        self == .done || self == .stopping
    }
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
/// - Overlays, screenshots, and background AX actions on distinct windows run in parallel.
/// - Same-window background actions serialize per window ID.
/// - Foreground actions (real mouse/keyboard focus) and `Tab` confirm prompts serialize globally
///   with main-agent priority and FIFO ordering among helpers.
public actor ForegroundArbitrator {
    private struct Waiter {
        let token: UUID
        let ownerID: String
        let isMain: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var foregroundOwner: String?
    private var foregroundWaiters: [Waiter] = []

    private var confirmOwner: String?
    private var confirmWaiters: [Waiter] = []

    private var windowOwners: [UInt64: String] = [:]
    private var windowWaiters: [UInt64: [Waiter]] = [:]

    public init() {}

    /// Acquires exclusive foreground focus. Returns `true` if acquired, `false` if cancelled while waiting.
    public func acquireForeground(ownerID: String, isMain: Bool) async -> Bool {
        if foregroundOwner == nil || foregroundOwner == ownerID {
            foregroundOwner = ownerID
            return true
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if foregroundOwner == nil || foregroundOwner == ownerID {
                    foregroundOwner = ownerID
                    cont.resume(returning: true)
                    return
                }
                let waiter = Waiter(token: token, ownerID: ownerID, isMain: isMain, continuation: cont)
                insertPriority(waiter, into: &foregroundWaiters)
            }
        } onCancel: {
            Task { await self.cancelForegroundWaiter(token: token) }
        }
    }

    public func releaseForeground(ownerID: String) {
        guard foregroundOwner == ownerID else { return }
        if let next = foregroundWaiters.first {
            foregroundWaiters.removeFirst()
            foregroundOwner = next.ownerID
            next.continuation.resume(returning: true)
        } else {
            foregroundOwner = nil
        }
    }

    /// Acquires exclusive confirm prompt slot so `Tab` is always unambiguous.
    public func acquireConfirm(ownerID: String, isMain: Bool) async -> Bool {
        if confirmOwner == nil || confirmOwner == ownerID {
            confirmOwner = ownerID
            return true
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if confirmOwner == nil || confirmOwner == ownerID {
                    confirmOwner = ownerID
                    cont.resume(returning: true)
                    return
                }
                let waiter = Waiter(token: token, ownerID: ownerID, isMain: isMain, continuation: cont)
                insertPriority(waiter, into: &confirmWaiters)
            }
        } onCancel: {
            Task { await self.cancelConfirmWaiter(token: token) }
        }
    }

    public func releaseConfirm(ownerID: String) {
        guard confirmOwner == ownerID else { return }
        if let next = confirmWaiters.first {
            confirmWaiters.removeFirst()
            confirmOwner = next.ownerID
            next.continuation.resume(returning: true)
        } else {
            confirmOwner = nil
        }
    }

    /// Serializes concurrent background actions that target the same window ID while allowing
    /// actions on distinct windows to proceed in parallel.
    public func acquireWindow(_ windowID: UInt64, ownerID: String, isMain: Bool) async -> Bool {
        if windowOwners[windowID] == nil || windowOwners[windowID] == ownerID {
            windowOwners[windowID] = ownerID
            return true
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if windowOwners[windowID] == nil || windowOwners[windowID] == ownerID {
                    windowOwners[windowID] = ownerID
                    cont.resume(returning: true)
                    return
                }
                var list = windowWaiters[windowID] ?? []
                insertPriority(Waiter(token: token, ownerID: ownerID, isMain: isMain, continuation: cont), into: &list)
                windowWaiters[windowID] = list
            }
        } onCancel: {
            Task { await self.cancelWindowWaiter(windowID: windowID, token: token) }
        }
    }

    public func releaseWindow(_ windowID: UInt64, ownerID: String) {
        guard windowOwners[windowID] == ownerID else { return }
        if var list = windowWaiters[windowID], !list.isEmpty {
            let next = list.removeFirst()
            windowWaiters[windowID] = list.isEmpty ? nil : list
            windowOwners[windowID] = next.ownerID
            next.continuation.resume(returning: true)
        } else {
            windowOwners.removeValue(forKey: windowID)
        }
    }

    /// Releases every lock and cancels every queued waiter belonging to `ownerID`.
    public func cancelAll(for ownerID: String) {
        let fgCancelled = foregroundWaiters.filter { $0.ownerID == ownerID }
        foregroundWaiters.removeAll { $0.ownerID == ownerID }
        for w in fgCancelled { w.continuation.resume(returning: false) }
        if foregroundOwner == ownerID { releaseForeground(ownerID: ownerID) }

        let cfCancelled = confirmWaiters.filter { $0.ownerID == ownerID }
        confirmWaiters.removeAll { $0.ownerID == ownerID }
        for w in cfCancelled { w.continuation.resume(returning: false) }
        if confirmOwner == ownerID { releaseConfirm(ownerID: ownerID) }

        for (wid, list) in windowWaiters {
            let matching = list.filter { $0.ownerID == ownerID }
            let remaining = list.filter { $0.ownerID != ownerID }
            windowWaiters[wid] = remaining.isEmpty ? nil : remaining
            for w in matching { w.continuation.resume(returning: false) }
        }
        for (wid, owner) in windowOwners where owner == ownerID {
            releaseWindow(wid, ownerID: ownerID)
        }
    }

    public var currentForegroundOwner: String? { foregroundOwner }
    public var currentConfirmOwner: String? { confirmOwner }
    public var queuedForegroundCount: Int { foregroundWaiters.count }

    private func insertPriority(_ waiter: Waiter, into list: inout [Waiter]) {
        if waiter.isMain {
            if let firstHelper = list.firstIndex(where: { !$0.isMain }) {
                list.insert(waiter, at: firstHelper)
            } else {
                list.append(waiter)
            }
        } else {
            list.append(waiter)
        }
    }

    private func cancelForegroundWaiter(token: UUID) {
        guard let idx = foregroundWaiters.firstIndex(where: { $0.token == token }) else { return }
        let removed = foregroundWaiters.remove(at: idx)
        removed.continuation.resume(returning: false)
    }

    private func cancelConfirmWaiter(token: UUID) {
        guard let idx = confirmWaiters.firstIndex(where: { $0.token == token }) else { return }
        let removed = confirmWaiters.remove(at: idx)
        removed.continuation.resume(returning: false)
    }

    private func cancelWindowWaiter(windowID: UInt64, token: UUID) {
        guard var list = windowWaiters[windowID],
              let idx = list.firstIndex(where: { $0.token == token })
        else { return }
        let removed = list.remove(at: idx)
        windowWaiters[windowID] = list.isEmpty ? nil : list
        removed.continuation.resume(returning: false)
    }
}

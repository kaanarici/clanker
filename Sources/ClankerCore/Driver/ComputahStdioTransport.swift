import CoreGraphics
import Foundation

// MARK: - App-Facing Action Receipt, Health Summary & Bridge Protocol

public struct ComputahActionReceipt: Equatable, Codable, Sendable {
    public let ok: Bool
    public let commandID: String
    public let toolCallID: String
    public let method: String
    public let elapsedMS: Double
    public let refusalCode: String?
    public let message: String?
    public let typedTextCommitted: String?
    public let effectKind: String?
    public let coveringWindowID: UInt64?
    /// True when an earlier substep of this action (focus click, typed text, or earlier keys in a run)
    /// already landed before a later substep failed, so automatic whole-action retry must not replay it.
    public let partialDelivery: Bool
    /// True when delivery itself was ambiguous (e.g. click interrupted after mouse-down or uncertain AX text write).
    public let deliveryUncertain: Bool
    /// Sent, but the control doesn't hold what was asked for, or only part of it.
    var readBackDiffers: Bool { effectKind == "suspected_noop" || effectKind == "partial" || deliveryUncertain }

    public init(
        ok: Bool,
        commandID: String,
        toolCallID: String,
        method: String,
        elapsedMS: Double,
        refusalCode: String? = nil,
        message: String? = nil,
        typedTextCommitted: String? = nil,
        effectKind: String? = nil,
        coveringWindowID: UInt64? = nil,
        partialDelivery: Bool = false,
        deliveryUncertain: Bool = false
    ) {
        self.ok = ok; self.commandID = commandID; self.toolCallID = toolCallID
        self.method = method; self.elapsedMS = elapsedMS; self.refusalCode = refusalCode
        self.message = message; self.typedTextCommitted = typedTextCommitted
        self.effectKind = effectKind; self.coveringWindowID = coveringWindowID
        self.partialDelivery = partialDelivery; self.deliveryUncertain = deliveryUncertain
    }

    /// The same receipt with more to say.
    func saying(_ more: String) -> ComputahActionReceipt {
        ComputahActionReceipt(ok: ok, commandID: commandID, toolCallID: toolCallID, method: method, elapsedMS: elapsedMS, refusalCode: refusalCode,
                              message: [message, more].compactMap { $0 }.joined(separator: " "), typedTextCommitted: typedTextCommitted,
                              effectKind: effectKind, coveringWindowID: coveringWindowID, partialDelivery: partialDelivery,
                              deliveryUncertain: deliveryUncertain)
    }

    /// A refusal of `proposal`, timed from `startNS`.
    static func refused(_ proposal: ValidatedActionProposal, method: String? = nil, since startNS: UInt64,
                        code: String, message: String, partialDelivery: Bool = false, typedTextCommitted: String? = nil) -> ComputahActionReceipt {
        ComputahActionReceipt(
            ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
            method: method ?? proposal.kind.rawValue, elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
            refusalCode: code, message: message, typedTextCommitted: typedTextCommitted, effectKind: "refused",
            partialDelivery: partialDelivery)
    }
}

public struct ComputahHealthSummary: Equatable, Codable, Sendable {
    public let ok: Bool
    public let protocolVersion: Int
    public let backend: String
    public let detail: String
    public let permissions: ComputahPermissionStatus?

    public init(ok: Bool, protocolVersion: Int, backend: String, detail: String, permissions: ComputahPermissionStatus? = nil) {
        self.ok = ok; self.protocolVersion = protocolVersion; self.backend = backend
        self.detail = detail; self.permissions = permissions
    }
}

public protocol ComputahDriverBridge: AnyObject, Sendable {
    func health() async -> ComputahHealthSummary
    func execute(
        proposal: ValidatedActionProposal,
        liveObservation: Observation,
        coordinator: LiveSessionCoordinator
    ) async -> ComputahActionReceipt
    func emergencyStop(leaseID: String?, reason: String) async
}

// MARK: - Which Display Owns a Window

public enum ComputahWindowSelector {
    public static func ownerDisplayID(for window: ComputahWindowInfo, displays: [ComputahDisplayInfo]) -> UInt32? {
        guard !displays.isEmpty else { return nil }
        let center = window.bounds.center
        if let containing = displays.first(where: { $0.bounds.contains(x: Double(center.x), y: Double(center.y)) }) {
            return containing.displayID
        }
        return displays
            .compactMap { disp -> (UInt32, Double)? in
                window.bounds.intersection(disp.bounds).map { (disp.displayID, $0.area) }
            }
            .max(by: { $0.1 < $1.1 })?.0
    }
}

// MARK: - NDJSON Transport

public protocol ComputahNDJSONTransport: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var description: String { get }
    func start(onLine: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (String) -> Void) throws
    func writeLine(_ data: Data) throws
    func terminate()
}

/// Runs `computah` over stdio pipes without `--disclaim` so the child
/// inherits TCC permissions (Accessibility & Screen Recording) from `Clanker.app`.
public final class ComputahStdioProcessTransport: ComputahNDJSONTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let startLock = NSLock()
    private let writeLock = NSLock()
    public let binaryURL: URL
    public let arguments: [String]
    /// No reply is this long. A driver that never ends its line would fill the memory.
    var longestLine = 64 << 20
    private var process: Process?
    private var stdinPipe: Pipe?
    private var generation: UInt64 = 0

    public init(binaryURL: URL, arguments: [String] = ["--attended"]) {
        self.binaryURL = binaryURL
        self.arguments = arguments
    }

    deinit {
        terminate()
    }
    public var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: binaryURL.path) }
    public var description: String { binaryURL.path }

    public func start(
        onLine: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (String) -> Void
    ) throws {
        startLock.lock()
        defer { startLock.unlock() }
        if lock.withLock({ process?.isRunning ?? false }) { return }
        guard isAvailable else {
            throw ComputahClientError.binaryNotFound("computah driver binary not found at \(binaryURL.path)")
        }

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments
        proc.environment = ProcessInfo.processInfo.environment

        let inPipe = Pipe()
        let outPipe = Pipe()
        // Writing to a driver that just died is an error to report. By default it ends the app.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let (prevProc, prevIn, myGen) = lock.withLock { () -> (Process?, Pipe?, UInt64) in
            let oldProc = process
            let oldIn = stdinPipe
            generation += 1
            process = proc
            stdinPipe = inPipe
            return (oldProc, oldIn, generation)
        }
        if let prevProc, prevProc.isRunning { prevProc.terminate() }
        closeStdinPipe(prevIn)

        // Only the reader closes its end, once the driver is gone: closed under it, `availableData` ends the app.
        let readHandle = outPipe.fileHandleForReading, longestLine = longestLine
        let thread = Thread { [weak self] in
            var buffer = Data()
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                var rest = chunk[...]
                while let nl = rest.firstIndex(of: 0x0A) {
                    buffer.append(rest[..<nl])
                    rest = rest[(nl + 1)...]
                    if !buffer.isEmpty { onLine(buffer) }
                    buffer = Data()
                }
                buffer.append(rest)
                if buffer.count > longestLine { proc.terminate(); buffer = Data(); break }
            }
            if !buffer.isEmpty { onLine(buffer) }
            try? readHandle.close()
            let (isCurrent, oldIn) = self?.lock.withLock { () -> (Bool, Pipe?) in
                guard self?.generation == myGen else { return (false, nil) }
                let pipe = self?.stdinPipe
                self?.process = nil
                self?.stdinPipe = nil
                return (true, pipe)
            } ?? (false, nil)
            self?.closeStdinPipe(oldIn)
            if isCurrent {
                let status = proc.isRunning ? -1 : proc.terminationStatus
                onClosed("computah driver stdout closed (exit \(status))")
            }
        }
        thread.name = "computah-ndjson-reader"
        thread.start()
    }

    private func closeStdinPipe(_ pipe: Pipe?) {
        guard let pipe else { return }
        // Serialize pipe close with `writeLine` so a POSIX fd cannot be closed and reused mid-write.
        writeLock.lock()
        defer { writeLock.unlock() }
        try? pipe.fileHandleForWriting.close()
    }

    public func writeLine(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let handle = lock.withLock({ stdinPipe?.fileHandleForWriting }) else {
            throw ComputahClientError.transportClosed("computah stdin pipe unavailable")
        }
        try handle.write(contentsOf: data)
    }

    public func terminate() {
        startLock.lock()
        defer { startLock.unlock() }
        let (proc, inPipe) = lock.withLock { () -> (Process?, Pipe?) in
            let state = (process, stdinPipe)
            generation += 1
            process = nil; stdinPipe = nil
            return state
        }
        // Terminate child first so any blocked kernel `write()` on a full pipe unblocks with EPIPE
        // before `closeStdinPipe` acquires `writeLock`.
        if let proc, proc.isRunning { proc.terminate() }
        if let inPipe {
            if writeLock.try() {
                try? inPipe.fileHandleForWriting.close()
                writeLock.unlock()
            } else {
                // If a wedged child ignores SIGTERM while `writeLine` is blocked on a full pipe,
                // escalate to SIGKILL after 50 ms so `terminate()` / `deinit` cannot hang indefinitely.
                if let proc, proc.isRunning {
                    let deadline = LiveClock.monotonicNanoseconds() + 50_000_000
                    while proc.isRunning, LiveClock.monotonicNanoseconds() < deadline {
                        if writeLock.try() {
                            try? inPipe.fileHandleForWriting.close()
                            writeLock.unlock()
                            return
                        }
                        usleep(2_000)
                    }
                    if proc.isRunning { _ = kill(proc.processIdentifier, SIGKILL) }
                }
                closeStdinPipe(inPipe)
            }
        }
    }
}

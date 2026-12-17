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
    public let nonReplayableID: String?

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
        nonReplayableID: String? = nil
    ) {
        self.ok = ok; self.commandID = commandID; self.toolCallID = toolCallID
        self.method = method; self.elapsedMS = elapsedMS; self.refusalCode = refusalCode
        self.message = message; self.typedTextCommitted = typedTextCommitted
        self.effectKind = effectKind; self.nonReplayableID = nonReplayableID
    }

    /// A refusal of `proposal`, timed from `startNS`.
    static func refused(_ proposal: ValidatedActionProposal, method: String? = nil, since startNS: UInt64,
                        code: String, message: String) -> ComputahActionReceipt {
        ComputahActionReceipt(
            ok: false, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
            method: method ?? proposal.kind.rawValue, elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
            refusalCode: code, message: message, effectKind: "refused")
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

// MARK: - NDJSON Transport (Real Child Process + Offline Mock)

public protocol ComputahNDJSONTransport: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var description: String { get }
    func start(onLine: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (String) -> Void) throws
    func writeLine(_ data: Data) throws
    func terminate()
}

/// Runs `computah --no-shared-daemon` over stdio pipes without `--disclaim` so the child
/// inherits TCC permissions (Accessibility & Screen Recording) from `ComputahLive.app`.
public final class ComputahStdioProcessTransport: ComputahNDJSONTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let writeLock = NSLock()
    public let binaryURL: URL
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var generation: UInt64 = 0

    public init(binaryURL: URL) { self.binaryURL = binaryURL }
    public var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: binaryURL.path) }
    public var description: String { binaryURL.path }

    public func start(
        onLine: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (String) -> Void
    ) throws {
        if lock.withLock({ process?.isRunning ?? false }) { return }
        guard isAvailable else {
            throw ComputahClientError.binaryNotFound("computah driver binary not found at \(binaryURL.path)")
        }

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = ["--no-shared-daemon", "--attended"]

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "COMPUTAH_DISCLAIM")
        env["COMPUTAH_SHARED_DAEMON"] = "0"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let (prevIn, prevOut, myGen) = lock.withLock { () -> (Pipe?, Pipe?, UInt64) in
            let oldIn = stdinPipe, oldOut = stdoutPipe
            generation += 1
            process = proc
            stdinPipe = inPipe
            stdoutPipe = outPipe
            return (oldIn, oldOut, generation)
        }
        try? prevIn?.fileHandleForWriting.close()
        try? prevOut?.fileHandleForReading.close()

        let readHandle = outPipe.fileHandleForReading
        let thread = Thread { [weak self] in
            var buffer = Data()
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if !line.isEmpty { onLine(line) }
                }
            }
            if !buffer.isEmpty { onLine(buffer) }
            try? readHandle.close()
            let isCurrent = self?.lock.withLock { self?.generation == myGen } ?? false
            if isCurrent {
                let status = proc.isRunning ? -1 : proc.terminationStatus
                onClosed("computah driver stdout closed (exit \(status))")
            }
        }
        thread.name = "computah-ndjson-reader"
        thread.start()
    }

    public func writeLine(_ data: Data) throws {
        guard let handle = lock.withLock({ stdinPipe?.fileHandleForWriting }) else {
            throw ComputahClientError.transportClosed("computah stdin pipe unavailable")
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        try handle.write(contentsOf: data)
    }

    public func terminate() {
        let (proc, inPipe, outPipe) = lock.withLock { () -> (Process?, Pipe?, Pipe?) in
            let state = (process, stdinPipe, stdoutPipe)
            generation += 1
            process = nil; stdinPipe = nil; stdoutPipe = nil
            return state
        }
        try? inPipe?.fileHandleForWriting.close()
        try? outPipe?.fileHandleForReading.close()
        if let proc, proc.isRunning { proc.terminate() }
    }
}

// MARK: - Standalone Computah NDJSON Process Client

public final class ComputahProcessClient: ComputahDriverBridge, @unchecked Sendable {
    private let lock = NSLock()
    public let transport: ComputahNDJSONTransport
    public let binaryURL: URL?

    private var started = false
    private var requestCounter: UInt64 = 1
    private var pending: [String: CheckedContinuation<ComputahServerMessage, Error>] = [:]
    public var onAsyncEvent: (@Sendable (ComputahAsyncEvent) -> Void)?
    public var defaultTimeoutSeconds: Double = 15.0
    /// Take the driver's foreground lock only for the instant of each action, then release it.
    /// The lock blocks all human input except Escape, so it must never be held between actions.
    public var foregroundPerAction: Bool {
        get { lock.withLock { _foregroundPerAction } }
        set { lock.withLock { _foregroundPerAction = newValue } }
    }
    private var _foregroundPerAction = false
    /// True while this client holds the driver's foreground lock for an action.
    public var holdingForeground: Bool { lock.withLock { _holdingForeground } }
    private var _holdingForeground = false

    public init(binaryURL: URL) {
        self.binaryURL = binaryURL
        self.transport = ComputahStdioProcessTransport(binaryURL: binaryURL)
    }

    public init(transport: ComputahNDJSONTransport) {
        self.binaryURL = nil
        self.transport = transport
    }

    public static func locateBinary(repoRoot: URL? = nil) -> URL? {
        let fm = FileManager.default
        let executable: (URL) -> URL? = { fm.isExecutableFile(atPath: $0.path) ? $0 : nil }

        if let envPath = ProcessInfo.processInfo.environment["COMPUTAH_BINARY"], !envPath.isEmpty,
           let found = executable(URL(fileURLWithPath: envPath)) {
            return found
        }
        if let root = repoRoot, let found = locateRepoBinary(repoRoot: root) { return found }

        let bundleCandidates: [URL?] = [
            // Contents/Helpers: a binary in Contents/MacOS counts as the app itself and gets its own Dock icon.
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/computah"),
            Bundle.main.resourceURL?.appendingPathComponent("computah"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/computah")
        ]
        for case let candidate? in bundleCandidates {
            if let found = executable(candidate) { return found }
        }

        let walkRoots = [
            Bundle.main.bundleURL,
            Bundle.main.executableURL?.deletingLastPathComponent(),
            URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent(),
            URL(fileURLWithPath: fm.currentDirectoryPath)
        ].compactMap { $0 }

        for start in walkRoots {
            var cur = start.standardizedFileURL
            for _ in 0..<8 {
                if let found = locateRepoBinary(repoRoot: cur) { return found }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                if let found = executable(URL(fileURLWithPath: String(dir)).appendingPathComponent("computah")) {
                    return found
                }
            }
        }
        return nil
    }

    public static func locateRepoBinary(repoRoot: URL) -> URL? {
        for rel in ["driver/target/release/computah", "driver/target/debug/computah", "target/release/computah", "target/debug/computah"] {
            let url = repoRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    private func ensureStarted() throws {
        guard lock.withLock({ !started }) else { return }
        try transport.start(
            onLine: { [weak self] in self?.handleIncomingLine($0) },
            onClosed: { [weak self] in self?.handleTransportClosed($0) }
        )
        lock.withLock { started = true }
    }

    private func failAllPending(with error: Error, resetStarted: Bool = false) {
        let waiters = lock.withLock { () -> [CheckedContinuation<ComputahServerMessage, Error>] in
            if resetStarted { started = false }
            let list = Array(pending.values)
            pending.removeAll()
            return list
        }
        for cont in waiters { cont.resume(throwing: error) }
    }

    private func handleIncomingLine(_ lineData: Data) {
        do {
            let msg = try ComputahNDJSONWire.decodeServerMessage(lineData: lineData)
            switch msg {
            case .result(let requestID, _, _, _):
                lock.withLock { pending.removeValue(forKey: requestID) }?.resume(returning: msg)
            case .event(let ev):
                lock.withLock { onAsyncEvent }?(ev)
            case .protocolError(let message):
                failAllPending(with: ComputahClientError.protocolError(message))
            }
        } catch {
            failAllPending(with: error)
        }
    }

    /// The driver process exited on its own (a crash); not called after `shutdown()` or `terminate()`.
    public var onUnexpectedExit: (@Sendable (String) -> Void)?
    private var closingOnPurpose = false

    private func handleTransportClosed(_ reason: String) {
        failAllPending(with: ComputahClientError.transportClosed(reason), resetStarted: true)
        if !lock.withLock({ closingOnPurpose }) { onUnexpectedExit?(reason) }
    }

    private func nextRequestID(prefix: String) -> String {
        lock.withLock {
            let n = requestCounter
            requestCounter += 1
            return "\(prefix)-\(n)"
        }
    }

    public func sendRawRequest(
        requestID: String,
        wireData: Data,
        timeoutSeconds: Double? = nil
    ) async throws -> (ok: Bool, resultData: Data?, error: ComputahProtocolError?) {
        try ensureStarted()
        let timeout = timeoutSeconds ?? defaultTimeoutSeconds
        let msg: ComputahServerMessage = try await withCheckedThrowingContinuation { cont in
            lock.withLock { pending[requestID] = cont }
            if timeout > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    let timedOut = self?.lock.withLock { self?.pending.removeValue(forKey: requestID) }
                    timedOut?.resume(throwing: ComputahClientError.timeout(requestID))
                }
            }
            do {
                try transport.writeLine(wireData)
            } catch {
                lock.withLock { pending.removeValue(forKey: requestID) }?.resume(throwing: error)
            }
        }
        switch msg {
        case .result(_, let ok, let resultData, let error):
            return (ok, resultData, error)
        case .protocolError(let message):
            throw ComputahClientError.protocolError(message)
        case .event:
            throw ComputahClientError.invalidResponse("Unexpected event matched to request \(requestID)")
        }
    }

    private func call<T: Decodable>(
        prefix: String,
        timeout: Double? = nil,
        encode: (String) throws -> Data
    ) async throws -> T {
        let reqID = nextRequestID(prefix: prefix)
        let resp = try await sendRawRequest(requestID: reqID, wireData: try encode(reqID), timeoutSeconds: timeout)
        if !resp.ok {
            throw ComputahClientError.driverError(
                resp.error ?? ComputahProtocolError(code: "driver_error", message: "computah returned ok=false")
            )
        }
        guard let data = resp.resultData else {
            throw ComputahClientError.invalidResponse("Missing result payload for \(T.self)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Typed RPC Methods

    public func healthReport() async throws -> ComputahHealthReport {
        try await call(prefix: "health", timeout: 5.0) { try ComputahNDJSONWire.encodeEnvelope(requestID: $0, method: "health") }
    }

    public func listDisplays() async throws -> [ComputahDisplayInfo] {
        try await call(prefix: "displays", timeout: 5.0) { try ComputahNDJSONWire.encodeEnvelope(requestID: $0, method: "displays") }
    }

    public func listApps() async throws -> [ComputahAppInfo] {
        try await call(prefix: "apps", timeout: 5.0) { try ComputahNDJSONWire.encodeEnvelope(requestID: $0, method: "apps") }
    }

    public func listWindows(pid: UInt32? = nil, appID: String? = nil, leaseID: String? = nil) async throws -> [ComputahWindowInfo] {
        try await call(prefix: "windows", timeout: 5.0) {
            try ComputahNDJSONWire.encodeWindowsEnvelope(requestID: $0, pid: pid, appID: appID, leaseID: leaseID)
        }
    }

    public func startLease(_ request: ComputahStartRequest) async throws -> ComputahStartResponse {
        try await call(prefix: "start") { try ComputahNDJSONWire.encodeStartEnvelope(requestID: $0, request: request) }
    }

    public func observe(_ request: ComputahObserveRequest) async throws -> ComputahObserveResponse {
        try await call(prefix: "obs") { try ComputahNDJSONWire.encodeObserveEnvelope(requestID: $0, request: request) }
    }

    public func foreground(leaseID: String, windowID: UInt64? = nil, reason: String, maxDurationMS: UInt64 = 5_000) async throws -> ComputahForegroundResponse {
        try await call(prefix: "fg", timeout: 5.0) {
            try ComputahNDJSONWire.encodeForegroundEnvelope(requestID: $0, leaseID: leaseID, windowID: windowID, reason: reason, maxDurationMS: maxDurationMS)
        }
    }

    public func endForeground(leaseID: String, foregroundID: String? = nil, reason: String? = nil) async throws -> ComputahEndForegroundResponse {
        try await call(prefix: "endfg", timeout: 5.0) {
            try ComputahNDJSONWire.encodeEndForegroundEnvelope(requestID: $0, leaseID: leaseID, foregroundID: foregroundID, reason: reason)
        }
    }

    public func stopLease(leaseID: String, reason: String? = nil, userInitiated: Bool = true) async throws -> ComputahStopResponse {
        try await call(prefix: "stop", timeout: 5.0) {
            try ComputahNDJSONWire.encodeStopEnvelope(requestID: $0, leaseID: leaseID, reason: reason ?? "stopped", userInitiated: userInitiated)
        }
    }

    public func actRaw(proposal: ValidatedActionProposal, deliveryMode: ComputahDeliveryMode = .background) async throws -> ComputahDriverActionReceipt {
        try await call(prefix: "act") {
            try ComputahNDJSONWire.encodeActEnvelope(requestID: $0, proposal: proposal, deliveryMode: deliveryMode)
        }
    }

    public func shutdown() async {
        lock.withLock { closingOnPurpose = true }
        guard lock.withLock({ started }) else { return }
        let reqID = nextRequestID(prefix: "shutdown")
        if let wire = try? ComputahNDJSONWire.encodeEnvelope(requestID: reqID, method: "shutdown") {
            _ = try? await sendRawRequest(requestID: reqID, wireData: wire, timeoutSeconds: 2.0)
        }
        terminate()
    }

    // MARK: - ComputahDriverBridge

    public func health() async -> ComputahHealthSummary {
        guard transport.isAvailable else {
            return ComputahHealthSummary(ok: false, protocolVersion: 1, backend: "computah-process", detail: "Driver binary not found at \(transport.description)")
        }
        do {
            let report = try await healthReport()
            let detail = "PID \(report.pid) · AX=\(report.permissions.accessibilityTrusted ? "ok" : "missing") · Screen=\(report.permissions.screenRecordingTrusted ? "ok" : "missing") · Leases=\(report.activeLeases)"
            return ComputahHealthSummary(ok: report.ok, protocolVersion: report.protocolVersion, backend: "computah-process", detail: detail, permissions: report.permissions)
        } catch {
            return ComputahHealthSummary(ok: false, protocolVersion: 1, backend: "computah-process", detail: error.localizedDescription)
        }
    }

    public func execute(
        proposal: ValidatedActionProposal,
        liveObservation: Observation,
        coordinator: LiveSessionCoordinator
    ) async -> ComputahActionReceipt {
        let startNS = LiveClock.monotonicNanoseconds()
        func refused(_ code: String, _ message: String) -> ComputahActionReceipt {
            .refused(proposal, method: "act", since: startNS, code: code, message: message)
        }

        guard proposal.sourceObservation.snapshotID == liveObservation.snapshotID else {
            return refused("stale_snapshot", "Refused before dispatch: snapshot \(proposal.sourceObservation.snapshotID) superseded by \(liveObservation.snapshotID).")
        }
        guard proposal.sourceObservation.matchesLiveTarget(liveObservation),
              liveObservation.epoch == coordinator.stateEpoch
        else {
            return refused("stale_input_context", "Refused before dispatch: live target or session epoch changed.")
        }

        let startEpoch = coordinator.stateEpoch
        guard !Task.isCancelled else { return refused("cancelled", "Cancelled before dispatch.") }
        coordinator.markActionDispatched(proposal.commandID, kind: proposal.kind, plannedText: proposal.payload.text)

        do {
            // When typing at a point with no matching AX editable element, click that point first through computah.
            if proposal.kind == .text,
               ComputahNDJSONWire.resolveElementTarget(proposal: proposal) == nil,
               let ptCG = proposal.targetPointCG {
                guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                    return refused("cancelled", "Cancelled before focus click.")
                }
                let focusClick = ValidatedActionProposal(
                    commandID: "\(proposal.commandID)-focus",
                    toolCallID: "\(proposal.toolCallID)-focus",
                    kind: .click,
                    sourceObservation: proposal.sourceObservation,
                    validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                    payload: CommandPayload(points: proposal.payload.points, normalizedCoordinates: proposal.payload.normalizedCoordinates),
                    targetPointCG: ptCG,
                    approvedByReview: proposal.approvedByReview
                )
                let clickReceipt = try await dispatchWithForegroundFallback(focusClick, startEpoch: startEpoch, coordinator: coordinator)
                // Only a refusal stops typing; an unverified click still landed.
                if case .refused = clickReceipt.effect {
                    return mapReceipt(clickReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator)
                }
            }

            guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                return refused("cancelled", "Cancelled before dispatch.")
            }
            // A run of keys ("left,down,left") plays back to back; the first refusal stops it.
            let chords = proposal.kind == .hotkey ? Self.keyRun(proposal.payload.hotkeyChord) : []
            if chords.count > 1 {
                var last: ComputahDriverActionReceipt?
                for (i, chord) in chords.enumerated() {
                    guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else { return refused("cancelled", "Cancelled after \(i) of \(chords.count) keys.") }
                    var payload = proposal.payload
                    payload.hotkeyChord = chord
                    let step = ValidatedActionProposal(
                        commandID: "\(proposal.commandID)-k\(i)", toolCallID: "\(proposal.toolCallID)-k\(i)", kind: .hotkey,
                        sourceObservation: proposal.sourceObservation, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                        payload: payload, targetPointCG: nil, approvedByReview: proposal.approvedByReview, stayInBackground: proposal.stayInBackground)
                    let receipt = try await dispatchWithForegroundFallback(step, startEpoch: startEpoch, coordinator: coordinator)
                    last = receipt
                    if isRefused(receipt) { break }
                    try? await Task.sleep(nanoseconds: Self.keyRunGapNS)
                }
                return mapReceipt(last!, proposal: proposal, startNS: startNS, coordinator: coordinator)
            }
            let driverReceipt = try await dispatchWithForegroundFallback(proposal, startEpoch: startEpoch, coordinator: coordinator)
            // type with submit: return goes to the same window once the text is in.
            if proposal.kind == .text, proposal.payload.submitAfterTyping, !isRefused(driverReceipt) {
                guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else { return refused("cancelled", "Cancelled before return.") }
                let submit = ValidatedActionProposal(
                    commandID: "\(proposal.commandID)-submit", toolCallID: "\(proposal.toolCallID)-submit", kind: .hotkey,
                    sourceObservation: proposal.sourceObservation, validatedAtMonotonicNS: proposal.validatedAtMonotonicNS,
                    payload: CommandPayload(hotkeyChord: "return"), targetPointCG: nil,
                    approvedByReview: proposal.approvedByReview, stayInBackground: proposal.stayInBackground)
                let keyReceipt = try await dispatchWithForegroundFallback(submit, startEpoch: startEpoch, coordinator: coordinator)
                if isRefused(keyReceipt) { return mapReceipt(keyReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator) }
            }
            return mapReceipt(driverReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator)
        } catch let ComputahClientError.driverError(err) {
            return refused(err.refusal ?? err.code, err.message)
        } catch {
            return refused("transport_error", error.localizedDescription)
        }
    }

    /// Pause between keys in a run, so apps (and games) register each one.
    static let keyRunGapNS: UInt64 = 40_000_000
    static let keyRunCap = 30

    /// The keys of a comma-separated run, at most `keyRunCap`. A single chord (including one with a comma key) stays whole.
    static func keyRun(_ raw: String?) -> [String] {
        guard let raw, raw.contains(",") else { return raw.map { [$0] } ?? [] }
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count > 1, !raw.hasSuffix("+,"), !raw.hasSuffix("+ ,") else { return [raw] }
        return Array(parts.prefix(keyRunCap))
    }

    private func isRefused(_ receipt: ComputahDriverActionReceipt) -> Bool {
        if case .refused = receipt.effect { return true }
        return false
    }

    /// With `foregroundPerAction`, holds the foreground lock for this action only. Otherwise acts in the
    /// background and, on `background_unavailable`, escalates briefly to foreground and releases right after.
    private func dispatchWithForegroundFallback(
        _ proposal: ValidatedActionProposal,
        startEpoch: UInt64,
        coordinator: LiveSessionCoordinator
    ) async throws -> ComputahDriverActionReceipt {
        if proposal.stayInBackground {
            return try await actRaw(proposal: proposal, deliveryMode: .background)
        }
        let systemChord = proposal.kind == .hotkey && LiveCompanionController.isSystemChord(proposal.payload.hotkeyChord)
        if foregroundPerAction, systemChord || proposal.payload.activateTarget,
           let leaseID = proposal.sourceObservation.leaseID,
           // Keystrokes go to whatever has focus now, so don't demand a specific window take focus.
           let fg = try? await foreground(leaseID: leaseID,
                                          windowID: [.text, .hotkey].contains(proposal.kind) ? nil : proposal.sourceObservation.windowID,
                                          reason: "computah_live_action", maxDurationMS: 4_000) {
            lock.withLock { _holdingForeground = true }
            defer {
                Task {
                    _ = try? await self.endForeground(leaseID: leaseID, foregroundID: fg.foregroundID, reason: "action_complete")
                    self.lock.withLock { self._holdingForeground = false }
                }
            }
            guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else { throw CancellationError() }
            return try await actRaw(proposal: proposal, deliveryMode: .foreground)
        }
        let initial = try await actRaw(proposal: proposal, deliveryMode: .background)
        guard case .refused(let code, _) = initial.effect,
              code == "background_unavailable",
              !Task.isCancelled,
              coordinator.stateEpoch == startEpoch,
              let leaseID = proposal.sourceObservation.leaseID
        else { return initial }

        let fg: ComputahForegroundResponse
        do {
            fg = try await foreground(
                leaseID: leaseID,
                windowID: proposal.sourceObservation.windowID,
                reason: "background_unavailable fallback for \(proposal.kind.rawValue)",
                maxDurationMS: 5_000
            )
        } catch {
            return initial
        }

        let fgReceipt: ComputahDriverActionReceipt
        do {
            fgReceipt = try await actRaw(proposal: proposal, deliveryMode: .foreground)
        } catch {
            _ = try? await endForeground(leaseID: leaseID, foregroundID: fg.foregroundID, reason: "action_error")
            throw error
        }
        _ = try? await endForeground(leaseID: leaseID, foregroundID: fg.foregroundID, reason: "action_complete")
        return fgReceipt
    }

    private func mapReceipt(
        _ driverReceipt: ComputahDriverActionReceipt,
        proposal: ValidatedActionProposal,
        startNS: UInt64,
        coordinator: LiveSessionCoordinator
    ) -> ComputahActionReceipt {
        let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
        // Only a refusal is a failure. Delivered input whose read-back was uncertain (web fields update
        // late) still landed; the agent checks the fresh screenshot instead of retyping.
        let ok: Bool
        if case .refused = driverReceipt.effect { ok = false } else { ok = true }
        if ok {
            coordinator.markActionCompleted(
                proposal.commandID, kind: proposal.kind, executionMS: elapsed, sourceObservation: proposal.sourceObservation
            )
        }
        let messageParts = [driverReceipt.effect.detailMessage, driverReceipt.summary].compactMap { $0 }.filter { !$0.isEmpty }
        return ComputahActionReceipt(
            ok: ok,
            commandID: proposal.commandID,
            toolCallID: proposal.toolCallID,
            method: "act",
            elapsedMS: elapsed,
            refusalCode: driverReceipt.effect.refusalCode,
            message: messageParts.isEmpty ? nil : messageParts.joined(separator: "; "),
            typedTextCommitted: (ok && proposal.kind == .text) ? proposal.payload.text : nil,
            effectKind: driverReceipt.effect.effectName,
            nonReplayableID: driverReceipt.nonReplayableID
        )
    }

    public func emergencyStop(leaseID: String?, reason: String) async {
        guard let leaseID, !leaseID.isEmpty else { return }
        _ = try? await stopLease(leaseID: leaseID, reason: reason, userInitiated: true)
    }

    public func terminate() {
        lock.withLock { closingOnPurpose = true }
        transport.terminate()
        handleTransportClosed("terminated by client")
    }
}

// MARK: - Controlled Fixture Computah Driver (In-Process Practice & Qualification)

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

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

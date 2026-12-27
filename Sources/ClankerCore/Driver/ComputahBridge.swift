import AppKit
import CoreGraphics
import Foundation

// MARK: - Process Client

public final class ComputahProcessClient: ComputahDriverBridge, @unchecked Sendable {
    private let lock = NSLock()
    private let startLock = NSLock()
    public let transport: ComputahNDJSONTransport
    public let binaryURL: URL?

    private var started = false
    private var transportGeneration: UInt64 = 0
    private var requestCounter: UInt64 = 1
    private struct PendingRequest {
        let continuation: CheckedContinuation<ComputahServerMessage, Error>
        let timeoutWork: DispatchWorkItem?
    }
    private var pending: [String: PendingRequest] = [:]
    private let writes = DispatchQueue(label: "clanker.driver.writes", qos: .userInitiated)
    private var _onAsyncEvent: (@Sendable (ComputahAsyncEvent) -> Void)?
    public var onAsyncEvent: (@Sendable (ComputahAsyncEvent) -> Void)? {
        get { lock.withLock { _onAsyncEvent } }
        set { lock.withLock { _onAsyncEvent = newValue } }
    }
    private var _defaultTimeoutSeconds: Double = 15.0
    public var defaultTimeoutSeconds: Double {
        get { lock.withLock { _defaultTimeoutSeconds } }
        set { lock.withLock { _defaultTimeoutSeconds = newValue } }
    }
    /// Take the driver's foreground lock only for the instant of each action, then release it.
    /// The lock blocks all human input except Escape, so it must never be held between actions.
    public var foregroundPerAction: Bool {
        get { lock.withLock { _foregroundPerAction } }
        set { lock.withLock { _foregroundPerAction = newValue } }
    }
    private var _foregroundPerAction = false
    /// True while this client holds the driver's foreground lock for an action.
    public var holdingForeground: Bool { lock.withLock { !_foregroundHolders.isEmpty } }
    private var _foregroundHolders: Set<UUID> = []

    private struct WindowListCacheKey: Hashable, Sendable {
        let pid: UInt32?
        let appID: String?
        let leaseID: String?
    }

    private struct CachedWindowListEntry: Sendable {
        let windows: [ComputahWindowInfo]
        let capturedNS: UInt64
        let generation: UInt64
        let stateFingerprint: UInt64
    }

    /// Safety TTL for `listWindows` caching; invalidated immediately on WindowServer state changes,
    /// workspace/display events, or driver mutations. `0` disables caching.
    public var windowListCacheTTLSeconds: Double {
        get { lock.withLock { _windowListCacheTTLSeconds } }
        set { lock.withLock { _windowListCacheTTLSeconds = max(0, newValue) } }
    }
    private var _windowListCacheTTLSeconds: Double
    private let windowListStateProvider: (@Sendable () -> UInt64?)?
    private let workspaceCenter: NotificationCenter?
    private var workspaceObserverTokens: [NSObjectProtocol] = []
    private var displayReconfigToken: UInt64?
    private var windowListCache: [WindowListCacheKey: CachedWindowListEntry] = [:]
    private var windowListCacheGeneration: UInt64 = 1

    private init(
        binaryURL: URL?,
        transport: ComputahNDJSONTransport,
        windowListCacheTTLSeconds: Double,
        windowListStateProvider: (@Sendable () -> UInt64?)?,
        workspaceNotificationCenter: NotificationCenter?,
        observeDisplayReconfig: Bool
    ) {
        self.binaryURL = binaryURL
        self.transport = transport
        self._windowListCacheTTLSeconds = max(0, windowListCacheTTLSeconds)
        self.windowListStateProvider = windowListStateProvider
        self.workspaceCenter = workspaceNotificationCenter
        registerWindowListInvalidators(observeDisplayReconfig: observeDisplayReconfig)
    }

    public convenience init(binaryURL: URL) {
        self.init(
            binaryURL: binaryURL,
            windowListCacheTTLSeconds: 0.5,
            windowListStateProvider: { WindowServerStateFingerprint.liveFingerprint() },
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter,
            observeDisplayReconfig: true
        )
    }

    public convenience init(
        binaryURL: URL,
        windowListCacheTTLSeconds: Double,
        windowListStateProvider: (@Sendable () -> UInt64?)? = { WindowServerStateFingerprint.liveFingerprint() },
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        observeDisplayReconfig: Bool = true
    ) {
        self.init(
            binaryURL: binaryURL,
            transport: ComputahStdioProcessTransport(binaryURL: binaryURL),
            windowListCacheTTLSeconds: windowListCacheTTLSeconds,
            windowListStateProvider: windowListStateProvider,
            workspaceNotificationCenter: workspaceNotificationCenter,
            observeDisplayReconfig: observeDisplayReconfig
        )
    }

    public convenience init(transport: ComputahNDJSONTransport) {
        self.init(
            transport: transport,
            windowListCacheTTLSeconds: 0.0,
            windowListStateProvider: nil,
            workspaceNotificationCenter: nil,
            observeDisplayReconfig: false
        )
    }

    public convenience init(
        transport: ComputahNDJSONTransport,
        windowListCacheTTLSeconds: Double,
        windowListStateProvider: (@Sendable () -> UInt64?)? = nil,
        workspaceNotificationCenter: NotificationCenter? = nil,
        observeDisplayReconfig: Bool = false
    ) {
        self.init(
            binaryURL: nil,
            transport: transport,
            windowListCacheTTLSeconds: windowListCacheTTLSeconds,
            windowListStateProvider: windowListStateProvider,
            workspaceNotificationCenter: workspaceNotificationCenter,
            observeDisplayReconfig: observeDisplayReconfig
        )
    }

    deinit {
        if let center = workspaceCenter {
            for token in workspaceObserverTokens {
                center.removeObserver(token)
            }
        }
        if let id = displayReconfigToken {
            DisplayReconfigRegistry.shared.remove(id)
        }
        terminate()
    }

    private func registerWindowListInvalidators(observeDisplayReconfig: Bool) {
        if let center = workspaceCenter {
            let names: [NSNotification.Name] = [
                NSWorkspace.didActivateApplicationNotification,
                NSWorkspace.didDeactivateApplicationNotification,
                NSWorkspace.didLaunchApplicationNotification,
                NSWorkspace.didTerminateApplicationNotification,
                NSWorkspace.didHideApplicationNotification,
                NSWorkspace.didUnhideApplicationNotification,
                NSWorkspace.activeSpaceDidChangeNotification
            ]
            workspaceObserverTokens = names.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.invalidateWindowListCache()
                }
            }
        }
        if observeDisplayReconfig {
            displayReconfigToken = DisplayReconfigRegistry.shared.add { [weak self] in
                self?.invalidateWindowListCache()
            }
        }
    }

    /// Drops all cached `listWindows` entries immediately and bumps the cache generation so any
    /// in-flight RPC cannot populate stale entries.
    public func invalidateWindowListCache() {
        lock.withLock {
            windowListCacheGeneration &+= 1
            windowListCache.removeAll(keepingCapacity: true)
        }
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
            Bundle.main.resourceURL?.appendingPathComponent("computah")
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
        if lock.withLock({ started }) { return }
        startLock.lock()
        defer { startLock.unlock() }
        let startGen: UInt64 = try lock.withLock {
            if closingOnPurpose {
                throw ComputahClientError.transportClosed("terminated by client")
            }
            if started { return 0 }
            transportGeneration &+= 1
            return transportGeneration
        }
        guard startGen != 0 else { return }
        try transport.start(
            onLine: { [weak self] in self?.handleIncomingLine($0) },
            onClosed: { [weak self] in self?.handleTransportClosed($0) }
        )
        let aborted = lock.withLock { () -> Bool in
            if closingOnPurpose || transportGeneration != startGen { return true }
            started = true
            return false
        }
        if aborted {
            transport.terminate()
            throw ComputahClientError.transportClosed("terminated by client")
        }
    }

    private func takePending(_ requestID: String) -> CheckedContinuation<ComputahServerMessage, Error>? {
        let entry = lock.withLock { pending.removeValue(forKey: requestID) }
        entry?.timeoutWork?.cancel()
        return entry?.continuation
    }

    private func failAllPending(with error: Error, resetStarted: Bool = false) {
        let entries = lock.withLock { () -> [PendingRequest] in
            if resetStarted {
                started = false
                transportGeneration &+= 1
            }
            let list = Array(pending.values)
            pending.removeAll()
            return list
        }
        for entry in entries {
            entry.timeoutWork?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func handleIncomingLine(_ lineData: Data) {
        do {
            let msg = try ComputahNDJSONWire.decodeServerMessage(lineData: lineData)
            switch msg {
            case .result(let requestID, _, _, _):
                takePending(requestID)?.resume(returning: msg)
            case .event(let ev):
                onAsyncEvent?(ev)
            case .protocolError(let message):
                failAllPending(with: ComputahClientError.protocolError(message))
            }
        } catch {
            failAllPending(with: error)
        }
    }

    /// The driver process exited on its own (a crash); not called after `shutdown()` or `terminate()`.
    private var _onUnexpectedExit: (@Sendable (String) -> Void)?
    public var onUnexpectedExit: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onUnexpectedExit } }
        set { lock.withLock { _onUnexpectedExit = newValue } }
    }
    private var closingOnPurpose = false

    private func handleTransportClosed(_ reason: String) {
        invalidateWindowListCache()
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
        timeoutSeconds: Double? = nil,
        ignoreCancellation: Bool = false,
        startIfNeeded: Bool = true,
        allowWhileClosing: Bool = false
    ) async throws -> (ok: Bool, lineData: Data, error: ComputahProtocolError?) {
        if !ignoreCancellation { try Task.checkCancellation() }
        if startIfNeeded {
            try ensureStarted()
        }
        let timeout = timeoutSeconds ?? defaultTimeoutSeconds
        let msg: ComputahServerMessage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let timeoutWork: DispatchWorkItem? = timeout > 0 ? DispatchWorkItem { [weak self] in
                    self?.takePending(requestID)?.resume(throwing: ComputahClientError.timeout(requestID))
                } : nil
                let earlyError: Error? = lock.withLock {
                    if !started || (closingOnPurpose && !allowWhileClosing) {
                        return ComputahClientError.transportClosed("driver not running")
                    }
                    if !ignoreCancellation && Task.isCancelled { return CancellationError() }
                    pending[requestID] = PendingRequest(continuation: cont, timeoutWork: timeoutWork)
                    return nil
                }
                if let earlyError {
                    cont.resume(throwing: earlyError)
                    return
                }
                if let timeoutWork {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
                }
                // A driver that has stopped reading blocks whoever writes to it, and the request would outlive its timeout.
                writes.async { [weak self] in
                    guard let self else { return }
                    guard self.lock.withLock({ self.pending[requestID] != nil }) else { return }
                    do {
                        try self.transport.writeLine(wireData)
                    } catch {
                        self.takePending(requestID)?.resume(throwing: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            guard !ignoreCancellation else { return }
            self?.takePending(requestID)?.resume(throwing: CancellationError())
        }
        switch msg {
        case .result(_, let ok, let lineData, let error):
            return (ok, lineData, error)
        case .protocolError(let message):
            throw ComputahClientError.protocolError(message)
        case .event:
            throw ComputahClientError.invalidResponse("Unexpected event matched to request \(requestID)")
        }
    }

    private func call<T: Decodable>(
        prefix: String,
        timeout: Double? = nil,
        ignoreCancellation: Bool = false,
        startIfNeeded: Bool = true,
        encode: (String) throws -> Data
    ) async throws -> T {
        let reqID = nextRequestID(prefix: prefix)
        let resp = try await sendRawRequest(
            requestID: reqID,
            wireData: try encode(reqID),
            timeoutSeconds: timeout,
            ignoreCancellation: ignoreCancellation,
            startIfNeeded: startIfNeeded
        )
        if !resp.ok {
            throw ComputahClientError.driverError(
                resp.error ?? ComputahProtocolError(code: "driver_error", message: "computah returned ok=false")
            )
        }
        return try ComputahNDJSONWire.decodeResult(T.self, from: resp.lineData)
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

    public func listWindows(
        pid: UInt32? = nil,
        appID: String? = nil,
        leaseID: String? = nil,
        bypassCache: Bool = false
    ) async throws -> [ComputahWindowInfo] {
        let ttlSec = lock.withLock { _windowListCacheTTLSeconds }
        let canCache = !bypassCache && ttlSec > 0 && windowListStateProvider != nil
        let key = WindowListCacheKey(pid: pid, appID: appID, leaseID: leaseID)
        let fpBefore: UInt64? = canCache ? windowListStateProvider?() : nil
        let genBefore: UInt64 = lock.withLock { windowListCacheGeneration }

        if canCache, let fpBefore {
            let nowNS = LiveClock.monotonicNanoseconds()
            let ttlNS = UInt64(ttlSec * 1_000_000_000.0)
            let hit: [ComputahWindowInfo]? = lock.withLock {
                if let entry = windowListCache[key],
                   entry.generation == windowListCacheGeneration,
                   entry.stateFingerprint == fpBefore,
                   nowNS >= entry.capturedNS,
                   nowNS - entry.capturedNS <= ttlNS {
                    return entry.windows
                }
                return nil
            }
            if let hit { return hit }
        }

        let windows: [ComputahWindowInfo] = try await call(prefix: "windows", timeout: 5.0) {
            try ComputahNDJSONWire.encodeWindowsEnvelope(requestID: $0, pid: pid, appID: appID, leaseID: leaseID)
        }

        // Only store into cache if neither the OS/driver generation nor the WindowServer state
        // fingerprint changed while the RPC was in flight (prevents caching torn/stale snapshots).
        if canCache, let fpBefore, let fpAfter = windowListStateProvider?(), fpAfter == fpBefore {
            let capturedNS = LiveClock.monotonicNanoseconds()
            lock.withLock {
                if windowListCacheGeneration == genBefore {
                    windowListCache[key] = CachedWindowListEntry(
                        windows: windows,
                        capturedNS: capturedNS,
                        generation: genBefore,
                        stateFingerprint: fpBefore
                    )
                }
            }
        }
        return windows
    }

    public func startLease(_ request: ComputahStartRequest) async throws -> ComputahStartResponse {
        defer { invalidateWindowListCache() }
        return try await call(prefix: "start") { try ComputahNDJSONWire.encodeStartEnvelope(requestID: $0, request: request) }
    }

    public func observe(_ request: ComputahObserveRequest) async throws -> ComputahObserveResponse {
        try await call(prefix: "obs") { try ComputahNDJSONWire.encodeObserveEnvelope(requestID: $0, request: request) }
    }

    public func foreground(leaseID: String, windowID: UInt64? = nil, reason: String, maxDurationMS: UInt64 = 5_000) async throws -> ComputahForegroundResponse {
        defer { invalidateWindowListCache() }
        return try await call(prefix: "fg", timeout: 5.0) {
            try ComputahNDJSONWire.encodeForegroundEnvelope(requestID: $0, leaseID: leaseID, windowID: windowID, reason: reason, maxDurationMS: maxDurationMS)
        }
    }

    public func endForeground(leaseID: String, foregroundID: String? = nil, reason: String? = nil) async throws -> ComputahEndForegroundResponse {
        defer { invalidateWindowListCache() }
        return try await call(prefix: "endfg", timeout: 5.0, ignoreCancellation: true, startIfNeeded: false) {
            try ComputahNDJSONWire.encodeEndForegroundEnvelope(requestID: $0, leaseID: leaseID, foregroundID: foregroundID, reason: reason)
        }
    }

    public func stopLease(leaseID: String, reason: String? = nil, userInitiated: Bool = true) async throws -> ComputahStopResponse {
        defer { invalidateWindowListCache() }
        return try await call(prefix: "stop", timeout: 5.0, ignoreCancellation: true, startIfNeeded: false) {
            try ComputahNDJSONWire.encodeStopEnvelope(requestID: $0, leaseID: leaseID, reason: reason ?? "stopped", userInitiated: userInitiated)
        }
    }

    public func actRaw(proposal: ValidatedActionProposal, deliveryMode: ComputahDeliveryMode = .background) async throws -> ComputahDriverActionReceipt {
        defer { invalidateWindowListCache() }
        return try await call(prefix: "act") {
            try ComputahNDJSONWire.encodeActEnvelope(requestID: $0, proposal: proposal, deliveryMode: deliveryMode)
        }
    }

    public func shutdown() async {
        lock.withLock { closingOnPurpose = true }
        guard lock.withLock({ started }) else { return }
        let reqID = nextRequestID(prefix: "shutdown")
        if let wire = try? ComputahNDJSONWire.encodeEnvelope(requestID: reqID, method: "shutdown") {
            _ = try? await sendRawRequest(requestID: reqID, wireData: wire, timeoutSeconds: 2.0, ignoreCancellation: true, startIfNeeded: false, allowWhileClosing: true)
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
        coordinator.markActionDispatched(proposal.commandID, kind: proposal.kind)
        var deliveredSubsteps = 0
        var committedText: String?

        func stopReceipt(
            _ driverReceipt: ComputahDriverActionReceipt,
            partialDelivery: Bool,
            interruptedMessage: String,
            extraNote: String? = nil
        ) -> ComputahActionReceipt {
            if isRefused(driverReceipt) {
                return mapReceipt(driverReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator,
                                  partialDelivery: partialDelivery, extraNote: extraNote)
            }
            let detail = [driverReceipt.effect.detailMessage ?? interruptedMessage, extraNote]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
            return ComputahActionReceipt.refused(
                proposal, method: "act", since: startNS, code: "delivery_uncertain",
                message: detail, partialDelivery: true
            )
        }

        func substep(suffix: String, kind: CommandKind, payload: CommandPayload, targetPointCG: CGPoint? = nil) -> ValidatedActionProposal {
            ValidatedActionProposal(
                commandID: "\(proposal.commandID)-\(suffix)", toolCallID: "\(proposal.toolCallID)-\(suffix)", kind: kind,
                sourceObservation: proposal.sourceObservation, payload: payload, targetPointCG: targetPointCG,
                approvedByReview: proposal.approvedByReview, stayInBackground: proposal.stayInBackground
            )
        }

        do {
            // Typing at a point clicks it first. A field named in a window on another desktop is given the focus instead.
            if proposal.kind == .text,
               ComputahNDJSONWire.resolveElementTarget(proposal: proposal) == nil,
               let ptCG = proposal.targetPointCG {
                guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                    return refused("cancelled", "Cancelled before focus click.")
                }
                let focusClick = substep(
                    suffix: "focus", kind: .click,
                    payload: CommandPayload(points: proposal.payload.points, normalizedCoordinates: proposal.payload.normalizedCoordinates),
                    targetPointCG: ptCG
                )
                let clickReceipt = try await dispatchWithForegroundFallback(focusClick, startEpoch: startEpoch, coordinator: coordinator)
                if stopsChain(clickReceipt) {
                    return stopReceipt(clickReceipt, partialDelivery: false, interruptedMessage: "Focus click delivery was interrupted; refusing to continue typing.")
                }
                deliveredSubsteps += 1
                if proposal.payload.replacesField {
                    guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                        return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "cancelled", message: "Cancelled before typing.", partialDelivery: true)
                    }
                    let selected = try await dispatchWithForegroundFallback(
                        substep(suffix: "all", kind: .hotkey, payload: CommandPayload(hotkeyChord: "cmd+a")),
                        startEpoch: startEpoch, coordinator: coordinator
                    )
                    if stopsChain(selected) {
                        return stopReceipt(selected, partialDelivery: true, interruptedMessage: "Select-all delivery was interrupted; refusing to continue typing.")
                    }
                    deliveredSubsteps += 1
                }
            }

            guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "cancelled",
                                                     message: "Cancelled before dispatch.", partialDelivery: deliveredSubsteps > 0)
            }
            // A run of keys ("left,down,left") plays back to back; the first refusal stops it.
            let chords = proposal.kind == .hotkey ? Self.keyRun(proposal.payload.hotkeyChord) : []
            if chords.count > 1 {
                var last: ComputahDriverActionReceipt?
                for (i, chord) in chords.enumerated() {
                    guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                        return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "cancelled",
                                                             message: "Cancelled after \(i) of \(chords.count) keys.", partialDelivery: i > 0)
                    }
                    var payload = proposal.payload
                    payload.hotkeyChord = chord
                    let receipt = try await dispatchWithForegroundFallback(
                        substep(suffix: "k\(i)", kind: .hotkey, payload: payload),
                        startEpoch: startEpoch, coordinator: coordinator
                    )
                    last = receipt
                    if stopsChain(receipt) {
                        let note = i > 0
                            ? "Already pressed: \(chords[..<i].joined(separator: ",")). Left: \(chords[i...].joined(separator: ",")). Don't press the first ones again."
                            : nil
                        return stopReceipt(receipt, partialDelivery: i > 0, interruptedMessage: "Key delivery was interrupted; stopping key run.", extraNote: note)
                    }
                    deliveredSubsteps += 1
                    if i + 1 < chords.count {
                        try? await Task.sleep(nanoseconds: keyRunGapNS)
                    }
                }
                return mapReceipt(last!, proposal: proposal, startNS: startNS, coordinator: coordinator)
            }
            let driverReceipt = try await dispatchWithForegroundFallback(proposal, startEpoch: startEpoch, coordinator: coordinator)
            let submits = proposal.kind == .text && proposal.payload.submitAfterTyping
            let done = mapReceipt(driverReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator,
                                  markCompleted: !submits, withheldReturn: submits, partialDelivery: deliveredSubsteps > 0)
            // type with submit: return goes to the same window once the text is in, and never after half of it.
            if submits, done.ok, !done.readBackDiffers {
                deliveredSubsteps += 1
                committedText = done.typedTextCommitted
                guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else {
                    return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "cancelled",
                                                         message: "Text was already typed; cancelled before Return.",
                                                         partialDelivery: true, typedTextCommitted: done.typedTextCommitted)
                }
                let submit = substep(suffix: "submit", kind: .hotkey, payload: CommandPayload(hotkeyChord: "return"))
                let keyReceipt = try await dispatchWithForegroundFallback(submit, startEpoch: startEpoch, coordinator: coordinator)
                if isRefused(keyReceipt) {
                    return mapReceipt(keyReceipt, proposal: proposal, startNS: startNS, coordinator: coordinator,
                                      markCompleted: false, partialDelivery: true, committedText: done.typedTextCommitted,
                                      extraNote: "Text was already typed; Return was not pressed.")
                }
                coordinator.markActionCompleted(proposal.commandID)
                if stopsChain(keyReceipt) || keyReceipt.effect.effectName == "suspected_noop" {
                    let returnUncertain = if case .unverifiable(_, true) = keyReceipt.effect { true } else { false }
                    let parts = [done.message, keyReceipt.effect.detailMessage, "Text was already typed; Return delivery could not be verified."]
                        .compactMap { $0 }.filter { !$0.isEmpty }
                    return ComputahActionReceipt(
                        ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID, method: "act",
                        elapsedMS: LiveClock.elapsedMilliseconds(since: startNS),
                        message: parts.joined(separator: "; "),
                        typedTextCommitted: done.typedTextCommitted,
                        effectKind: keyReceipt.effect.effectName,
                        coveringWindowID: keyReceipt.effect.coveringWindowID,
                        partialDelivery: false,
                        deliveryUncertain: returnUncertain
                    )
                }
            } else if submits, done.ok {
                coordinator.markActionCompleted(proposal.commandID)
            }
            return done
        } catch let ComputahClientError.driverError(err) {
            return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: err.refusal ?? err.code,
                                                 message: err.message, partialDelivery: deliveredSubsteps > 0,
                                                 typedTextCommitted: committedText)
        } catch is CancellationError {
            return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "cancelled",
                                                 message: "Cancelled during dispatch.", partialDelivery: deliveredSubsteps > 0,
                                                 typedTextCommitted: committedText)
        } catch {
            return ComputahActionReceipt.refused(proposal, method: "act", since: startNS, code: "transport_error",
                                                 message: error.localizedDescription, partialDelivery: deliveredSubsteps > 0,
                                                 typedTextCommitted: committedText)
        }
    }

    /// Pause between keys in a run, so apps (and games) register each one.
    static let keyRunGapNS: UInt64 = 40_000_000
    var keyRunGapNS = ComputahProcessClient.keyRunGapNS
    var foregroundRetryWindowMS: Int = 1_200
    var foregroundRetryPollMS: Int = 100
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

    private func stopsChain(_ receipt: ComputahDriverActionReceipt) -> Bool {
        switch receipt.effect {
        case .refused, .partial, .unverifiable(_, true): true
        case .confirmed, .unverifiable(_, false), .suspectedNoop: false
        }
    }

    /// With `foregroundPerAction`, holds the foreground lock for this action only. Otherwise acts in the
    /// background and, where the driver says that can't work, comes to the front for a moment and lets go right after.
    private func dispatchWithForegroundFallback(
        _ proposal: ValidatedActionProposal,
        startEpoch: UInt64,
        coordinator: LiveSessionCoordinator
    ) async throws -> ComputahDriverActionReceipt {
        if proposal.stayInBackground {
            return try await actRaw(proposal: proposal, deliveryMode: .background)
        }
        let systemChord = proposal.kind == .hotkey && LiveCompanionController.isSystemChord(proposal.payload.hotkeyChord)
        if foregroundPerAction, systemChord || proposal.payload.activateTarget || proposal.payload.onFullScreenBar,
           let leaseID = proposal.sourceObservation.leaseID,
           // Keystrokes go to whatever has focus now, so don't demand a specific window take focus.
           let fg = try await acquireForegroundWithRetry(
               leaseID: leaseID,
               windowID: [.text, .hotkey].contains(proposal.kind) || proposal.payload.onFullScreenBar ? nil : proposal.sourceObservation.windowID,
               reason: "computah_live_action",
               maxDurationMS: 4_000,
               startEpoch: startEpoch,
               coordinator: coordinator
           ) {
            return try await runInForeground(leaseID: leaseID, foregroundID: fg.foregroundID, startEpoch: startEpoch, coordinator: coordinator, proposal: proposal)
        }
        guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else { throw CancellationError() }
        let initial = try await actRaw(proposal: proposal, deliveryMode: .background)
        guard case .refused(let code, let reason, _) = initial.effect,
              // The driver leaves the clipboard alone from the background. Copy and paste, by key or by menu, work in front.
              code == "background_unavailable" || code == "blocked_key_chord" && reason.contains("clipboard"),
              !Task.isCancelled,
              coordinator.stateEpoch == startEpoch,
              let leaseID = proposal.sourceObservation.leaseID
        else { return initial }

        guard let fg = try await acquireForegroundWithRetry(
            leaseID: leaseID,
            windowID: proposal.sourceObservation.windowID,
            reason: "\(code) fallback for \(proposal.kind.rawValue)",
            maxDurationMS: 5_000,
            startEpoch: startEpoch,
            coordinator: coordinator
        ) else { return initial }

        return try await runInForeground(leaseID: leaseID, foregroundID: fg.foregroundID, startEpoch: startEpoch, coordinator: coordinator, proposal: proposal)
    }

    private func acquireForegroundWithRetry(
        leaseID: String,
        windowID: UInt64?,
        reason: String,
        maxDurationMS: UInt64,
        startEpoch: UInt64,
        coordinator: LiveSessionCoordinator
    ) async throws -> ComputahForegroundResponse? {
        // The driver takes no front within half a second of a key press, and the yes to this very action may have been one.
        let giveUp = ContinuousClock.now + .milliseconds(foregroundRetryWindowMS)
        while true {
            try Task.checkCancellation()
            guard coordinator.stateEpoch == startEpoch else { throw CancellationError() }
            do {
                return try await foreground(
                    leaseID: leaseID,
                    windowID: windowID,
                    reason: reason,
                    maxDurationMS: maxDurationMS
                )
            } catch let ComputahClientError.driverError(why) where (why.refusal ?? why.code) == "user_active" && ContinuousClock.now < giveUp {
                try await Task.sleep(for: .milliseconds(foregroundRetryPollMS))
                guard coordinator.stateEpoch == startEpoch else { throw CancellationError() }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }
    }

    private func runInForeground(
        leaseID: String,
        foregroundID: String,
        startEpoch: UInt64,
        coordinator: LiveSessionCoordinator,
        proposal: ValidatedActionProposal
    ) async throws -> ComputahDriverActionReceipt {
        let token = UUID()
        lock.withLock { _ = _foregroundHolders.insert(token) }
        func release(_ reason: String) async {
            _ = try? await endForeground(leaseID: leaseID, foregroundID: foregroundID, reason: reason)
            lock.withLock { _ = _foregroundHolders.remove(token) }
        }
        do {
            // Foreground acquisition can outlive Stop, a correction, or a display change.
            guard !Task.isCancelled, coordinator.stateEpoch == startEpoch else { throw CancellationError() }
            let result = try await actRaw(proposal: proposal, deliveryMode: .foreground)
            await release("action_complete")
            return result
        } catch {
            await release("action_error")
            throw error
        }
    }

    private func mapReceipt(
        _ driverReceipt: ComputahDriverActionReceipt,
        proposal: ValidatedActionProposal,
        startNS: UInt64,
        coordinator: LiveSessionCoordinator,
        markCompleted: Bool = true,
        withheldReturn: Bool = false,
        partialDelivery: Bool = false,
        committedText: String? = nil,
        extraNote: String? = nil
    ) -> ComputahActionReceipt {
        let elapsed = LiveClock.elapsedMilliseconds(since: startNS)
        // Only a refusal is a failure. Delivered input whose read-back was uncertain (web fields update
        // late) still landed; the agent checks the fresh screenshot instead of retyping.
        let ok: Bool
        if case .refused = driverReceipt.effect { ok = false } else { ok = true }
        if ok && markCompleted {
            coordinator.markActionCompleted(proposal.commandID)
        }
        let deliveryUncertain = if case .unverifiable(_, true) = driverReceipt.effect { true } else { false }
        let unsure = switch driverReceipt.effect {
        case .partial, .suspectedNoop, .unverifiable(_, true): true
        default: false
        }
        let messageParts = [driverReceipt.effect.detailMessage,
                            withheldReturn && unsure ? "return was not pressed" : nil, extraNote]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let hadPartial = partialDelivery || driverReceipt.nonReplayableID != nil
        return ComputahActionReceipt(
            ok: ok,
            commandID: proposal.commandID,
            toolCallID: proposal.toolCallID,
            method: "act",
            elapsedMS: elapsed,
            refusalCode: driverReceipt.effect.refusalCode,
            message: messageParts.isEmpty ? nil : messageParts.joined(separator: "; "),
            typedTextCommitted: committedText ?? ((ok && !unsure && proposal.kind == .text) ? proposal.payload.text : nil),
            effectKind: driverReceipt.effect.effectName,
            coveringWindowID: driverReceipt.effect.coveringWindowID,
            partialDelivery: !ok && hadPartial,
            deliveryUncertain: deliveryUncertain
        )
    }

    public func emergencyStop(leaseID: String?, reason: String) async {
        guard let leaseID, !leaseID.isEmpty, lock.withLock({ started }) else { return }
        _ = try? await stopLease(leaseID: leaseID, reason: reason, userInitiated: true)
    }

    public func terminate() {
        startLock.lock()
        defer { startLock.unlock() }
        lock.withLock { closingOnPurpose = true }
        transport.terminate()
        handleTransportClosed("terminated by client")
    }
}


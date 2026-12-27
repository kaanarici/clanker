import CoreGraphics
import Foundation
import ScreenCaptureKit

public final class ScreenCapturePipeline: NSObject, @unchecked Sendable {
    // Immutable so no pending capture or cached stream can cross a change of scope.
    let sharedApplicationID: String?
    let excludedApplicationIDs: [String]
    var restricted: Bool { sharedApplicationID != nil || !excludedApplicationIDs.isEmpty }

    public static func exclusion(_ bundle: String, covers id: String) -> Bool {
        id == bundle || id.hasPrefix(bundle + ".")
    }

    func excludes(_ id: String) -> Bool {
        excludedApplicationIDs.contains { Self.exclusion($0, covers: id) }
    }

    // ScreenCaptureKit reports closing windows as on-screen and can return
    // their full-opacity contents even when WindowServer has faded them out.
    private static func visibleWindows() -> Set<CGWindowID> {
        Set(WindowServer.windows(options: .optionOnScreenOnly).compactMap {
            $0.alpha >= 0.95 ? CGWindowID(truncatingIfNeeded: $0.windowID) : nil
        })
    }
    public typealias Screenshot = (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)
    private static let maskColor = CGColor(gray: 0, alpha: 1)
    private let stateLock = NSLock()

    private var isLocked = false
    private var nextFrameID: UInt64 = 1
    private var newestFrame: CapturedFrame?
    private var excludedWindowNumbers: Set<CGWindowID> = []
    private var lockChanged: (@Sendable (Bool) -> Void)?
    private var warmStream: WarmDisplayStream?
    private var warmStreamGeneration: UInt64 = 0
    private var streamIdleTask: Task<Void, Never>?
    private var streamRelaxTask: Task<Void, Never>?
    /// With no captures for this long the warm stream stops, so the processor and the recording indicator rest.
    private static let warmStreamIdleTimeout = Duration.seconds(15)
    /// With no captures for this long it only slows down.
    private static let warmStreamRelaxTimeout = Duration.seconds(3)

    public init(sharedApplicationID: String? = nil, excludedApplicationIDs: [String] = []) {
        self.excludedApplicationIDs = excludedApplicationIDs
        self.sharedApplicationID = sharedApplicationID
        super.init()
        registerScreenLockObservers()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        streamIdleTask?.cancel()
        streamRelaxTask?.cancel()
        warmStream?.stopDetached()
    }

    /// The newest picture; each one replaces the last.
    public var latestFrame: CapturedFrame? {
        get { stateLock.withLock { newestFrame } }
        set { stateLock.withLock { newestFrame = newValue } }
    }

    /// Told whenever the screen is locked or unlocked.
    func onLock(_ changed: @escaping @Sendable (Bool) -> Void) { stateLock.withLock { lockChanged = changed } }

    /// Pure decision policy for whether changing `excludedWindowNumbers` requires tearing down the warm `SCStream`.
    /// When app-level exclusion (`excludingApplications: [ownApp]`) is active, own-process overlay/widget/pill
    /// churn never needs a stream restart unless a window in `keepingOwnWindows` or a foreign process is affected.
    static func shouldInvalidateWarmStream(
        usesAppLevelExclusion: Bool,
        keepingOwnWindows: Set<UInt32>,
        previousExcluded: Set<CGWindowID>,
        newExcluded: Set<CGWindowID>,
        isForeignWindow: (CGWindowID) -> Bool
    ) -> Bool {
        guard previousExcluded != newExcluded else { return false }
        guard usesAppLevelExclusion else { return true }
        let changed = previousExcluded.symmetricDifference(newExcluded)
        for wid in changed {
            if keepingOwnWindows.contains(wid) { return true }
            if isForeignWindow(wid) { return true }
        }
        return false
    }

    private static func isForeignWindow(_ windowID: CGWindowID, ownPID: pid_t) -> Bool {
        guard let pid = WindowServer.window(id: windowID)?.pid else { return false }
        return pid > 0 && pid_t(pid) != ownPID
    }

    private static func hasOwnVisibleWindows(ownPID: pid_t) -> Bool {
        WindowServer.windows().contains { pid_t($0.pid) == ownPID && $0.alpha > 0.01 }
    }

    public func setExcludedWindowNumbers(_ windowNumbers: Set<CGWindowID>) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let stale: WarmDisplayStream? = stateLock.withLock {
            let previous = excludedWindowNumbers
            if previous == windowNumbers { return nil }
            excludedWindowNumbers = windowNumbers
            guard let current = warmStream else {
                warmStreamGeneration &+= 1
                return nil
            }
            let mustInvalidate = Self.shouldInvalidateWarmStream(
                usesAppLevelExclusion: current.usesAppLevelExclusion,
                keepingOwnWindows: current.keepingOwnWindows,
                previousExcluded: previous,
                newExcluded: windowNumbers,
                isForeignWindow: { Self.isForeignWindow($0, ownPID: ownPID) }
            )
            if !mustInvalidate { return nil }
            warmStreamGeneration &+= 1
            warmStream = nil
            return current
        }
        stale?.stopDetached()
    }

    public var currentExcludedWindowNumbers: Set<CGWindowID> {
        stateLock.withLock { excludedWindowNumbers }
    }

    static func includes(_ owner: String?, in app: String, frame: CGRect, display: CGRect, excluded: Bool) -> Bool {
        !excluded && owner == app && !app.isEmpty && !frame.isEmpty && display.intersects(frame)
    }

    /// Reads a normalized ROI luma grid directly from the warm `CVPixelBuffer` without encoding JPEG.
    public func latestWarmROILumaGrid(
        displayID: CGDirectDisplayID,
        normalizedRect: CGRect,
        columns: Int = 16,
        rows: Int = 16
    ) -> (grid: [UInt8], monotonicNS: UInt64)? {
        guard let stream = stateLock.withLock({ warmStream }),
              stream.matchesDisplay(displayID) else { return nil }
        return stream.latestROILumaGrid(normalizedRect: normalizedRect, columns: columns, rows: rows)
    }

    /// Dynamically boosts (60 fps) or relaxes (4 fps) the warm `SCStream` frame rate.
    public func setActiveFrameRateBoost(_ boosted: Bool) async {
        guard let stream = stateLock.withLock({ warmStream }) else { return }
        await stream.setHighFrameRate(boosted)
    }

    /// Runs an async ScreenCaptureKit call with a hard deadline. macOS can leave one unanswered for half a minute and
    /// ignores cancellation, so the caller moves on without it; `late` gets the result if it ever comes.
    static func withCaptureTimeout<T: Sendable>(
        seconds: Double = 4.0,
        label: String,
        late: @escaping @Sendable (T) -> Void = { _ in },
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let started = LiveClock.monotonicNanoseconds()
        let answer = CaptureAnswer<T>()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
            answer.give(.failure(NSError(domain: "ScreenCapturePipeline", code: 5,
                                         userInfo: [NSLocalizedDescriptionKey: "\(label) timed out after \(seconds)s"])))
        }
        let runner = Task {
            let result: Result<T, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await work())
            } catch { result = .failure(error) }
            timer.cancel()
            let took = LiveClock.elapsedMilliseconds(since: started)
            if took > 1_000 { LiveCompanionController.log(String(format: "slow capture: %@ took %.0fms", label, took)) }
            if !answer.give(result), case .success(let value) = result { late(value) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.wait($0) }
        } onCancel: {
            timer.cancel()
            runner.cancel()
            answer.give(.failure(CancellationError()))
        }
    }

    /// Captures a full-display JPEG via a warm per-display `SCStream` with app-level exclusion of our
    /// own process windows and automatic one-shot `SCScreenshotManager` fallback.
    public func captureDisplaySnapshot(
        displayID: CGDirectDisplayID,
        maxSide: Int = 1280,
        keepingOwnWindows: Set<UInt32> = [],
        minFrameNS: UInt64 = 0,
        quality: Double = 0.72
    ) async throws -> Screenshot {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "ScreenCapturePipeline", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission not granted"])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let staleExclusionsError = NSError(
            domain: "ScreenCapturePipeline",
            code: 6,
            userInfo: [NSLocalizedDescriptionKey: "Excluded windows changed during capture"]
        )
        let lockedError = NSError(
            domain: "ScreenCapturePipeline",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Screen is locked"]
        )

        for attempt in 0..<2 {
            try Task.checkCancellation()
            let (locked, excludedIDs, startGen, existing) = stateLock.withLock {
                (isLocked, excludedWindowNumbers, warmStreamGeneration, warmStream)
            }
            guard !locked else { throw lockedError }

            // Fast path: reuse warm SCStream for this display when exclusion semantics still match.
            if !restricted, let existing,
               existing.matches(
                   displayID: displayID,
                   maxSide: maxSide,
                   excludedIDs: excludedIDs,
                   keepingOwnWindows: keepingOwnWindows,
                   hasOwnVisibleWindows: { Self.hasOwnVisibleWindows(ownPID: ownPID) }
               ) {
                existing.boostFrameRateIfNeeded()
                scheduleWarmStreamTimers()
                if let hit = await existing.latestSnapshot(minFrameNS: minFrameNS, waitMS: minFrameNS > 0 ? 70 : 120, maxSide: maxSide, quality: quality) {
                    return hit
                }
                try Task.checkCancellation()
                // Keep a healthy warm stream alive across minFrameNS timeouts (e.g. static screen or waking
                // from 4 fps relax): capture a direct one-shot with its filter instead of tearing it down.
                let stillValid = stateLock.withLock { !isLocked && warmStream === existing }
                if stillValid, existing.isRunning {
                    let cfg = SCStreamConfiguration()
                    cfg.width = existing.width
                    cfg.height = existing.height
                    cfg.showsCursor = false
                    cfg.pixelFormat = kCVPixelFormatType_32BGRA
                    let cgImage = try await Self.withCaptureTimeout(seconds: 4.0, label: "SCScreenshotManager") {
                        try await SCScreenshotManager.captureImage(contentFilter: existing.filter, configuration: cfg)
                    }
                    let (nowLocked, stillCurrent) = stateLock.withLock { (isLocked, warmStream === existing) }
                    guard !nowLocked else { throw lockedError }
                    if !stillCurrent {
                        if attempt == 0 { continue }
                        throw staleExclusionsError
                    }
                    guard let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cgImage, maxSide: maxSide, quality: quality) else {
                        throw NSError(domain: "ScreenCapturePipeline", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode display screenshot"])
                    }
                    return (jpeg, cgImage.width, cgImage.height, existing.boundsCG)
                }
            }

            // Start (or switch) a warm SCStream for this display using application-level exclusion whenever possible.
            let isRestricted = restricted
            let content = try await Self.withCaptureTimeout(seconds: 2.0, label: "SCShareableContent") {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: isRestricted)
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw NSError(domain: "ScreenCapturePipeline", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) not found"])
            }
            let filter: SCContentFilter
            var sharedWindowIDs = Set<CGWindowID>()
            var group = CGRect.null
            let usesAppLevelExclusion: Bool
            let canUpgradeToAppExclusion: Bool
            let effectiveKeptOwn = keepingOwnWindows.subtracting(excludedIDs)

            if restricted {
                let visible = Self.visibleWindows()
                // Freeze a positive list for this one shot. Windows created later and
                // windows without an identifiable owner are never part of this frame.
                let included = content.windows.filter { window in
                    guard window.isOnScreen, visible.contains(window.windowID), let owner = window.owningApplication,
                          !owner.bundleIdentifier.isEmpty, !excludes(owner.bundleIdentifier),
                          owner.processID != ownPID || keepingOwnWindows.contains(window.windowID)
                    else { return false }
                    return Self.includes(owner.bundleIdentifier, in: sharedApplicationID ?? owner.bundleIdentifier,
                                         frame: window.frame, display: display.frame,
                                         excluded: excludedIDs.contains(window.windowID))
                }
                guard !included.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                group = included.reduce(CGRect.null) { $0.union($1.frame) }.intersection(display.frame)
                sharedWindowIDs = Set(included.map(\.windowID))
                filter = SCContentFilter(display: display, including: included)
                filter.includeMenuBar = false
                usesAppLevelExclusion = false
                canUpgradeToAppExclusion = false
            } else {
                let foreignExcluded = content.windows.filter {
                    excludedIDs.contains($0.windowID) && $0.owningApplication?.processID != ownPID
                }
                if let ownApp = content.applications.first(where: { $0.processID == ownPID }),
                   foreignExcluded.isEmpty {
                    let excepted = content.windows.filter {
                        $0.owningApplication?.processID == ownPID && effectiveKeptOwn.contains($0.windowID)
                    }
                    filter = SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: excepted)
                    usesAppLevelExclusion = true
                    canUpgradeToAppExclusion = false
                } else {
                    let excluded = content.windows.filter {
                        excludedIDs.contains($0.windowID)
                            || ($0.owningApplication?.processID == ownPID && !keepingOwnWindows.contains($0.windowID))
                    }
                    filter = SCContentFilter(display: display, excludingWindows: excluded)
                    usesAppLevelExclusion = false
                    canUpgradeToAppExclusion = foreignExcluded.isEmpty
                }
            }
            let bounds = display.frame
            let scale = min(1.0, CGFloat(maxSide) / max(1.0, max(bounds.width, bounds.height)))
            let outW = max(64, Int(bounds.width * scale) & ~1)
            let outH = max(64, Int(bounds.height * scale) & ~1)

            func exclusionsBecameStale(_ nowExcluded: Set<CGWindowID>) -> Bool {
                guard !restricted, nowExcluded != excludedIDs else { return false }
                return Self.shouldInvalidateWarmStream(
                    usesAppLevelExclusion: usesAppLevelExclusion,
                    keepingOwnWindows: keepingOwnWindows,
                    previousExcluded: excludedIDs,
                    newExcluded: nowExcluded,
                    isForeignWindow: { Self.isForeignWindow($0, ownPID: ownPID) }
                )
            }

            if !restricted, let started = try? await Self.withCaptureTimeout(seconds: 2.0, label: "SCStream", late: { $0.stopDetached() }, {
                try await WarmDisplayStream.start(
                    displayID: display.displayID,
                    boundsCG: bounds,
                    width: outW,
                    height: outH,
                    maxSide: maxSide,
                    excludedIDs: excludedIDs,
                    keepingOwnWindows: keepingOwnWindows,
                    effectiveKeptOwn: effectiveKeptOwn,
                    usesAppLevelExclusion: usesAppLevelExclusion,
                    canUpgradeToAppExclusion: canUpgradeToAppExclusion,
                    filter: filter
                )
            }) {
                let (installed, old, nowLocked, nowExcluded) = stateLock.withLock { () -> (Bool, WarmDisplayStream?, Bool, Set<CGWindowID>) in
                    guard !isLocked else { return (false, nil, true, excludedWindowNumbers) }
                    if warmStreamGeneration != startGen {
                        if excludedWindowNumbers == excludedIDs || exclusionsBecameStale(excludedWindowNumbers) {
                            return (false, nil, false, excludedWindowNumbers)
                        }
                    }
                    let prev = warmStream
                    warmStream = started
                    return (true, prev, false, excludedWindowNumbers)
                }
                old?.stopDetached()
                if installed {
                    scheduleWarmStreamTimers()
                    if let hit = await started.latestSnapshot(minFrameNS: minFrameNS, waitMS: 220, maxSide: maxSide, quality: quality) {
                        return hit
                    }
                } else {
                    started.stopDetached()
                    guard !nowLocked else { throw lockedError }
                    if exclusionsBecameStale(nowExcluded) {
                        if attempt == 0 { continue }
                        throw staleExclusionsError
                    }
                }
            }
            try Task.checkCancellation()
            let (nowLocked, nowExcluded) = stateLock.withLock { (isLocked, excludedWindowNumbers) }
            guard !nowLocked else { throw lockedError }
            if exclusionsBecameStale(nowExcluded) {
                if attempt == 0 { continue }
                throw staleExclusionsError
            }

            // Reliable one-shot fallback if stream startup didn't yield a frame yet or restricted mode is active.
            let cfg = SCStreamConfiguration()
            if restricted {
                cfg.includeChildWindows = false
                cfg.backgroundColor = Self.maskColor
                cfg.ignoreShadowsDisplay = true
            }
            cfg.width = restricted ? max(1, Int(group.width.rounded(.up))) : outW
            cfg.height = restricted ? max(1, Int(group.height.rounded(.up))) : outH
            cfg.showsCursor = false
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            var cgImage = try await Self.withCaptureTimeout(seconds: 4.0, label: "SCScreenshotManager") {
                try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            }
            let (postLocked, postExcluded) = stateLock.withLock { (isLocked, excludedWindowNumbers) }
            guard !postLocked else { throw lockedError }
            if exclusionsBecameStale(postExcluded) {
                if attempt == 0 { continue }
                throw staleExclusionsError
            }
            if restricted {
                guard sharedWindowIDs.isSubset(of: Self.visibleWindows()),
                      currentExcludedWindowNumbers.isDisjoint(with: sharedWindowIDs) else { throw CocoaError(.fileNoSuchFile) }
                // A positive window list yields a tight group anchored at (0, 0).
                // Restore the display origin before mapping model points to screen points.
                guard let canvas = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw CocoaError(.fileReadCorruptFile) }
                canvas.setFillColor(Self.maskColor)
                canvas.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
                canvas.scaleBy(x: CGFloat(outW) / bounds.width, y: CGFloat(outH) / bounds.height)
                canvas.draw(cgImage, in: CGRect(x: group.minX - bounds.minX, y: bounds.maxY - group.maxY,
                                                width: group.width, height: group.height))
                guard let composite = canvas.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
                cgImage = composite
            }
            guard let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cgImage, maxSide: maxSide, quality: quality) else {
                throw NSError(domain: "ScreenCapturePipeline", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode display screenshot"])
            }
            return (jpeg, cgImage.width, cgImage.height, bounds)
        }
        throw staleExclusionsError
    }

    private func scheduleWarmStreamTimers() {
        let nextIdleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.warmStreamIdleTimeout)
            guard !Task.isCancelled, let self else { return }
            await self.stopWarmStream()
        }
        let nextRelaxTask = Task { [weak self] in
            try? await Task.sleep(for: Self.warmStreamRelaxTimeout)
            guard !Task.isCancelled, let self else { return }
            await self.setActiveFrameRateBoost(false)
        }
        let (armed, oldIdle, oldRelax) = stateLock.withLock { () -> (Bool, Task<Void, Never>?, Task<Void, Never>?) in
            guard !isLocked, warmStream != nil else { return (false, nil, nil) }
            let prevIdle = streamIdleTask
            let prevRelax = streamRelaxTask
            streamIdleTask = nextIdleTask
            streamRelaxTask = nextRelaxTask
            return (true, prevIdle, prevRelax)
        }
        if !armed {
            nextIdleTask.cancel()
            nextRelaxTask.cancel()
        }
        oldIdle?.cancel()
        oldRelax?.cancel()
    }

    /// Stops any warm `SCStream` immediately (called on Stop, idle timeout, or screen lock).
    public func stopWarmStream() async {
        let (stream, idleTimer, relaxTimer) = stateLock.withLock { () -> (WarmDisplayStream?, Task<Void, Never>?, Task<Void, Never>?) in
            warmStreamGeneration &+= 1
            let s = warmStream
            let t1 = streamIdleTask
            let t2 = streamRelaxTask
            warmStream = nil
            streamIdleTask = nil
            streamRelaxTask = nil
            return (s, t1, t2)
        }
        idleTimer?.cancel()
        relaxTimer?.cancel()
        await stream?.stop()
    }

    public func stop() async {
        await stopWarmStream()
        setLocked(false)
    }

    /// A practice picture, numbered like a captured one (no Screen Recording permission needed).
    func publishFixtureFrame(width: Int, height: Int, jpegData: Data?) -> CapturedFrame {
        stateLock.withLock {
            let frame = CapturedFrame(frameID: nextFrameID, width: width, height: height, jpegData: jpegData)
            nextFrameID += 1
            newestFrame = frame
            return frame
        }
    }

    private func registerScreenLockObservers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(handleScreenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        center.addObserver(self, selector: #selector(handleScreenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func handleScreenLocked() {
        Task { await self.stopWarmStream() }
        setLocked(true)
    }

    @objc private func handleScreenUnlocked() { if stateLock.withLock({ isLocked }) { setLocked(false) } }

    private func setLocked(_ locked: Bool) {
        let changed = stateLock.withLock { () -> (@Sendable (Bool) -> Void)? in
            isLocked = locked
            if locked { warmStreamGeneration &+= 1 }
            return lockChanged
        }
        changed?(locked)
    }
}

/// The first answer wins: the work's own, or the deadline's.
private final class CaptureAnswer<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var waiting: CheckedContinuation<T, Error>?

    @discardableResult
    func give(_ answer: Result<T, Error>) -> Bool {
        lock.lock()
        guard result == nil else { lock.unlock(); return false }
        result = answer
        let waiting = waiting
        lock.unlock()
        waiting?.resume(with: answer)
        return true
    }

    func wait(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        let result = result
        if result == nil { waiting = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }
}

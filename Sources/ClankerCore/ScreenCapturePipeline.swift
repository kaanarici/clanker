import CoreGraphics
import Foundation
import ScreenCaptureKit

public enum CapturePipelineState: String, Sendable {
    case idle
    case pausedScreenLocked
    case pausedSecureInput
}

public final class ScreenCapturePipeline: NSObject, @unchecked Sendable {
    public let mailbox = LatestFrameMailbox()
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
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        return Set((windows ?? []).compactMap { window in
            guard let alpha = window[kCGWindowAlpha as String] as? Double, alpha >= 0.95 else { return nil }
            return window[kCGWindowNumber as String] as? CGWindowID
        })
    }
    public typealias Screenshot = (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)
    private static let maskColor = CGColor(gray: 0, alpha: 1)
    private let stateLock = NSLock()

    public private(set) var state: CapturePipelineState = .idle
    private var nextFrameID: UInt64 = 1
    private var excludedWindowNumbers: Set<CGWindowID> = []
    private var onFrameCallback: (@Sendable (CapturedFrame) -> Void)?
    private var onStateChangeCallback: (@Sendable (CapturePipelineState) -> Void)?
    private var warmStream: WarmDisplayStream?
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

    public func setCallbacks(
        onFrame: (@Sendable (CapturedFrame) -> Void)?,
        onStateChange: (@Sendable (CapturePipelineState) -> Void)?
    ) {
        stateLock.lock()
        onFrameCallback = onFrame
        onStateChangeCallback = onStateChange
        stateLock.unlock()
    }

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
        guard windowID != 0,
              let arr = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID),
              CFArrayGetCount(arr) > 0 else {
            return false
        }
        let kPID = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFDictionary.self)
        var pid: Int32 = 0
        if let v = CFDictionaryGetValue(dict, kPID) {
            CFNumberGetValue(unsafeBitCast(v, to: CFNumber.self), .sInt32Type, &pid)
        }
        return pid > 0 && pid != ownPID
    }

    private static func hasOwnVisibleWindows(ownPID: pid_t) -> Bool {
        guard let arr = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else {
            return false
        }
        let kPID = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let kAlpha = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
        let count = CFArrayGetCount(arr)
        for i in 0..<count {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, i), to: CFDictionary.self)
            var pid: Int32 = 0
            if let v = CFDictionaryGetValue(dict, kPID) {
                CFNumberGetValue(unsafeBitCast(v, to: CFNumber.self), .sInt32Type, &pid)
            }
            if pid == ownPID {
                var alpha: Double = 1.0
                if let v = CFDictionaryGetValue(dict, kAlpha) {
                    CFNumberGetValue(unsafeBitCast(v, to: CFNumber.self), .doubleType, &alpha)
                }
                if alpha > 0.01 { return true }
            }
        }
        return false
    }

    public func setExcludedWindowNumbers(_ windowNumbers: Set<CGWindowID>) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let stale: WarmDisplayStream? = stateLock.withLock {
            let previous = excludedWindowNumbers
            if previous == windowNumbers { return nil }
            excludedWindowNumbers = windowNumbers
            guard let current = warmStream else { return nil }
            let mustInvalidate = Self.shouldInvalidateWarmStream(
                usesAppLevelExclusion: current.usesAppLevelExclusion,
                keepingOwnWindows: current.keepingOwnWindows,
                previousExcluded: previous,
                newExcluded: windowNumbers,
                isForeignWindow: { Self.isForeignWindow($0, ownPID: ownPID) }
            )
            if !mustInvalidate { return nil }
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
        let started = LiveClock.monotonicNanoseconds()
        let answer = CaptureAnswer<T>()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
            answer.give(.failure(NSError(domain: "ScreenCapturePipeline", code: 5,
                                         userInfo: [NSLocalizedDescriptionKey: "\(label) timed out after \(seconds)s"])))
        }
        Task {
            let result: Result<T, Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            timer.cancel()
            let took = LiveClock.elapsedMilliseconds(since: started)
            if took > 1_000 { LiveCompanionController.log(String(format: "slow capture: %@ took %.0fms", label, took)) }
            if !answer.give(result), case .success(let value) = result { late(value) }
        }
        return try await withCheckedThrowingContinuation { answer.wait($0) }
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
        let excludedIDs = stateLock.withLock { excludedWindowNumbers }

        // Fast path: reuse warm SCStream for this display when exclusion semantics still match.
        if !restricted, let existing = stateLock.withLock({ warmStream }),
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
            } else {
                let excluded = content.windows.filter {
                    excludedIDs.contains($0.windowID)
                        || ($0.owningApplication?.processID == ownPID && !keepingOwnWindows.contains($0.windowID))
                }
                filter = SCContentFilter(display: display, excludingWindows: excluded)
                usesAppLevelExclusion = false
            }
        }
        let bounds = display.frame
        let scale = min(1.0, CGFloat(maxSide) / max(1.0, max(bounds.width, bounds.height)))
        let outW = max(64, Int(bounds.width * scale) & ~1)
        let outH = max(64, Int(bounds.height * scale) & ~1)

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
                filter: filter
            )
        }) {
            let old = stateLock.withLock { () -> WarmDisplayStream? in
                let prev = warmStream
                warmStream = started
                return prev
            }
            old?.stopDetached()
            scheduleWarmStreamTimers()
            if let hit = await started.latestSnapshot(minFrameNS: minFrameNS, waitMS: 220, maxSide: maxSide, quality: quality) {
                return hit
            }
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
        let (oldIdle, oldRelax) = stateLock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?) in
            let prevIdle = streamIdleTask
            let prevRelax = streamRelaxTask
            streamIdleTask = nextIdleTask
            streamRelaxTask = nextRelaxTask
            return (prevIdle, prevRelax)
        }
        oldIdle?.cancel()
        oldRelax?.cancel()
    }

    /// Stops any warm `SCStream` immediately (called on Stop, idle timeout, or screen lock).
    public func stopWarmStream() async {
        let (stream, idleTimer, relaxTimer) = stateLock.withLock { () -> (WarmDisplayStream?, Task<Void, Never>?, Task<Void, Never>?) in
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
        transition(to: .idle)
    }

    /// Injects a controlled deterministic fixture frame (zero Screen Recording TCC needed).
    @discardableResult
    public func publishFixtureFrame(
        windowID: UInt64,
        windowBoundsCG: CGRect,
        contentSignature: String,
        regionRevision: UInt64,
        displayScale: CGFloat = 2.0,
        jpegData: Data? = nil
    ) -> CapturedFrame {
        let (grid, hash) = FrameChangeDetector.fingerprint(syntheticLabel: contentSignature, revision: regionRevision)
        let fid = stateLock.withLock { () -> UInt64 in
            let id = nextFrameID
            nextFrameID += 1
            return id
        }
        let frame = CapturedFrame(
            frameID: fid,
            width: Int(windowBoundsCG.width * displayScale),
            height: Int(windowBoundsCG.height * displayScale),
            windowID: windowID,
            windowBoundsCG: windowBoundsCG,
            displayID: CGMainDisplayID(),
            displayScale: displayScale,
            lumaGrid16x16: grid,
            targetCropHash: hash,
            jpegData: jpegData
        )
        mailbox.publish(frame)
        let cb = stateLock.withLock { onFrameCallback }
        cb?(frame)
        return frame
    }

    private func registerScreenLockObservers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(handleScreenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        center.addObserver(self, selector: #selector(handleScreenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func handleScreenLocked() {
        Task { await self.stopWarmStream() }
        transition(to: .pausedScreenLocked)
    }

    @objc private func handleScreenUnlocked() {
        let current = stateLock.withLock { state }
        if current == .pausedScreenLocked {
            transition(to: .idle)
        }
    }

    private func transition(to newState: CapturePipelineState) {
        let cb = stateLock.withLock { () -> (@Sendable (CapturePipelineState) -> Void)? in
            state = newState
            return onStateChangeCallback
        }
        cb?(newState)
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

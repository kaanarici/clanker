import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Holds one persistent `SCStream` for a single display with app-level exclusion of our own windows,
/// zero-copy `CVPixelBuffer` retention, host-clock PTS freshness tracking (including `.idle` confirmations),
/// instant continuation wakeup, and JPEG encoding only when a screenshot is asked for.
final class WarmDisplayStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct FrameWaiter {
        let minFrameNS: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct CachedEncodedSnapshot {
        let sequence: UInt64
        let maxSide: Int
        let quality: Double
        let snapshot: ScreenCapturePipeline.Screenshot
    }

    private let lock = NSLock()
    private let displayID: CGDirectDisplayID
    let boundsCG: CGRect
    let width: Int
    let height: Int
    private let maxSide: Int
    private let excludedIDs: Set<CGWindowID>
    let keepingOwnWindows: Set<UInt32>
    private let effectiveKeptOwn: Set<UInt32>
    let usesAppLevelExclusion: Bool
    private let canUpgradeToAppExclusion: Bool
    let filter: SCContentFilter
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "clanker.sck.warm", qos: .userInteractive)
    private var latestBuffer: CVPixelBuffer?
    private var freshness = WarmFrameFreshnessState()
    private var cachedROI: (rect: CGRect, columns: Int, rows: Int, grid: [UInt8])?
    private var cachedEncoded: CachedEncodedSnapshot?
    private var highFrameRate: Bool = true
    private var appliedHighFrameRate: Bool = true
    private var updatingFrameRate: Bool = false
    private var nextWaiterID: UInt64 = 1
    private var waiters: [UInt64: FrameWaiter] = [:]
    private var stopped = false

    private init(
        displayID: CGDirectDisplayID,
        boundsCG: CGRect,
        width: Int,
        height: Int,
        maxSide: Int,
        excludedIDs: Set<CGWindowID>,
        keepingOwnWindows: Set<UInt32>,
        effectiveKeptOwn: Set<UInt32>,
        usesAppLevelExclusion: Bool,
        canUpgradeToAppExclusion: Bool,
        filter: SCContentFilter
    ) {
        self.displayID = displayID
        self.boundsCG = boundsCG
        self.width = width
        self.height = height
        self.maxSide = maxSide
        self.excludedIDs = excludedIDs
        self.keepingOwnWindows = keepingOwnWindows
        self.effectiveKeptOwn = effectiveKeptOwn
        self.usesAppLevelExclusion = usesAppLevelExclusion
        self.canUpgradeToAppExclusion = canUpgradeToAppExclusion
        self.filter = filter
        super.init()
    }

    private static func makeConfiguration(width: Int, height: Int, highFrameRate: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = highFrameRate
            ? CMTime(value: 1, timescale: 60)
            : CMTime(value: 1, timescale: 4)
        cfg.queueDepth = 4
        return cfg
    }

    static func start(
        displayID: CGDirectDisplayID,
        boundsCG: CGRect,
        width: Int,
        height: Int,
        maxSide: Int,
        excludedIDs: Set<CGWindowID>,
        keepingOwnWindows: Set<UInt32>,
        effectiveKeptOwn: Set<UInt32>,
        usesAppLevelExclusion: Bool,
        canUpgradeToAppExclusion: Bool,
        filter: SCContentFilter
    ) async throws -> WarmDisplayStream {
        let cfg = makeConfiguration(width: width, height: height, highFrameRate: true)
        let holder = WarmDisplayStream(
            displayID: displayID,
            boundsCG: boundsCG,
            width: width,
            height: height,
            maxSide: maxSide,
            excludedIDs: excludedIDs,
            keepingOwnWindows: keepingOwnWindows,
            effectiveKeptOwn: effectiveKeptOwn,
            usesAppLevelExclusion: usesAppLevelExclusion,
            canUpgradeToAppExclusion: canUpgradeToAppExclusion,
            filter: filter
        )
        let stream = SCStream(filter: filter, configuration: cfg, delegate: holder)
        holder.stream = stream
        do {
            try stream.addStreamOutput(holder, type: .screen, sampleHandlerQueue: holder.queue)
            try await stream.startCapture()
        } catch {
            _ = holder.finish()
            throw error
        }
        return holder
    }

    var isRunning: Bool {
        lock.withLock { !stopped && stream != nil }
    }

    func matchesDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        lock.withLock { !stopped } && self.displayID == displayID
    }

    func matches(
        displayID: CGDirectDisplayID,
        maxSide: Int,
        excludedIDs: Set<CGWindowID>,
        keepingOwnWindows: Set<UInt32>,
        hasOwnVisibleWindows: () -> Bool
    ) -> Bool {
        guard lock.withLock({ !stopped }),
              self.displayID == displayID,
              self.maxSide == maxSide,
              self.keepingOwnWindows == keepingOwnWindows else {
            return false
        }
        if usesAppLevelExclusion {
            return self.effectiveKeptOwn == keepingOwnWindows.subtracting(excludedIDs)
        }
        if self.excludedIDs != excludedIDs { return false }
        // If stream started when our process had zero windows (and no foreign exclusion prevented
        // app-level exclusion), upgrade once to app-level exclusion when an own window appears.
        return !(canUpgradeToAppExclusion && hasOwnVisibleWindows())
    }

    func setHighFrameRate(_ boosted: Bool) async {
        let shouldDrive = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            highFrameRate = boosted
            guard !updatingFrameRate, appliedHighFrameRate != highFrameRate else { return false }
            updatingFrameRate = true
            return true
        }
        guard shouldDrive else { return }
        while true {
            let next = lock.withLock { () -> (SCStream, Bool)? in
                guard !stopped, let targetStream = stream, appliedHighFrameRate != highFrameRate else {
                    updatingFrameRate = false
                    return nil
                }
                return (targetStream, highFrameRate)
            }
            guard let (targetStream, desired) = next else { return }
            let cfg = Self.makeConfiguration(width: width, height: height, highFrameRate: desired)
            do {
                try await targetStream.updateConfiguration(cfg)
                lock.withLock { appliedHighFrameRate = desired }
            } catch {
                lock.withLock { updatingFrameRate = false }
                return
            }
        }
    }

    func boostFrameRateIfNeeded() {
        let needsBoost = lock.withLock { !stopped && (!highFrameRate || (!appliedHighFrameRate && !updatingFrameRate)) }
        guard needsBoost else { return }
        Task { [weak self] in
            await self?.setHighFrameRate(true)
        }
    }

    private static func sampleTimestampNS(_ sampleBuffer: CMSampleBuffer, fallbackNow now: UInt64) -> UInt64 {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return now }
        let scaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
        guard scaled.isValid, scaled.value > 0 else { return now }
        let ptsNS = UInt64(scaled.value)
        let diff = ptsNS > now ? ptsNS - now : now - ptsNS
        guard diff < 5_000_000_000 else { return now }
        return min(ptsNS, now)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let status: SCFrameStatus
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           let parsed = SCFrameStatus(rawValue: rawStatus) {
            status = parsed
        } else {
            status = .complete
        }

        let now = LiveClock.monotonicNanoseconds()
        let ptsNS = Self.sampleTimestampNS(sampleBuffer, fallbackNow: now)

        switch status {
        case .complete:
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            wakeWaiters {
                latestBuffer = pb
                cachedROI = nil
                cachedEncoded = nil
                freshness.recordComplete(ptsNS: ptsNS)
            }

        case .idle:
            wakeWaiters { freshness.recordIdle(ptsNS: ptsNS) }

        case .stopped:
            _ = finish()

        default:
            break
        }
    }

    /// Notes a frame under the lock, then wakes whoever was waiting for one that fresh.
    private func wakeWaiters(after note: () -> Void) {
        let ready: [FrameWaiter] = lock.withLock {
            guard !stopped else { return [] }
            note()
            let ready = waiters.filter { freshness.isSatisfied(minFrameNS: $0.value.minFrameNS) }
            ready.keys.forEach { waiters[$0] = nil }
            return Array(ready.values)
        }
        for waiter in ready { waiter.continuation.resume() }
    }

    private func waitForFreshness(minFrameNS: UInt64, waitMS: Int) async {
        let alreadyReady = lock.withLock { stopped || freshness.isSatisfied(minFrameNS: minFrameNS) }
        if alreadyReady || waitMS <= 0 { return }

        let waiterID: UInt64 = lock.withLock {
            let id = nextWaiterID
            nextWaiterID += 1
            return id
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    if stopped || freshness.isSatisfied(minFrameNS: minFrameNS) || Task.isCancelled {
                        return true
                    }
                    waiters[waiterID] = FrameWaiter(minFrameNS: minFrameNS, continuation: cont)
                    return false
                }
                if shouldResumeImmediately {
                    cont.resume()
                    return
                }
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(waitMS)) { [weak self] in
                    guard let self else { return }
                    let timedOut = self.lock.withLock { self.waiters.removeValue(forKey: waiterID)?.continuation }
                    timedOut?.resume()
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let cancelled = self.lock.withLock { self.waiters.removeValue(forKey: waiterID)?.continuation }
            cancelled?.resume()
        }
    }

    func latestROILumaGrid(normalizedRect: CGRect, columns: Int, rows: Int) -> (grid: [UInt8], monotonicNS: UInt64)? {
        // Idle confirmations advance the timestamp without replacing the pixels.
        let (buffer, sequence, confirmedNS, cached) = lock.withLock {
            (latestBuffer, freshness.frameSequence, freshness.latestConfirmedNS, cachedROI)
        }
        guard let buffer else { return nil }
        if let cached, cached.columns == columns, cached.rows == rows,
           cached.rect.origin == normalizedRect.origin, cached.rect.size == normalizedRect.size {
            return (cached.grid, confirmedNS)
        }
        guard let grid = FrameChangeDetector.lumaGrid(from: buffer, columns: columns, rows: rows, normalizedRect: normalizedRect) else {
            return nil
        }
        lock.withLock {
            if !stopped && freshness.frameSequence == sequence {
                cachedROI = (normalizedRect, columns, rows, grid)
            }
        }
        return (grid, confirmedNS)
    }

    func latestSnapshot(minFrameNS: UInt64, waitMS: Int, maxSide: Int, quality: Double) async -> ScreenCapturePipeline.Screenshot? {
        await waitForFreshness(minFrameNS: minFrameNS, waitMS: waitMS)

        let (pb, seq, cached) = lock.withLock { () -> (CVPixelBuffer?, UInt64, CachedEncodedSnapshot?) in
            guard !Task.isCancelled, !stopped else { return (nil, 0, nil) }
            guard minFrameNS == 0 || freshness.isSatisfied(minFrameNS: minFrameNS) else { return (nil, 0, nil) }
            return (latestBuffer, freshness.frameSequence, cachedEncoded)
        }
        guard let pb else { return nil }

        if let cached,
           cached.sequence == seq,
           cached.maxSide == maxSide,
           abs(cached.quality - quality) < 0.0001 {
            return cached.snapshot
        }

        guard let encoded = encode(pb, maxSide: maxSide, quality: quality) else {
            return nil
        }
        lock.withLock {
            if !stopped && freshness.frameSequence == seq {
                cachedEncoded = CachedEncodedSnapshot(sequence: seq, maxSide: maxSide, quality: quality, snapshot: encoded)
            }
        }
        return encoded
    }

    private func encode(_ pb: CVPixelBuffer, maxSide: Int, quality: Double) -> ScreenCapturePipeline.Screenshot? {
        guard let cgImage = FrameChangeDetector.copyOwnedCGImage(from: pb),
              let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cgImage, maxSide: maxSide, quality: quality)
        else { return nil }
        return (jpeg, cgImage.width, cgImage.height, boundsCG)
    }

    func stop() async {
        try? await finish()?.stopCapture()
    }

    /// Lets go of the stream, its last picture and everyone waiting for one, whether we stopped it or the system did.
    private func finish() -> SCStream? {
        let (ended, toWake) = lock.withLock { () -> (SCStream?, [CheckedContinuation<Void, Never>]) in
            defer { stream = nil; waiters.removeAll() }
            stopped = true
            latestBuffer = nil
            cachedROI = nil
            cachedEncoded = nil
            return (stream, waiters.values.map(\.continuation))
        }
        for cont in toWake { cont.resume() }
        return ended
    }

    func stopDetached() {
        Task { await self.stop() }
    }
}

/// Pure freshness state machine for `WarmDisplayStream`. Tracks both pixel-producing `.complete`
/// frames and compositor-unchanged `.idle` confirmations against host-clock PTS timestamps so a
/// pre-action frame can never satisfy a post-action `minFrameNS`, while static screens resolve
/// immediately on the first post-`minFrameNS` `.idle` confirmation without spinning to timeout.
public struct WarmFrameFreshnessState: Equatable, Sendable {
    public private(set) var hasBuffer: Bool = false
    public private(set) var frameSequence: UInt64 = 0
    public private(set) var latestConfirmedNS: UInt64 = 0

    public init() {}

    public mutating func recordComplete(ptsNS: UInt64) {
        hasBuffer = true
        frameSequence &+= 1
        if ptsNS > latestConfirmedNS { latestConfirmedNS = ptsNS }
    }

    public mutating func recordIdle(ptsNS: UInt64) {
        guard hasBuffer else { return }
        if ptsNS > latestConfirmedNS { latestConfirmedNS = ptsNS }
    }

    public func isSatisfied(minFrameNS: UInt64) -> Bool {
        hasBuffer && latestConfirmedNS >= minFrameNS
    }
}

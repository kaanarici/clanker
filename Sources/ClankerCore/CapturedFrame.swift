import CoreGraphics
import Foundation

public struct CapturedFrame: Sendable {
    public let frameID: UInt64
    /// A previous upload with identical pixels. Retain this frame's own identity for grounding.
    var identicalPreloadID: UInt64?
    public let captureMonotonicNS: UInt64
    public let captureNTPMS: Int64
    public let width: Int
    public let height: Int
    public let windowID: UInt64
    public let windowBoundsCG: CGRect
    public let displayID: UInt32
    public let displayScale: CGFloat
    /// 16x16 downsampled luma fingerprint for ultra-fast change detection (<0.05ms).
    public let lumaGrid16x16: [UInt8]
    /// 64-bit FNV-1a hash of the active target crop (excluding cursor & companion overlay).
    public let targetCropHash: UInt64
    /// Optional compressed JPEG payload produced lazily only when a frame is selected for model dispatch.
    public let jpegData: Data?

    public init(
        frameID: UInt64,
        captureMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds(),
        captureNTPMS: Int64 = LiveClock.ntpMilliseconds(),
        width: Int,
        height: Int,
        windowID: UInt64,
        windowBoundsCG: CGRect,
        displayID: UInt32 = CGMainDisplayID(),
        displayScale: CGFloat = 2.0,
        lumaGrid16x16: [UInt8],
        targetCropHash: UInt64,
        jpegData: Data? = nil
    ) {
        self.frameID = frameID
        self.captureMonotonicNS = captureMonotonicNS
        self.captureNTPMS = captureNTPMS
        self.width = width
        self.height = height
        self.windowID = windowID
        self.windowBoundsCG = windowBoundsCG
        self.displayID = displayID
        self.displayScale = displayScale
        self.lumaGrid16x16 = lumaGrid16x16
        self.targetCropHash = targetCropHash
        self.jpegData = jpegData
    }

}

/// Strict one-frame latest-value mailbox. Newer frames immediately supersede unread frames,
/// guaranteeing zero queue latency buildup while tracking exact drop counts.
public final class LatestFrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CapturedFrame?
    public private(set) var capturedCount: UInt64 = 0
    public private(set) var droppedCount: UInt64 = 0
    public private(set) var consumedCount: UInt64 = 0

    public init() {}

    public func publish(_ frame: CapturedFrame) {
        lock.lock()
        if latest != nil {
            droppedCount += 1
        }
        latest = frame
        capturedCount += 1
        lock.unlock()
    }

    public func takeLatest() -> CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = latest else { return nil }
        latest = nil
        consumedCount += 1
        return frame
    }

    public func peekLatest() -> CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    public func stats() -> (captured: UInt64, dropped: UInt64, consumed: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (capturedCount, droppedCount, consumedCount)
    }

    public func reset() {
        lock.lock()
        latest = nil
        lock.unlock()
    }
}

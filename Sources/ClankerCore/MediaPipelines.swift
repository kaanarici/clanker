import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import ApplicationServices

// MARK: - Read-Only Permission Preflight (Never mutates or prompts unexpectedly)

public struct PermissionSnapshot: Equatable, Codable, Sendable {
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool
    public let microphoneGranted: Bool
    public let microphoneStatusRaw: Int

    public static func currentReadOnly() -> PermissionSnapshot {
        let screen = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        return PermissionSnapshot(
            screenRecordingGranted: screen,
            accessibilityGranted: ax,
            microphoneGranted: micStatus == .authorized,
            microphoneStatusRaw: micStatus.rawValue
        )
    }
}

// MARK: - Captured Video Frame & One-Frame Latest-Value Mailbox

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

// MARK: - Fast Perceptual Delta & Target Crop Hashing

public enum FrameChangeDetector {
    public static func fingerprint(syntheticLabel: String, revision: UInt64) -> (lumaGrid: [UInt8], cropHash: UInt64) {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in syntheticLabel.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        hash ^= revision
        hash = hash &* 1_099_511_628_211
        var grid = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            grid[i] = UInt8((hash &>> UInt64(i % 48)) & 0xFF)
        }
        return (grid, hash)
    }

    public static func encodeJPEG(
        cgImage: CGImage,
        normalizedCrop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        maxSide: Int = 1024,
        quality: Double = 0.78
    ) -> Data? {
        let clampedX = max(0.0, min(1.0, normalizedCrop.origin.x))
        let clampedY = max(0.0, min(1.0, normalizedCrop.origin.y))
        let clampedW = max(0.01, min(1.0 - clampedX, normalizedCrop.size.width))
        let clampedH = max(0.01, min(1.0 - clampedY, normalizedCrop.size.height))

        let cropped: CGImage
        let isFullFrame = clampedX <= 0.0001 && clampedY <= 0.0001 && clampedW >= 0.9999 && clampedH >= 0.9999
        if isFullFrame {
            cropped = cgImage
        } else {
            let imgW = CGFloat(cgImage.width)
            let imgH = CGFloat(cgImage.height)
            let cropPx = CGRect(
                x: floor(clampedX * imgW),
                y: floor(clampedY * imgH),
                width: max(1, ceil(clampedW * imgW)),
                height: max(1, ceil(clampedH * imgH))
            ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
            guard let sub = cgImage.cropping(to: cropPx) else { return nil }
            cropped = sub
        }

        let targetImage: CGImage
        let longest = max(cropped.width, cropped.height)
        if longest > maxSide && maxSide > 0 {
            let scale = CGFloat(maxSide) / CGFloat(longest)
            let outW = max(1, Int(CGFloat(cropped.width) * scale))
            let outH = max(1, Int(CGFloat(cropped.height) * scale))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: outW, height: outH))
                targetImage = ctx.makeImage() ?? cropped
            } else {
                targetImage = cropped
            }
        } else {
            targetImage = cropped
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Computes a downsampled grayscale luma grid directly from a `32BGRA` `CVPixelBuffer` using
    /// Accelerate (`vImageScale_ARGB8888`) with zero JPEG decode or `CGImage` conversion.
    public static func lumaGrid(
        from pixelBuffer: CVPixelBuffer,
        columns: Int,
        rows: Int,
        normalizedRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) -> [UInt8]? {
        guard columns > 0, rows > 0 else { return nil }
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_32BGRA else { return nil }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let clampedX = max(0.0, min(1.0, normalizedRect.origin.x))
        let clampedY = max(0.0, min(1.0, normalizedRect.origin.y))
        let clampedW = max(0.001, min(1.0 - clampedX, normalizedRect.size.width))
        let clampedH = max(0.001, min(1.0 - clampedY, normalizedRect.size.height))

        let x0 = min(width - 1, max(0, Int(floor(clampedX * Double(width)))))
        let y0 = min(height - 1, max(0, Int(floor(clampedY * Double(height)))))
        let cropW = max(1, min(width - x0, Int(ceil(clampedW * Double(width)))))
        let cropH = max(1, min(height - y0, Int(ceil(clampedH * Double(height)))))

        let srcPtr = baseAddress.advanced(by: y0 * bytesPerRow + x0 * 4)
        var srcBuffer = vImage_Buffer(
            data: srcPtr,
            height: vImagePixelCount(cropH),
            width: vImagePixelCount(cropW),
            rowBytes: bytesPerRow
        )

        let cellCount = columns * rows
        var scaledBGRA = [UInt8](repeating: 0, count: cellCount * 4)
        let scaleErr: vImage_Error = scaledBGRA.withUnsafeMutableBytes { dstBytes in
            guard let dstPtr = dstBytes.baseAddress else { return kvImageNullPointerArgument }
            var dstBuffer = vImage_Buffer(
                data: dstPtr,
                height: vImagePixelCount(rows),
                width: vImagePixelCount(columns),
                rowBytes: columns * 4
            )
            return vImageScale_ARGB8888(&srcBuffer, &dstBuffer, nil, vImage_Flags(kvImageNoFlags))
        }
        guard scaleErr == kvImageNoError else { return nil }

        var luma = [UInt8](repeating: 0, count: cellCount)
        for i in 0..<cellCount {
            let off = i * 4
            let b = Int(scaledBGRA[off])
            let g = Int(scaledBGRA[off + 1])
            let r = Int(scaledBGRA[off + 2])
            luma[i] = UInt8((29 * b + 150 * g + 77 * r + 128) >> 8)
        }
        return luma
    }

    /// Computes a downsampled grayscale luma grid from a `CGImage` (used on one-shot capture fallback).
    public static func lumaGrid(from cgImage: CGImage, columns: Int, rows: Int) -> [UInt8]? {
        guard columns > 0, rows > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: columns,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: columns,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        guard let data = ctx.data else { return nil }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: columns * rows))
    }

    /// Copies a `32BGRA` `CVPixelBuffer` into an owned `CGImage` backed by plain memory so the caller
    /// and snapshot cache never pin `SCStream`'s `IOSurface` pool buffers.
    public static func copyOwnedCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        let totalBytes = bytesPerRow * height
        let copiedData = Data(bytes: baseAddress, count: totalBytes)
        guard let provider = CGDataProvider(data: copiedData as CFData) else { return nil }

        let colorSpace = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue()
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Maximum per-cell absolute luma difference between two equal-sized grids.
    public static func maxCellDelta(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard !a.isEmpty, a.count == b.count else { return 255 }
        var maxDiff = 0
        for i in 0..<a.count {
            let d = abs(Int(a[i]) - Int(b[i]))
            if d > maxDiff { maxDiff = d }
        }
        return maxDiff
    }

    /// Creates a small solid/patterned CGImage in memory for offline crop & JPEG pipeline tests.
    public static func makeSyntheticCGImage(width: Int = 320, height: Int = 200, seed: UInt8 = 42) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                pixels[idx] = UInt8((x + Int(seed)) & 0xFF)
                pixels[idx + 1] = UInt8((y + Int(seed)) & 0xFF)
                pixels[idx + 2] = UInt8(((x ^ y) + Int(seed)) & 0xFF)
                pixels[idx + 3] = 255
            }
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

// MARK: - Display Screenshots + Controlled Fixture Source

/// Rich display capture payload produced directly from the warm `SCStream`'s `CVPixelBuffer`
/// (or one-shot fallback) so callers never need to decode JPEG back to `CGImage` or recompute luma grids.
public struct DisplaySnapshot: @unchecked Sendable {
    public let jpegData: Data
    public let cgImage: CGImage
    public let width: Int
    public let height: Int
    public let boundsCG: CGRect
    public let captureMonotonicNS: UInt64
    public let lumaGrid32x18: [UInt8]
    public let lumaGrid16x16: [UInt8]

    public init(
        jpegData: Data,
        cgImage: CGImage,
        width: Int,
        height: Int,
        boundsCG: CGRect,
        captureMonotonicNS: UInt64,
        lumaGrid32x18: [UInt8],
        lumaGrid16x16: [UInt8]
    ) {
        self.jpegData = jpegData
        self.cgImage = cgImage
        self.width = width
        self.height = height
        self.boundsCG = boundsCG
        self.captureMonotonicNS = captureMonotonicNS
        self.lumaGrid32x18 = lumaGrid32x18
        self.lumaGrid16x16 = lumaGrid16x16
    }
}

/// Pure freshness state machine for `WarmDisplayStream`. Tracks both pixel-producing `.complete`
/// frames and compositor-unchanged `.idle` confirmations against host-clock PTS timestamps so a
/// pre-action frame can never satisfy a post-action `minFrameNS`, while static screens resolve
/// immediately on the first post-`minFrameNS` `.idle` confirmation without spinning to timeout.
public struct WarmFrameFreshnessState: Equatable, Sendable {
    public private(set) var hasBuffer: Bool = false
    public private(set) var frameSequence: UInt64 = 0
    public private(set) var latestCompleteNS: UInt64 = 0
    public private(set) var latestConfirmedNS: UInt64 = 0

    public init() {}

    public mutating func recordComplete(ptsNS: UInt64) {
        hasBuffer = true
        frameSequence &+= 1
        if ptsNS > latestCompleteNS { latestCompleteNS = ptsNS }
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

public enum CapturePipelineState: String, Sendable {
    case idle
    case runningLiveSCK
    case runningFixture
    case pausedPermissionMissing
    case pausedScreenLocked
    case pausedSecureInput
    case pausedWindowLost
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
    private var _warmStreamStartCount: Int = 0
    internal var warmStreamStartCount: Int { stateLock.withLock { _warmStreamStartCount } }
    /// Auto-stop the warm display stream after this many seconds of inactivity so idle CPU & capture indicator stay off.
    public var warmStreamIdleTimeoutSec: Double = 15.0
    /// Lower warm-stream FPS after this many seconds without captures while keeping it warm.
    public var warmStreamRelaxTimeoutSec: Double = 3.0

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

    /// Reads the latest warm `CVPixelBuffer` directly as a downsampled luma grid without encoding JPEG.
    /// Returns `nil` when no warm stream is active for `displayID`.
    public func latestWarmLumaGrid(
        displayID: CGDirectDisplayID,
        columns: Int = 32,
        rows: Int = 18
    ) -> (grid: [UInt8], monotonicNS: UInt64, sequence: UInt64)? {
        guard let stream = stateLock.withLock({ warmStream }),
              stream.matchesDisplay(displayID) else { return nil }
        return stream.latestLumaGrid(columns: columns, rows: rows)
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

    /// Captures a full-display JPEG via a warm per-display `SCStream` with app-level exclusion of our
    /// own process windows and automatic one-shot `SCScreenshotManager` fallback.
    public func captureDisplaySnapshot(
        displayID: CGDirectDisplayID,
        maxSide: Int = 1280,
        keepingOwnWindows: Set<UInt32> = [],
        minFrameNS: UInt64 = 0,
        quality: Double = 0.72
    ) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect) {
        let snap = try await captureDisplayFrame(
            displayID: displayID,
            maxSide: maxSide,
            keepingOwnWindows: keepingOwnWindows,
            minFrameNS: minFrameNS,
            quality: quality
        )
        return (snap.jpegData, snap.width, snap.height, snap.boundsCG)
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

    /// Captures a full `DisplaySnapshot` (JPEG, `CGImage`, 32×18 and 16×16 luma grids, host timestamp)
    /// directly from the warm `SCStream`'s `CVPixelBuffer` off the main actor.
    public func captureDisplayFrame(
        displayID: CGDirectDisplayID,
        maxSide: Int = 1280,
        keepingOwnWindows: Set<UInt32> = [],
        minFrameNS: UInt64 = 0,
        quality: Double = 0.72
    ) async throws -> DisplaySnapshot {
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
                _warmStreamStartCount += 1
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
        let capturedNS = LiveClock.monotonicNanoseconds()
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
        let luma32x18 = FrameChangeDetector.lumaGrid(from: cgImage, columns: 32, rows: 18) ?? []
        let luma16x16 = FrameChangeDetector.lumaGrid(from: cgImage, columns: 16, rows: 16) ?? []
        return DisplaySnapshot(
            jpegData: jpeg,
            cgImage: cgImage,
            width: cgImage.width,
            height: cgImage.height,
            boundsCG: bounds,
            captureMonotonicNS: capturedNS,
            lumaGrid32x18: luma32x18,
            lumaGrid16x16: luma16x16
        )
    }

    private func scheduleWarmStreamTimers() {
        let timeoutSec = warmStreamIdleTimeoutSec
        let relaxSec = warmStreamRelaxTimeoutSec
        let nextIdleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.0, timeoutSec) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.stopWarmStream()
        }
        let nextRelaxTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, relaxSec) * 1_000_000_000))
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
            if state == .idle { state = .runningFixture }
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

/// Holds one persistent `SCStream` for a single display with app-level exclusion of our own windows,
/// zero-copy `CVPixelBuffer` retention, host-clock PTS freshness tracking (including `.idle` confirmations),
/// instant continuation wakeup, and lazy JPEG + `CGImage` + Accelerate luma materialization.
private final class WarmDisplayStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct FrameWaiter {
        let minFrameNS: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct CachedEncodedSnapshot {
        let sequence: UInt64
        let maxSide: Int
        let quality: Double
        let snapshot: DisplaySnapshot
    }

    private let lock = NSLock()
    private let displayID: CGDirectDisplayID
    private let boundsCG: CGRect
    private let width: Int
    private let height: Int
    private let maxSide: Int
    private let excludedIDs: Set<CGWindowID>
    let keepingOwnWindows: Set<UInt32>
    private let effectiveKeptOwn: Set<UInt32>
    let usesAppLevelExclusion: Bool
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "clanker.sck.warm", qos: .userInteractive)
    private var latestBuffer: CVPixelBuffer?
    private var freshness = WarmFrameFreshnessState()
    private var cachedROI: (rect: CGRect, columns: Int, rows: Int, grid: [UInt8])?
    private var cachedEncoded: CachedEncodedSnapshot?
    private var highFrameRate: Bool = true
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
        usesAppLevelExclusion: Bool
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
            usesAppLevelExclusion: usesAppLevelExclusion
        )
        let stream = SCStream(filter: filter, configuration: cfg, delegate: holder)
        holder.stream = stream
        try stream.addStreamOutput(holder, type: .screen, sampleHandlerQueue: holder.queue)
        try await stream.startCapture()
        return holder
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
        // If stream started when our process had zero windows, upgrade once to app-level exclusion
        // the moment any own-process window appears on screen.
        return !hasOwnVisibleWindows()
    }

    func setHighFrameRate(_ boosted: Bool) async {
        let (targetStream, shouldUpdate) = lock.withLock { () -> (SCStream?, Bool) in
            guard !stopped, highFrameRate != boosted else { return (nil, false) }
            highFrameRate = boosted
            return (stream, true)
        }
        guard shouldUpdate, let targetStream else { return }
        let cfg = Self.makeConfiguration(width: width, height: height, highFrameRate: boosted)
        try? await targetStream.updateConfiguration(cfg)
    }

    func boostFrameRateIfNeeded() {
        let needsBoost = lock.withLock { !stopped && !highFrameRate }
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
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            stopped = true
            let list = waiters.values.map(\.continuation)
            waiters.removeAll()
            return list
        }
        for cont in toWake { cont.resume() }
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
            let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
                guard !stopped else { return [] }
                latestBuffer = pb
                cachedROI = nil
                cachedEncoded = nil
                freshness.recordComplete(ptsNS: ptsNS)
                return popSatisfiedWaitersLocked()
            }
            for cont in toWake { cont.resume() }

        case .idle:
            let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
                guard !stopped else { return [] }
                freshness.recordIdle(ptsNS: ptsNS)
                return popSatisfiedWaitersLocked()
            }
            for cont in toWake { cont.resume() }

        case .stopped:
            let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
                stopped = true
                let list = waiters.values.map(\.continuation)
                waiters.removeAll()
                return list
            }
            for cont in toWake { cont.resume() }

        default:
            break
        }
    }

    private func popSatisfiedWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        var readyIDs: [UInt64] = []
        for (id, waiter) in waiters where freshness.isSatisfied(minFrameNS: waiter.minFrameNS) {
            readyIDs.append(id)
        }
        return readyIDs.compactMap { waiters.removeValue(forKey: $0)?.continuation }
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

    func latestLumaGrid(columns: Int, rows: Int) -> (grid: [UInt8], monotonicNS: UInt64, sequence: UInt64)? {
        let state = lock.withLock { (latestBuffer, freshness.latestConfirmedNS, freshness.frameSequence) }
        guard let pb = state.0,
              let grid = FrameChangeDetector.lumaGrid(from: pb, columns: columns, rows: rows) else {
            return nil
        }
        return (grid, state.1, state.2)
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

    func latestSnapshot(minFrameNS: UInt64, waitMS: Int, maxSide: Int, quality: Double) async -> DisplaySnapshot? {
        await waitForFreshness(minFrameNS: minFrameNS, waitMS: waitMS)

        let (pb, seq, confirmedNS, cached) = lock.withLock {
            (latestBuffer, freshness.frameSequence, freshness.latestConfirmedNS, cachedEncoded)
        }
        guard let pb else { return nil }

        if let cached,
           cached.sequence == seq,
           cached.maxSide == maxSide,
           abs(cached.quality - quality) < 0.0001 {
            let s = cached.snapshot
            return DisplaySnapshot(
                jpegData: s.jpegData,
                cgImage: s.cgImage,
                width: s.width,
                height: s.height,
                boundsCG: s.boundsCG,
                captureMonotonicNS: confirmedNS,
                lumaGrid32x18: s.lumaGrid32x18,
                lumaGrid16x16: s.lumaGrid16x16
            )
        }

        guard let encoded = encode(pb, captureNS: confirmedNS, maxSide: maxSide, quality: quality) else {
            return nil
        }
        lock.withLock {
            if !stopped && freshness.frameSequence == seq {
                cachedEncoded = CachedEncodedSnapshot(sequence: seq, maxSide: maxSide, quality: quality, snapshot: encoded)
            }
        }
        return encoded
    }

    private func encode(_ pb: CVPixelBuffer, captureNS: UInt64, maxSide: Int, quality: Double) -> DisplaySnapshot? {
        guard let cgImage = FrameChangeDetector.copyOwnedCGImage(from: pb),
              let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cgImage, maxSide: maxSide, quality: quality)
        else { return nil }
        let luma32x18 = FrameChangeDetector.lumaGrid(from: pb, columns: 32, rows: 18) ?? []
        let luma16x16 = FrameChangeDetector.lumaGrid(from: pb, columns: 16, rows: 16) ?? []
        return DisplaySnapshot(
            jpegData: jpeg,
            cgImage: cgImage,
            width: cgImage.width,
            height: cgImage.height,
            boundsCG: boundsCG,
            captureMonotonicNS: captureNS,
            lumaGrid32x18: luma32x18,
            lumaGrid16x16: luma16x16
        )
    }

    func stop() async {
        let (targetStream, toWake) = lock.withLock { () -> (SCStream?, [CheckedContinuation<Void, Never>]) in
            if stopped { return (nil, []) }
            stopped = true
            latestBuffer = nil
            cachedROI = nil
            cachedEncoded = nil
            let s = stream
            stream = nil
            let list = waiters.values.map(\.continuation)
            waiters.removeAll()
            return (s, list)
        }
        for cont in toWake { cont.resume() }
        try? await targetStream?.stopCapture()
    }

    func stopDetached() {
        Task { await self.stop() }
    }
}

// MARK: - Independent Bounded Audio Stream, VAD & Voice Cue Synthesizer

public struct AudioChunk: Sendable {
    public let sequence: UInt64
    public let captureMonotonicNS: UInt64
    public let sampleRate: Double
    public let pcm16Data: Data
    public let rmsLevel: Float
    public let spectrum8Bands: [Float]
    public let isSpeech: Bool
}

/// Real-time speech activity detector, 85 Hz high-pass front-end, 8-band energy meter, and
/// prosodic turn-end model with adaptive noise floor.
/// A completed utterance commits early once silence passes the turn-end window (`fastEndSilenceMS`),
/// ambiguous or abrupt stops wait `endSilenceMS`, and mid-phrase transcripts hold to `holdSilenceMS`.
public final class VoiceActivityMeter: @unchecked Sendable {
    /// Default fallback end-of-speech silence for ambiguous/abrupt stops.
    public static let defaultEndSilenceMS = 960
    public static let defaultHoldSilenceMS = 1600
    /// Fast end-of-speech silence used when acoustic/prosodic cues confirm a completed turn.
    public static let fastEndSilenceMS = 440
    public static let moderateEndSilenceMS = 540
    /// Minimum sustained voiced duration before raising speech onset (rejects 20–80 ms keyboard/mouse clicks).
    public static let defaultMinOnsetMS = 140
    /// High-pass cutoff (Hz) suppressing DC offset, desk thumps, 50/60 Hz hum, and HVAC rumble.
    public static let highPassCutoffHz: Float = 85.0

    private static let bandFreqs: [Float] = [180, 340, 580, 920, 1400, 2100, 3100, 4400]

    private let lock = NSLock()
    private var smoothedLevel: Float = 0
    private var noiseFloor: Float = 0.012
    private var consecutiveSpeechMS: Double = 0
    /// Clearly voiced time inside the onset run: real speech has some, clicks and fans have none.
    private var onsetVoicedMS: Double = 0
    private var silentMS: Double = 0
    public private(set) var isSpeaking: Bool = false

    // Causal 2nd-order Butterworth 85 Hz high-pass filter state.
    private var hpRate: Double = 0
    private var hpB0: Float = 1
    private var hpB1: Float = 0
    private var hpB2: Float = 0
    private var hpA1: Float = 0
    private var hpA2: Float = 0
    private var hpX1: Float = 0
    private var hpX2: Float = 0
    private var hpY1: Float = 0
    private var hpY2: Float = 0

    // Cached Hann window & Goertzel coefficients for fast zero-trig per-frame analysis.
    private var cachedWindowLength: Int = 0
    private var cachedHannWindow: [Float] = []
    private var cachedGoertzelRate: Double = 0
    private var cachedGoertzelCoeffs: [Float] = []

    // Per-utterance prosodic & cadence state for turn-end estimation.
    private var utteranceVoicedMS: Double = 0
    private var longestInternalPauseMS: Double = 0
    private var recentVoicedRMS: [Float] = []
    private var utteranceF0History: [Float] = []
    private var recentVoicedF0: [Float] = []
    /// Turn-completion probability (0...1) computed at the last turn-end check.
    public private(set) var lastTurnEndProbability: Float = 0

    public var endSilenceMS: Int {
        get { lock.withLock { _endSilenceMS } }
        set { lock.withLock { _endSilenceMS = max(60, newValue) } }
    }
    public var holdSilenceMS: Int {
        get { lock.withLock { _holdSilenceMS } }
        set { lock.withLock { _holdSilenceMS = max(60, newValue) } }
    }
    public var minOnsetMS: Int {
        get { lock.withLock { _minOnsetMS } }
        set { lock.withLock { _minOnsetMS = max(20, newValue) } }
    }
    /// Set from live transcript partials: the words so far stop mid-phrase, so wait for the hold.
    public var transcriptLooksUnfinished: Bool {
        get { lock.withLock { _unfinished } }
        set { lock.withLock { _unfinished = newValue } }
    }
    /// The silence that ended the last turn.
    public private(set) var lastEndSilenceMS: Int = 0
    private var _endSilenceMS: Int
    private var _holdSilenceMS: Int
    private var _minOnsetMS: Int
    private var _unfinished = false

    private let attackCoeff: Float = 0.42
    private let releaseCoeff: Float = 0.14
    private let speakingThresholdMultiplier: Float = 2.6
    private let minSpeakingRMS: Float = 0.032
    private let minHoldRMS: Float = 0.018

    public init(
        endSilenceMS: Int = VoiceActivityMeter.defaultEndSilenceMS,
        holdSilenceMS: Int = VoiceActivityMeter.defaultHoldSilenceMS,
        minOnsetMS: Int = VoiceActivityMeter.defaultMinOnsetMS
    ) {
        _endSilenceMS = max(60, endSilenceMS)
        _holdSilenceMS = max(60, holdSilenceMS)
        _minOnsetMS = max(20, minOnsetMS)
    }

    private func ensureFilterLocked(sampleRate rate: Double) {
        guard rate > 0, rate != hpRate else { return }
        hpRate = rate
        let w0 = 2.0 * Double.pi * Double(Self.highPassCutoffHz) / rate
        let c = cos(w0)
        let s = sin(w0)
        let alpha = s / sqrt(2.0)
        let a0 = 1.0 + alpha
        hpB0 = Float(((1.0 + c) * 0.5) / a0)
        hpB1 = Float(-(1.0 + c) / a0)
        hpB2 = Float(((1.0 + c) * 0.5) / a0)
        hpA1 = Float((-2.0 * c) / a0)
        hpA2 = Float((1.0 - alpha) / a0)
        hpX1 = 0; hpX2 = 0; hpY1 = 0; hpY2 = 0
    }

    private func ensureAnalysisTablesLocked(windowLength n: Int, sampleRate rate: Double) {
        if cachedWindowLength != n {
            cachedWindowLength = n
            if n <= 1 {
                cachedHannWindow = [Float](repeating: 1.0, count: n)
            } else {
                let inv = 2.0 * Float.pi / Float(n - 1)
                // Multiply by 2.0 to compensate Hann coherent gain (0.5).
                cachedHannWindow = (0..<n).map { i in 1.0 - cos(inv * Float(i)) }
            }
        }
        if cachedGoertzelRate != rate {
            cachedGoertzelRate = rate
            let sr = Float(max(1.0, rate))
            cachedGoertzelCoeffs = Self.bandFreqs.map { freq in
                2.0 * cos(2.0 * Float.pi * freq / sr)
            }
        }
    }

    private func highPassLocked(_ samples: [Float], sampleRate rate: Double) -> [Float] {
        ensureFilterLocked(sampleRate: rate)
        var out = [Float](repeating: 0, count: samples.count)
        var x1 = hpX1, x2 = hpX2, y1 = hpY1, y2 = hpY2
        let b0 = hpB0, b1 = hpB1, b2 = hpB2, a1 = hpA1, a2 = hpA2
        samples.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer { output in
                var i = 0
                while i < input.count {
                    let x = input[i]
                    let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                    x2 = x1; x1 = x
                    y2 = y1; y1 = y
                    output[i] = y
                    i += 1
                }
            }
        }
        hpX1 = x1; hpX2 = x2; hpY1 = y1; hpY2 = y2
        return out
    }

    /// Estimates pitch periodicity (0...1) and fundamental frequency (Hz) via normalized
    /// autocorrelation on a decimated frame (~6–8 kHz, 75–550 Hz pitch range).
    private static func estimateVoicing(_ samples: [Float], sampleRate rate: Double) -> (periodicity: Float, f0Hz: Float) {
        let maxWindow = min(samples.count, max(64, Int(rate * 0.025)))
        let startIdx = samples.count - maxWindow
        let dec = rate >= 20_000 ? 4 : 2
        let decCount = maxWindow / dec
        guard decCount >= 16 else { return (0, 0) }
        var decimated = [Float](repeating: 0, count: decCount)
        let invDec = 1.0 / Float(dec)
        for i in 0..<decCount {
            var acc: Float = 0
            let base = startIdx + i * dec
            for j in 0..<dec { acc += samples[base + j] }
            decimated[i] = acc * invDec
        }

        let decRate = rate / Double(dec)
        let minLag = max(2, Int(decRate / 550.0))
        let maxLag = min(decCount - 2, Int(decRate / 75.0))
        guard minLag <= maxLag else { return (0, 0) }

        var cumSq = [Float](repeating: 0, count: decCount + 1)
        for i in 0..<decCount {
            let x = decimated[i]
            cumSq[i + 1] = cumSq[i] + x * x
        }
        guard cumSq[decCount] > 1e-8 else { return (0, 0) }

        var bestR: Float = 0
        var bestLag = 0
        for lag in minLag...maxLag {
            let len = decCount - lag
            let e1 = cumSq[len]
            let e2 = cumSq[decCount] - cumSq[lag]
            let denom = sqrt(e1 * e2)
            guard denom > 1e-8 else { continue }
            let num = decimated.withUnsafeBufferPointer { d in
                var sum: Float = 0
                vDSP_dotpr(d.baseAddress!, 1, d.baseAddress! + lag, 1, &sum, vDSP_Length(len))
                return sum
            }
            let r = num / denom
            if r > bestR {
                bestR = r
                bestLag = lag
            }
        }
        let f0 = bestLag > 0 ? Float(decRate / Double(bestLag)) : 0
        return (max(0, min(1, bestR)), f0)
    }

    private func resetUtteranceProsodyLocked() {
        utteranceVoicedMS = 0
        longestInternalPauseMS = 0
        recentVoicedRMS.removeAll(keepingCapacity: true)
        utteranceF0History.removeAll(keepingCapacity: true)
        recentVoicedF0.removeAll(keepingCapacity: true)
    }

    /// Evaluates prosodic turn-completion probability (0...1) from trailing energy rolloff,
    /// syllable amplitude modulation, final F0 lowering/settling, and sustained utterance substance.
    /// Abrupt mid-vowel stops, unmodulated flat tones, and brief hesitation bursts score low.
    private func evaluateTurnEndProbabilityLocked() -> Float {
        guard utteranceVoicedMS >= 320, recentVoicedRMS.count >= 4, utteranceF0History.count >= 4 else {
            return 0.0
        }
        let peakRMS = recentVoicedRMS.max() ?? 0
        let minRMS = recentVoicedRMS.min() ?? peakRMS
        guard peakRMS > 1e-5 else { return 0.0 }
        let lastRMS = recentVoicedRMS.last ?? peakRMS
        let endRatio = lastRMS / peakRMS
        let rmsSpread = 1.0 - (minRMS / peakRMS)

        let tailCount = min(2, recentVoicedRMS.count)
        let tailMean = recentVoicedRMS.suffix(tailCount).reduce(0, +) / Float(tailCount)
        let bodySlice = recentVoicedRMS.dropLast(tailCount)
        let bodyMean = bodySlice.isEmpty ? peakRMS : bodySlice.reduce(0, +) / Float(bodySlice.count)
        let dropRatio = tailMean / max(bodyMean, 1e-5)

        let sortedF0 = utteranceF0History.sorted()
        let medianF0 = sortedF0[sortedF0.count / 2]
        let tailF0Slice = recentVoicedF0.suffix(min(4, recentVoicedF0.count))
        let tailF0 = tailF0Slice.isEmpty ? medianF0 : tailF0Slice.reduce(0, +) / Float(tailF0Slice.count)
        let f0Ratio = tailF0 / max(medianF0, 1.0)

        // Require clear trailing energy release OR natural syllable modulation with final pitch lowering
        // (handles final plosive bursts like "export" while rejecting abrupt cutoffs and flat test tones).
        let hasSmoothRelease = endRatio <= 0.55 && dropRatio <= 0.76
        let hasModulatedFinalRelease = rmsSpread >= 0.45 && f0Ratio <= 0.85 && utteranceVoicedMS >= 500
        guard hasSmoothRelease || hasModulatedFinalRelease else { return 0.1 }

        var score: Float = 0.0
        // Smooth energy release / syllable modulation
        if endRatio <= 0.25 { score += 0.36 }
        else if endRatio <= 0.42 { score += 0.28 }
        else if endRatio <= 0.58 { score += 0.18 }
        else if rmsSpread >= 0.55 { score += 0.16 }

        // Trailing amplitude rolloff slope
        if dropRatio <= 0.48 { score += 0.26 }
        else if dropRatio <= 0.65 { score += 0.20 }
        else if dropRatio <= 0.78 { score += 0.12 }
        else if rmsSpread >= 0.55 { score += 0.10 }

        // Declarative / final pitch lowering (rising questions still finish when release + length are strong)
        if f0Ratio <= 0.80 { score += 0.24 }
        else if f0Ratio <= 0.92 { score += 0.16 }
        else if f0Ratio <= 1.05 { score += 0.08 }

        // Utterance substance (complete commands vs brief hesitations)
        if utteranceVoicedMS >= 800 { score += 0.18 }
        else if utteranceVoicedMS >= 480 { score += 0.12 }
        else { score += 0.08 }

        return min(1.0, score)
    }

    public func analyze(samples: [Float], sampleRate rate: Double = 24_000) -> (rms: Float, smoothed: Float, bands: [Float], isSpeech: Bool, speechOnset: Bool, speechEnd: Bool) {
        guard !samples.isEmpty else {
            return (0, 0, Array(repeating: 0, count: 8), false, false, false)
        }

        lock.lock()
        defer { lock.unlock() }

        let filtered = highPassLocked(samples, sampleRate: rate)

        // RMS and zero-crossing rate on the 85 Hz high-passed frame.
        var sumSq: Float = 0
        var zeroCrossings = 0
        filtered.withUnsafeBufferPointer { f in
            var prev = f[0], i = 0
            while i < f.count {
                let s = f[i]
                sumSq += s * s
                if (s >= 0) != (prev >= 0) { zeroCrossings += 1 }
                prev = s
                i += 1
            }
        }
        let rms = sqrt(sumSq / Float(filtered.count))
        let zcr = filtered.count > 1 ? Float(zeroCrossings) / Float(filtered.count - 1) : 0

        // Hann-windowed 8-band Goertzel speech spectrum (zero per-sample trig).
        let n = min(filtered.count, 480)
        ensureAnalysisTablesLocked(windowLength: n, sampleRate: rate)
        var windowed = [Float](repeating: 0, count: n)
        vDSP_vmul(filtered, 1, cachedHannWindow, 1, &windowed, 1, vDSP_Length(n))

        var bands = [Float](repeating: 0, count: 8)
        var logPowerSum: Double = 0
        var powerSum: Double = 0
        let invN = 1.0 / Float(max(1, n))
        for bi in 0..<8 {
            let coeff = cachedGoertzelCoeffs[bi]
            var s1: Float = 0
            var s2: Float = 0
            windowed.withUnsafeBufferPointer { w in
                var i = 0
                while i < n {
                    let s0 = w[i] + coeff * s1 - s2
                    s2 = s1
                    s1 = s0
                    i += 1
                }
            }
            let power = max(0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
            let mag = sqrt(power) * invN
            bands[bi] = min(1.0, mag * 6.5)
            let bandPower = Double(mag * mag) + 1e-12
            logPowerSum += log(bandPower)
            powerSum += bandPower
        }
        let spectralFlatness = Float(exp(logPowerSum / 8.0) / max(powerSum / 8.0, 1e-12))
        let peakBand = bands.max() ?? 0
        let (periodicity, f0Hz): (Float, Float) = rms >= minHoldRMS * 0.85
            ? Self.estimateVoicing(filtered, sampleRate: rate)
            : (0, 0)

        let coeff = rms > smoothedLevel ? attackCoeff : releaseCoeff
        smoothedLevel = smoothedLevel + coeff * (rms - smoothedLevel)

        let chunkMS = Double(samples.count) / rate * 1000
        let onsetCutoff = max(minSpeakingRMS, noiseFloor * speakingThresholdMultiplier)
        let holdCutoff = max(minHoldRMS, noiseFloor * 1.9)

        // Onset needs sustained speech-band energy that isn't hiss; a real voice has consonants and
        // breathy frames, so only some of the run must be clearly voiced (counted in `onsetVoicedMS`).
        let frameSupportsOnset = rms >= onsetCutoff
            && peakBand >= 0.06
            && spectralFlatness <= 0.35
        let frameIsVoiced = periodicity >= 0.52 && spectralFlatness <= 0.22 && zcr <= 0.28

        // Hold during active speech keeps soft trailing consonants/fricatives attached to the utterance.
        let frameSupportsHold = rms >= holdCutoff
            && (peakBand >= 0.08 || (zcr > 0.18 && rms >= max(0.024, noiseFloor * 2.4)))
            && (spectralFlatness <= 0.35 || periodicity >= 0.45)

        let frameIsSpeech = isSpeaking ? frameSupportsHold : frameSupportsOnset

        let wasSpeaking = isSpeaking
        if frameIsSpeech {
            if isSpeaking, silentMS > 0 {
                longestInternalPauseMS = max(longestInternalPauseMS, silentMS)
            }
            consecutiveSpeechMS += chunkMS
            if frameIsVoiced { onsetVoicedMS += chunkMS }
            silentMS = 0
            noiseFloor = noiseFloor * 0.995 + min(rms, noiseFloor * 1.5) * 0.005

            // Accumulate prosodic envelope & pitch history for active or onset-building speech.
            utteranceVoicedMS += chunkMS
            recentVoicedRMS.append(rms)
            if recentVoicedRMS.count > 16 { recentVoicedRMS.removeFirst() }
            if periodicity >= 0.52 && f0Hz >= 75 && f0Hz <= 500 {
                recentVoicedF0.append(f0Hz)
                if recentVoicedF0.count > 6 { recentVoicedF0.removeFirst() }
                if utteranceF0History.count < 120 {
                    utteranceF0History.append(f0Hz)
                } else {
                    utteranceF0History.removeFirst()
                    utteranceF0History.append(f0Hz)
                }
            }

            if consecutiveSpeechMS >= Double(_minOnsetMS) && (isSpeaking || onsetVoicedMS >= Double(_minOnsetMS) * 0.4) {
                // A new utterance starts with no hold left over from the last transcript.
                if !isSpeaking { _unfinished = false }
                isSpeaking = true
            }
        } else {
            silentMS += chunkMS
            consecutiveSpeechMS = 0
            onsetVoicedMS = 0
            if !isSpeaking {
                resetUtteranceProsodyLocked()
                // Adapt faster downward, steadily upward so continuous fans/hum settle into the floor.
                // Upward only by a bounded step, so a loud word that missed onset can't lift the floor over the voice.
                let adapted = rms < noiseFloor
                    ? noiseFloor * 0.85 + rms * 0.15
                    : noiseFloor * 0.94 + min(rms, noiseFloor * 1.5) * 0.06
                noiseFloor = max(0.004, min(0.12, adapted))
            } else {
                noiseFloor = max(0.004, noiseFloor * 0.97 + min(rms, noiseFloor * 1.5) * 0.03)
                let needed: Int
                if _unfinished {
                    needed = max(_endSilenceMS, _holdSilenceMS)
                    lastTurnEndProbability = 0
                } else if _endSilenceMS <= Self.fastEndSilenceMS {
                    needed = _endSilenceMS
                    lastTurnEndProbability = 1
                } else {
                    let pComplete = evaluateTurnEndProbabilityLocked()
                    lastTurnEndProbability = pComplete
                    if pComplete >= 0.60 {
                        let baseFast = pComplete >= 0.75 ? Self.fastEndSilenceMS : Self.moderateEndSilenceMS
                        let cadenceFloor = longestInternalPauseMS > 0 ? Int(longestInternalPauseMS.rounded()) + 200 : 0
                        needed = min(_endSilenceMS, max(baseFast, cadenceFloor))
                    } else {
                        needed = _endSilenceMS
                    }
                }
                if silentMS >= Double(needed) {
                    isSpeaking = false
                    lastEndSilenceMS = needed
                    _unfinished = false
                    resetUtteranceProsodyLocked()
                }
            }
        }

        let normalizedMeter = min(1.0, smoothedLevel * 5.2)
        return (rms, normalizedMeter, bands, isSpeaking, !wasSpeaking && isSpeaking, wasSpeaking && !isSpeaking)
    }
}

/// Bounded ordered audio ring buffer completely decoupled from screen video capture.
public final class BoundedAudioQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [AudioChunk] = []
    private let maxChunks: Int
    public private(set) var droppedChunks: UInt64 = 0

    public init(maxChunks: Int = 400) { // 400 * 20ms = 8.0 seconds window
        self.maxChunks = max(16, maxChunks)
    }

    public func enqueue(_ chunk: AudioChunk) {
        lock.lock()
        if chunks.count >= maxChunks {
            chunks.removeFirst()
            droppedChunks += 1
        }
        chunks.append(chunk)
        lock.unlock()
    }

    public func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return chunks.count
    }

    public func clear() {
        lock.lock()
        chunks.removeAll()
        lock.unlock()
    }
}

/// Original synthesized UI voice chimes (zero external copyrighted audio assets).
public final class VoiceCueSynthesizer: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    public init() {}

    public func playCue(isStart: Bool) {
        let sampleRate = 48_000.0
        let duration = isStart ? 0.14 : 0.16
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return }
        buffer.frameLength = frameCount

        let f0: Double = isStart ? 523.25 : 659.25 // C5 -> E5 on start, E5 -> C5 on end
        let f1: Double = isStart ? 659.25 : 493.88
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                let t = Double(i) / sampleRate
                let u = t / duration
                let freq = f0 + (f1 - f0) * min(1.0, u * 1.35)
                let env = sin(Double.pi * min(1.0, u)) * exp(-u * 2.2)
                channel[i] = Float(0.14 * env * sin(2.0 * Double.pi * freq * t))
            }
        }

        let audioEngine = engine ?? AVAudioEngine()
        let node = player ?? AVAudioPlayerNode()
        if engine == nil {
            audioEngine.attach(node)
            audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
            engine = audioEngine
            player = node
        }
        do {
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            node.stop()
            node.scheduleBuffer(buffer, at: nil, options: [])
            node.play()
        } catch {
            // Audio output unavailable (e.g. headless CI) — fail silently.
        }
    }
}

/// Independent microphone capture & voice state pipeline.
public final class AudioVoicePipeline: @unchecked Sendable {
    public let queue: BoundedAudioQueue
    public let meter = VoiceActivityMeter()
    private let cueSynth = VoiceCueSynthesizer()
    private let lock = NSLock()

    public private(set) var voiceState: VoiceState = .off
    public private(set) var currentLevel: Float = 0
    public private(set) var currentBands: [Float] = Array(repeating: 0, count: 8)
    private var engine: AVAudioEngine?
    private var sequence: UInt64 = 0

    public var onAudioChunk: (@Sendable (AudioChunk, Bool) -> Void)?
    public var onSpeechEnd: (@Sendable (UInt64) -> Void)?
    public var onMeterUpdate: (@Sendable (Float, [Float], Bool) -> Void)?

    public init(audioWindowSeconds: Double = 8.0) {
        self.queue = BoundedAudioQueue(maxChunks: max(32, Int(audioWindowSeconds / 0.02)))
    }

    public func startMicrophone(playCue: Bool = true) throws {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        guard auth == .authorized else {
            lock.withLock { voiceState = .unavailable }
            return
        }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 else {
            lock.withLock { voiceState = .unavailable }
            return
        }

        lock.withLock { voiceState = .starting }
        let bufferSize = AVAudioFrameCount(hwFormat.sampleRate * 0.02) // ~20ms packets
        // Transcription expects 24 kHz mono; the microphone usually runs at 48 kHz.
        guard let converter = AVAudioConverter(from: hwFormat, to: Self.speechFormat) else {
            lock.withLock { voiceState = .unavailable }
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let samples = Self.convert(buffer, with: converter)
            // macOS delivers taps in 100 ms or longer buffers; 20 ms slices keep the end-of-speech timer fine-grained.
            for start in stride(from: 0, to: samples.count, by: 480) {
                self.ingestFloatSamples(Array(samples[start..<min(samples.count, start + 480)]), sampleRate: Self.speechFormat.sampleRate)
            }
        }

        try audioEngine.start()
        lock.withLock {
            self.engine = audioEngine
            self.voiceState = .listening
        }
        if playCue { cueSynth.playCue(isStart: true) }
    }

    /// Muted, the microphone keeps running but only silence goes out, so nothing can interrupt the model.
    private var playingReply = false
    func setPlayingReply(_ value: Bool) { lock.withLock { playingReply = value } }

    public func setMuted(_ muted: Bool) {
        lock.withLock {
            if muted, voiceState == .listening { voiceState = .muted }
            if !muted, voiceState == .muted { voiceState = .listening }
        }
    }

    public func stopMicrophone(playCue: Bool = true) {
        let activeEngine = lock.withLock { () -> AVAudioEngine? in
            let e = engine
            engine = nil
            voiceState = .off
            currentLevel = 0
            currentBands = Array(repeating: 0, count: 8)
            return e
        }
        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
            if playCue { cueSynth.playCue(isStart: false) }
        }
    }

    /// The format every audio chunk uses: 24 kHz mono float, sent on as PCM16.
    public static let speechFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    /// Resamples and downmixes one microphone buffer to `speechFormat`.
    public static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float] {
        let ratio = speechFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
    }

    /// Feeds PCM float samples (either from live AVAudioEngine tap or synthetic offline rehearsal tests).
    @discardableResult
    public func ingestFloatSamples(_ samples: [Float], sampleRate: Double = 24_000.0) -> AudioChunk {
        let isMuted = lock.withLock { voiceState == .muted || playingReply }
        let effective = isMuted ? Array(repeating: Float(0), count: samples.count) : samples
        let analysis = meter.analyze(samples: effective, sampleRate: sampleRate)

        var pcm16 = Data(capacity: effective.count * 2)
        for s in effective {
            let clamped = max(-1.0, min(1.0, s))
            var int16 = Int16(clamped * 32_767.0).littleEndian
            withUnsafeBytes(of: &int16) { pcm16.append(contentsOf: $0) }
        }

        let seq = lock.withLock { () -> UInt64 in
            sequence += 1
            currentLevel = analysis.smoothed
            currentBands = analysis.bands
            return sequence
        }

        let chunk = AudioChunk(
            sequence: seq,
            captureMonotonicNS: LiveClock.monotonicNanoseconds(),
            sampleRate: sampleRate,
            pcm16Data: pcm16,
            rmsLevel: analysis.rms,
            spectrum8Bands: analysis.bands,
            isSpeech: analysis.isSpeech
        )
        queue.enqueue(chunk)
        onMeterUpdate?(analysis.smoothed, analysis.bands, analysis.isSpeech)
        onAudioChunk?(chunk, analysis.speechOnset)
        if analysis.speechEnd {
            onSpeechEnd?(chunk.captureMonotonicNS)
        }
        return chunk
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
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

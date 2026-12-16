import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import ApplicationServices
import VideoToolbox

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

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let cropPx = CGRect(
            x: floor(clampedX * imgW),
            y: floor(clampedY * imgH),
            width: max(1, ceil(clampedW * imgW)),
            height: max(1, ceil(clampedH * imgH))
        ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))

        guard let cropped = cgImage.cropping(to: cropPx) else { return nil }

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
    /// Auto-stop the warm display stream after this many seconds of inactivity so idle CPU & capture indicator stay off.
    public var warmStreamIdleTimeoutSec: Double = 15.0

    public init(sharedApplicationID: String? = nil, excludedApplicationIDs: [String] = []) {
        self.excludedApplicationIDs = excludedApplicationIDs
        self.sharedApplicationID = sharedApplicationID
        super.init()
        registerScreenLockObservers()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        streamIdleTask?.cancel()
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

    public func setExcludedWindowNumbers(_ windowNumbers: Set<CGWindowID>) {
        let changed: Bool = stateLock.withLock {
            if excludedWindowNumbers == windowNumbers { return false }
            excludedWindowNumbers = windowNumbers
            return true
        }
        if changed {
            // Force filter refresh on next capture so newly opened widgets/overlays stay excluded.
            let stale = stateLock.withLock { () -> WarmDisplayStream? in
                let s = warmStream
                warmStream = nil
                return s
            }
            stale?.stopDetached()
        }
    }

    public var currentExcludedWindowNumbers: Set<CGWindowID> {
        stateLock.withLock { excludedWindowNumbers }
    }

    static func includes(_ owner: String?, in app: String, frame: CGRect, display: CGRect, excluded: Bool) -> Bool {
        !excluded && owner == app && !app.isEmpty && !frame.isEmpty && display.intersects(frame)
    }

    /// Captures a full-display JPEG via a warm per-display `SCStream` (~10–30 ms after first frame) with
    /// automatic one-shot `SCScreenshotManager` fallback. Every window our process owns (composer,
    /// overlays, ink, widgets) is left out except `keepingOwnWindows` (practice surfaces).
    /// When `minFrameNS` is set (e.g. right after an action), waits briefly (up to 70 ms) for a fresh
    /// post-action frame before encoding.
    public func captureDisplaySnapshot(
        displayID: CGDirectDisplayID,
        maxSide: Int = 1280,
        keepingOwnWindows: Set<UInt32> = [],
        minFrameNS: UInt64 = 0,
        quality: Double = 0.72
    ) async throws -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect) {
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "ScreenCapturePipeline", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission not granted"])
        }
        let excludedIDs = stateLock.withLock { excludedWindowNumbers }

        // Fast path: reuse warm SCStream for this exact display + exclusion set.
        if !restricted, let existing = stateLock.withLock({ warmStream }),
           existing.matches(displayID: displayID, maxSide: maxSide, excludedIDs: excludedIDs, keepingOwnWindows: keepingOwnWindows) {
            scheduleWarmStreamIdleStop()
            if let hit = await existing.latestJPEG(minFrameNS: minFrameNS, waitMS: minFrameNS > 0 ? 70 : 120, maxSide: maxSide, quality: quality) {
                return hit
            }
        }

        // Start (or switch) a warm SCStream for this display so subsequent steps take ~15 ms instead of ~230 ms.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "ScreenCapturePipeline", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) not found"])
        }
        let filter: SCContentFilter
        var sharedWindowIDs = Set<CGWindowID>()
        var group = CGRect.null
        if restricted {
            let visible = Self.visibleWindows()
            // Freeze a positive list for this one shot. Windows created later and
            // windows without an identifiable owner are never part of this frame.
            let included = content.windows.filter { window in
                guard window.isOnScreen, visible.contains(window.windowID), let owner = window.owningApplication,
                      !owner.bundleIdentifier.isEmpty, !excludes(owner.bundleIdentifier),
                      owner.processID != ProcessInfo.processInfo.processIdentifier || keepingOwnWindows.contains(window.windowID)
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
        } else {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let excluded = content.windows.filter {
                excludedIDs.contains($0.windowID)
                    || ($0.owningApplication?.processID == ownPID && !keepingOwnWindows.contains($0.windowID))
            }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        }
        let bounds = display.frame
        let scale = min(1.0, CGFloat(maxSide) / max(1.0, max(bounds.width, bounds.height)))
        let outW = max(64, Int(bounds.width * scale) & ~1)
        let outH = max(64, Int(bounds.height * scale) & ~1)

        if !restricted, let started = try? await WarmDisplayStream.start(
            displayID: display.displayID,
            boundsCG: bounds,
            width: outW,
            height: outH,
            maxSide: maxSide,
            excludedIDs: excludedIDs,
            keepingOwnWindows: keepingOwnWindows,
            filter: filter
        ) {
            let old = stateLock.withLock { () -> WarmDisplayStream? in
                let prev = warmStream
                warmStream = started
                return prev
            }
            old?.stopDetached()
            scheduleWarmStreamIdleStop()
            if let hit = await started.latestJPEG(minFrameNS: minFrameNS, waitMS: 220, maxSide: maxSide, quality: quality) {
                return hit
            }
        }

        // Reliable one-shot fallback if stream startup didn't yield a frame yet.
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
        var cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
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

    private func scheduleWarmStreamIdleStop() {
        let timeoutSec = warmStreamIdleTimeoutSec
        let nextTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.0, timeoutSec) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.stopWarmStream()
        }
        let old = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = streamIdleTask
            streamIdleTask = nextTask
            return prev
        }
        old?.cancel()
    }

    /// Stops any warm `SCStream` immediately (called on Stop, idle timeout, or screen lock).
    public func stopWarmStream() async {
        let (stream, timer) = stateLock.withLock { () -> (WarmDisplayStream?, Task<Void, Never>?) in
            let s = warmStream
            let t = streamIdleTask
            warmStream = nil
            streamIdleTask = nil
            return (s, t)
        }
        timer?.cancel()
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

/// Holds one active 30 fps `SCStream` for a single display, keeping only the latest `CVPixelBuffer`
/// in memory and encoding JPEG lazily on demand (~10–20 ms instead of ~230 ms cold one-shot capture).
private final class WarmDisplayStream: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let displayID: CGDirectDisplayID
    private let boundsCG: CGRect
    private let maxSide: Int
    private let excludedIDs: Set<CGWindowID>
    private let keepingOwnWindows: Set<UInt32>
    private let stream: SCStream
    private let queue = DispatchQueue(label: "computah-live.sck.warm", qos: .userInteractive)
    private var latestBuffer: CVPixelBuffer?
    private var latestNS: UInt64 = 0
    private var stopped = false

    private init(
        displayID: CGDirectDisplayID,
        boundsCG: CGRect,
        maxSide: Int,
        excludedIDs: Set<CGWindowID>,
        keepingOwnWindows: Set<UInt32>,
        stream: SCStream
    ) {
        self.displayID = displayID
        self.boundsCG = boundsCG
        self.maxSide = maxSide
        self.excludedIDs = excludedIDs
        self.keepingOwnWindows = keepingOwnWindows
        self.stream = stream
        super.init()
    }

    static func start(
        displayID: CGDirectDisplayID,
        boundsCG: CGRect,
        width: Int,
        height: Int,
        maxSide: Int,
        excludedIDs: Set<CGWindowID>,
        keepingOwnWindows: Set<UInt32>,
        filter: SCContentFilter
    ) async throws -> WarmDisplayStream {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.queueDepth = 2

        let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        let holder = WarmDisplayStream(
            displayID: displayID,
            boundsCG: boundsCG,
            maxSide: maxSide,
            excludedIDs: excludedIDs,
            keepingOwnWindows: keepingOwnWindows,
            stream: stream
        )
        try stream.addStreamOutput(holder, type: .screen, sampleHandlerQueue: holder.queue)
        try await stream.startCapture()
        return holder
    }

    func matches(displayID: CGDirectDisplayID, maxSide: Int, excludedIDs: Set<CGWindowID>, keepingOwnWindows: Set<UInt32>) -> Bool {
        lock.withLock { !stopped }
            && self.displayID == displayID
            && self.maxSide == maxSide
            && self.excludedIDs == excludedIDs
            && self.keepingOwnWindows == keepingOwnWindows
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = LiveClock.monotonicNanoseconds()
        lock.withLock {
            latestBuffer = pb
            latestNS = now
        }
    }

    func latestJPEG(minFrameNS: UInt64, waitMS: Int, maxSide: Int, quality: Double) async -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)? {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(max(0, waitMS)) * 1_000_000
        while true {
            let (pb, ts) = lock.withLock { (latestBuffer, latestNS) }
            if let pb, ts >= minFrameNS {
                return encode(pb, maxSide: maxSide, quality: quality)
            }
            if LiveClock.monotonicNanoseconds() >= deadline {
                if let pb { return encode(pb, maxSide: maxSide, quality: quality) }
                return nil
            }
            try? await Task.sleep(nanoseconds: 4_000_000)
        }
    }

    private func encode(_ pb: CVPixelBuffer, maxSide: Int, quality: Double) -> (jpegData: Data, width: Int, height: Int, boundsCG: CGRect)? {
        var cgImg: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cgImg)
        guard status == noErr, let cgImage = cgImg,
              let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cgImage, maxSide: maxSide, quality: quality)
        else { return nil }
        return (jpeg, cgImage.width, cgImage.height, boundsCG)
    }

    func stop() async {
        let shouldStop = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            latestBuffer = nil
            return true
        }
        guard shouldStop else { return }
        try? await stream.stopCapture()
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

/// Real-time speech activity detector & 8-band energy meter with adaptive noise floor.
/// A turn ends after `endSilenceMS` of silence, or `holdSilenceMS` while the live transcript ends mid-phrase.
public final class VoiceActivityMeter: @unchecked Sendable {
    /// Human-paced end-of-speech silence: lets the user pause mid-sentence to think without being cut off,
    /// while `defaultHoldSilenceMS` waits longer whenever the partial transcript stops mid-phrase.
    public static let defaultEndSilenceMS = 960
    public static let defaultHoldSilenceMS = 1600
    /// Minimum sustained voiced duration before raising speech onset (rejects 20–80 ms keyboard/mouse clicks).
    public static let defaultMinOnsetMS = 140

    private let lock = NSLock()
    private var smoothedLevel: Float = 0
    private var noiseFloor: Float = 0.012
    private var consecutiveSpeechMS: Double = 0
    private var silentMS: Double = 0
    public private(set) var isSpeaking: Bool = false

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

    public init(
        endSilenceMS: Int = VoiceActivityMeter.defaultEndSilenceMS,
        holdSilenceMS: Int = VoiceActivityMeter.defaultHoldSilenceMS,
        minOnsetMS: Int = VoiceActivityMeter.defaultMinOnsetMS
    ) {
        _endSilenceMS = max(60, endSilenceMS)
        _holdSilenceMS = max(60, holdSilenceMS)
        _minOnsetMS = max(20, minOnsetMS)
    }

    public func analyze(samples: [Float], sampleRate rate: Double = 24_000) -> (rms: Float, smoothed: Float, bands: [Float], isSpeech: Bool, speechOnset: Bool, speechEnd: Bool) {
        guard !samples.isEmpty else {
            return (0, 0, Array(repeating: 0, count: 8), false, false, false)
        }

        // Compute RMS
        var sumSq: Float = 0
        for s in samples { sumSq += s * s }
        let rms = sqrt(sumSq / Float(samples.count))

        // Compute 8 coarse speech-range energy bands via Goertzel-style cosine/sine correlations
        let bandFreqs: [Float] = [180, 340, 580, 920, 1400, 2100, 3100, 4400]
        let sampleRate: Float = 24_000.0
        let n = min(samples.count, 256)
        var bands = [Float](repeating: 0, count: 8)
        for (bi, freq) in bandFreqs.enumerated() {
            let omega = 2.0 * Float.pi * freq / sampleRate
            var real: Float = 0
            var imag: Float = 0
            for i in 0..<n {
                let angle = omega * Float(i)
                real += samples[i] * cos(angle)
                imag += samples[i] * sin(angle)
            }
            let mag = sqrt(real * real + imag * imag) / Float(max(1, n))
            bands[bi] = min(1.0, mag * 6.5)
        }

        lock.lock()
        defer { lock.unlock() }

        let coeff = rms > smoothedLevel ? attackCoeff : releaseCoeff
        smoothedLevel = smoothedLevel + coeff * (rms - smoothedLevel)

        let chunkMS = Double(samples.count) / rate * 1000
        let speechCutoff = max(minSpeakingRMS, noiseFloor * speakingThresholdMultiplier)
        let peakBand = bands.max() ?? 0
        let frameIsSpeech = rms >= speechCutoff && peakBand >= 0.12

        let wasSpeaking = isSpeaking
        if frameIsSpeech {
            consecutiveSpeechMS += chunkMS
            silentMS = 0
            noiseFloor = noiseFloor * 0.995 + min(rms, noiseFloor * 1.5) * 0.005
            if consecutiveSpeechMS >= Double(_minOnsetMS) {
                // A new utterance starts with no hold left over from the last transcript.
                if !isSpeaking { _unfinished = false }
                isSpeaking = true
            }
        } else {
            silentMS += chunkMS
            consecutiveSpeechMS = 0
            noiseFloor = max(0.004, noiseFloor * 0.96 + rms * 0.04)
            let needed = _unfinished ? max(_endSilenceMS, _holdSilenceMS) : _endSilenceMS
            if isSpeaking && silentMS >= Double(needed) {
                isSpeaking = false
                lastEndSilenceMS = needed
                _unfinished = false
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

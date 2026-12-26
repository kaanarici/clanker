import AppKit
import CoreGraphics
import Foundation

// MARK: - WindowServer Snapshot, Live-State Fingerprint & Display Reconfig Registry

public struct WindowServerWindowRecord: Equatable, Sendable {
    public let windowID: UInt64
    public let pid: UInt32
    public let layer: Int32
    public let onScreen: Bool
    public let alpha: Double
    public let bounds: CGRect
    public let title: String
    public let ownerName: String

    public init(
        windowID: UInt64,
        pid: UInt32,
        layer: Int32,
        onScreen: Bool,
        alpha: Double,
        bounds: CGRect,
        title: String,
        ownerName: String = ""
    ) {
        self.windowID = windowID
        self.pid = pid
        self.layer = layer
        self.onScreen = onScreen
        self.alpha = alpha
        self.bounds = bounds
        self.title = title
        self.ownerName = ownerName
    }
}

/// Shared CoreGraphics WindowServer query layer using direct `CFDictionaryGetValue` reads
/// so callers never allocate bridged `[[String: Any]]` copies or duplicate dictionary parsing.
public enum WindowServer {
    public static func windows(
        options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements],
        relativeTo windowID: CGWindowID = kCGNullWindowID,
        layerRange: ClosedRange<Int32>? = nil
    ) -> [WindowServerWindowRecord] {
        guard let arr = CGWindowListCopyWindowInfo(options, windowID) else { return [] }
        return records(from: arr, layerRange: layerRange, defaultOnScreen: options.contains(.optionOnScreenOnly))
    }

    public static func window(id: CGWindowID) -> WindowServerWindowRecord? {
        guard id != 0 else { return nil }
        return windows(options: .optionIncludingWindow, relativeTo: id).first
    }

    static func records(
        from arr: CFArray,
        layerRange: ClosedRange<Int32>? = nil,
        defaultOnScreen: Bool = false,
        includeOwnerName: Bool = true
    ) -> [WindowServerWindowRecord] {
        func value(_ dict: CFDictionary, _ key: CFString) -> UnsafeRawPointer? {
            CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque())
        }
        func number<T: BitwiseCopyable>(_ dict: CFDictionary, _ key: CFString, _ type: CFNumberType, _ fallback: T) -> T {
            var out = fallback
            if let v = value(dict, key) { CFNumberGetValue(unsafeBitCast(v, to: CFNumber.self), type, &out) }
            return out
        }
        return (0..<CFArrayGetCount(arr)).compactMap { i in
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, i), to: CFDictionary.self)
            let layer = number(dict, kCGWindowLayer, .sInt32Type, Int32(-1))
            if let layerRange, !layerRange.contains(layer) { return nil }
            var rect = CGRect.zero
            if let v = value(dict, kCGWindowBounds) {
                CGRectMakeWithDictionaryRepresentation(unsafeBitCast(v, to: CFDictionary.self), &rect)
            }
            return WindowServerWindowRecord(
                windowID: UInt64(bitPattern: number(dict, kCGWindowNumber, .sInt64Type, Int64(0))),
                pid: UInt32(bitPattern: number(dict, kCGWindowOwnerPID, .sInt32Type, Int32(0))),
                layer: layer,
                onScreen: value(dict, kCGWindowIsOnscreen).map { CFBooleanGetValue(unsafeBitCast($0, to: CFBoolean.self)) } ?? defaultOnScreen,
                alpha: number(dict, kCGWindowAlpha, .doubleType, 1.0),
                bounds: rect,
                title: value(dict, kCGWindowName).map { unsafeBitCast($0, to: CFString.self) as String } ?? "",
                ownerName: includeOwnerName ? (value(dict, kCGWindowOwnerName).map { unsafeBitCast($0, to: CFString.self) as String } ?? "") : ""
            )
        }
    }
}

/// Fast (~1-2 ms) WindowServer state fingerprint covering every standard/panel window (`layer 0...20`)
/// across Spaces, so closed, moved, resized, opened, reordered, or retitled windows never hit a stale cache.
public enum WindowServerStateFingerprint {
    private static let fnvOffset: UInt64 = 14_695_981_039_346_656_037
    private static let fnvPrime: UInt64 = 1_099_511_628_211

    @inline(__always)
    private static func mix(_ h: inout UInt64, _ value: UInt64) {
        h ^= value
        h &*= fnvPrime
    }

    public static func compute(records: [WindowServerWindowRecord], frontmostPID: UInt32?) -> UInt64 {
        var h = fnvOffset
        mix(&h, UInt64(frontmostPID ?? 0))
        mix(&h, UInt64(records.count))
        for r in records {
            if r.layer < 0 || r.layer > 20 { continue }
            mix(&h, r.windowID)
            mix(&h, UInt64(r.pid))
            mix(&h, UInt64(UInt32(bitPattern: r.layer)))
            mix(&h, r.onScreen ? 1 : 0)
            mix(&h, (r.alpha * 1000.0).rounded().bitPattern)
            mix(&h, Double(r.bounds.origin.x).bitPattern)
            mix(&h, Double(r.bounds.origin.y).bitPattern)
            mix(&h, Double(r.bounds.size.width).bitPattern)
            mix(&h, Double(r.bounds.size.height).bitPattern)
            mix(&h, UInt64(r.title.utf16.count))
            for unit in r.title.utf16.prefix(128) {
                mix(&h, UInt64(unit))
            }
        }
        return h
    }

    public static func liveFingerprint() -> UInt64? {
        guard let arr = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) else {
            return nil
        }
        let front = NSWorkspace.shared.frontmostApplication?.pid
        return compute(records: records(from: arr), frontmostPID: front)
    }

    /// The standard and panel windows in a WindowServer list.
    static func records(from arr: CFArray) -> [WindowServerWindowRecord] {
        WindowServer.records(from: arr, layerRange: 0...20, defaultOnScreen: false, includeOwnerName: false)
    }
}

final class DisplayReconfigRegistry: @unchecked Sendable {
    static let shared = DisplayReconfigRegistry()
    private let lock = NSLock()
    private var registered = false
    private var nextID: UInt64 = 1
    private var listeners: [UInt64: @Sendable () -> Void] = [:]

    func add(_ handler: @escaping @Sendable () -> Void) -> UInt64 {
        lock.withLock {
            if !registered {
                CGDisplayRegisterReconfigurationCallback(displayReconfigTrampoline, nil)
                registered = true
            }
            let id = nextID
            nextID += 1
            listeners[id] = handler
            return id
        }
    }

    func remove(_ id: UInt64) {
        lock.withLock { _ = listeners.removeValue(forKey: id) }
    }

    fileprivate func notifyAll() {
        let handlers = lock.withLock { Array(listeners.values) }
        for h in handlers { h() }
    }
}

private func displayReconfigTrampoline(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    if !flags.contains(.beginConfigurationFlag) {
        DisplayReconfigRegistry.shared.notifyAll()
    }
}

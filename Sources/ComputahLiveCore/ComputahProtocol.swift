import AppKit
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Wire Types (matches crates/computah/src/protocol.rs & receipt.rs v1)

public struct ComputahRect: Equatable, Codable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public init(cgRect: CGRect) {
        self.init(x: Double(cgRect.origin.x), y: Double(cgRect.origin.y), width: Double(cgRect.width), height: Double(cgRect.height))
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var center: CGPoint { CGPoint(x: x + width * 0.5, y: y + height * 0.5) }
    public var area: Double { max(0, width) * max(0, height) }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= x + width && py >= y && py <= y + height
    }

    public func intersection(_ other: ComputahRect) -> ComputahRect? {
        guard width > 0, height > 0, other.width > 0, other.height > 0 else { return nil }
        let x1 = max(x, other.x), y1 = max(y, other.y)
        let x2 = min(x + width, other.x + other.width), y2 = min(y + height, other.y + other.height)
        return (x2 > x1 && y2 > y1) ? ComputahRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1) : nil
    }
}

/// Matches `window_id_wire` in `protocol.rs`: accepts JSON integer or decimal string, encodes >= 2^53 as string.
public enum ComputahWindowIDWire {
    public static let maxSafeInteger: UInt64 = 1 << 53

    public static func decode<K: CodingKey>(from c: KeyedDecodingContainer<K>, forKey key: K) throws -> UInt64 {
        if let n = try? c.decode(UInt64.self, forKey: key) { return n }
        let s = try c.decode(String.self, forKey: key)
        guard let n = UInt64(s) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "Invalid window_id: \(s)")
        }
        return n
    }

    public static func decodeOptional<K: CodingKey>(from c: KeyedDecodingContainer<K>, forKey key: K) throws -> UInt64? {
        guard c.contains(key), (try? c.decodeNil(forKey: key)) != true else { return nil }
        return try decode(from: c, forKey: key)
    }

    public static func encode<K: CodingKey>(_ value: UInt64, to c: inout KeyedEncodingContainer<K>, forKey key: K) throws {
        if value < maxSafeInteger { try c.encode(value, forKey: key) } else { try c.encode(String(value), forKey: key) }
    }

    public static func jsonValue(_ value: UInt64) -> Any {
        value < maxSafeInteger ? NSNumber(value: value) : String(value)
    }
}

public enum ComputahDeliveryMode: String, Equatable, Codable, Sendable {
    case background, foreground
}

public enum ComputahObserveSurface: String, Equatable, Codable, Sendable {
    case window, focused, menubar, menu, sheet, popover, alert
}

public struct ComputahPermissionStatus: Equatable, Codable, Sendable {
    public let accessibilityTrusted: Bool
    public let screenRecordingTrusted: Bool
    public let inputMonitoringTrusted: Bool
    public let screenLocked: Bool
    public let secureInputActive: Bool
    public let responsibleSelf: Bool

    enum CodingKeys: String, CodingKey {
        case accessibilityTrusted = "accessibility_trusted"
        case screenRecordingTrusted = "screen_recording_trusted"
        case inputMonitoringTrusted = "input_monitoring_trusted"
        case screenLocked = "screen_locked"
        case secureInputActive = "secure_input_active"
        case responsibleSelf = "responsible_self"
    }

    public init(
        accessibilityTrusted: Bool = false,
        screenRecordingTrusted: Bool = false,
        inputMonitoringTrusted: Bool = false,
        screenLocked: Bool = false,
        secureInputActive: Bool = false,
        responsibleSelf: Bool = false
    ) {
        self.accessibilityTrusted = accessibilityTrusted
        self.screenRecordingTrusted = screenRecordingTrusted
        self.inputMonitoringTrusted = inputMonitoringTrusted
        self.screenLocked = screenLocked
        self.secureInputActive = secureInputActive
        self.responsibleSelf = responsibleSelf
    }
}

public struct ComputahHealthReport: Equatable, Codable, Sendable {
    public let ok: Bool
    public let protocolVersion: Int
    public let pid: UInt32
    public let uptimeMS: UInt64
    public let activeLeases: Int
    public let idle: Bool
    public let permissions: ComputahPermissionStatus

    enum CodingKeys: String, CodingKey {
        case ok, pid, idle, permissions
        case protocolVersion = "protocol_version"
        case uptimeMS = "uptime_ms"
        case activeLeases = "active_leases"
    }

    public init(
        ok: Bool,
        protocolVersion: Int = 1,
        pid: UInt32 = 0,
        uptimeMS: UInt64 = 0,
        activeLeases: Int = 0,
        idle: Bool = true,
        permissions: ComputahPermissionStatus = ComputahPermissionStatus()
    ) {
        self.ok = ok; self.protocolVersion = protocolVersion; self.pid = pid
        self.uptimeMS = uptimeMS; self.activeLeases = activeLeases; self.idle = idle; self.permissions = permissions
    }
}

public struct ComputahDisplayInfo: Equatable, Codable, Sendable {
    public let displayID: UInt32
    public let bounds: ComputahRect
    public let visibleBounds: ComputahRect
    public let scale: Double
    public let isMain: Bool

    enum CodingKeys: String, CodingKey {
        case bounds, scale
        case displayID = "display_id"
        case visibleBounds = "visible_bounds"
        case isMain = "is_main"
    }

    public init(displayID: UInt32, bounds: ComputahRect, visibleBounds: ComputahRect? = nil, scale: Double = 2.0, isMain: Bool) {
        self.displayID = displayID; self.bounds = bounds
        self.visibleBounds = visibleBounds ?? bounds; self.scale = scale; self.isMain = isMain
    }
}

public struct ComputahAppInfo: Equatable, Codable, Sendable {
    public let appID: String
    public let name: String
    public let pid: UInt32
    public let bundlePath: String?
    public let codeIdentity: String?
    public let active: Bool
    public let hidden: Bool

    enum CodingKeys: String, CodingKey {
        case name, pid, active, hidden
        case appID = "app_id"
        case bundlePath = "bundle_path"
        case codeIdentity = "code_identity"
    }

    public init(appID: String, name: String, pid: UInt32, bundlePath: String? = nil, codeIdentity: String? = nil, active: Bool = false, hidden: Bool = false) {
        self.appID = appID; self.name = name; self.pid = pid
        self.bundlePath = bundlePath; self.codeIdentity = codeIdentity; self.active = active; self.hidden = hidden
    }
}

public struct ComputahWindowInfo: Equatable, Codable, Sendable {
    public let windowID: UInt64
    public let pid: UInt32
    public let title: String
    public let bounds: ComputahRect
    public let focused: Bool
    public let selectable: Bool
    public let minimized: Bool
    public let offSpace: Bool
    public let onScreen: Bool
    public let layer: Int32

    enum CodingKeys: String, CodingKey {
        case pid, title, bounds, focused, selectable, minimized, layer
        case windowID = "window_id"
        case offSpace = "off_space"
        case onScreen = "on_screen"
    }

    public init(
        windowID: UInt64, pid: UInt32, title: String, bounds: ComputahRect,
        focused: Bool = false, selectable: Bool = true, minimized: Bool = false,
        offSpace: Bool = false, onScreen: Bool = true, layer: Int32 = 0
    ) {
        self.windowID = windowID; self.pid = pid; self.title = title; self.bounds = bounds
        self.focused = focused; self.selectable = selectable; self.minimized = minimized
        self.offSpace = offSpace; self.onScreen = onScreen; self.layer = layer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowID = try ComputahWindowIDWire.decode(from: c, forKey: .windowID)
        pid = try c.decode(UInt32.self, forKey: .pid)
        title = try c.decode(String.self, forKey: .title)
        bounds = try c.decode(ComputahRect.self, forKey: .bounds)
        focused = try c.decode(Bool.self, forKey: .focused)
        selectable = try c.decode(Bool.self, forKey: .selectable)
        minimized = try c.decode(Bool.self, forKey: .minimized)
        offSpace = try c.decodeIfPresent(Bool.self, forKey: .offSpace) ?? false
        onScreen = try c.decode(Bool.self, forKey: .onScreen)
        layer = try c.decode(Int32.self, forKey: .layer)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try ComputahWindowIDWire.encode(windowID, to: &c, forKey: .windowID)
        try c.encode(pid, forKey: .pid); try c.encode(title, forKey: .title)
        try c.encode(bounds, forKey: .bounds); try c.encode(focused, forKey: .focused)
        try c.encode(selectable, forKey: .selectable); try c.encode(minimized, forKey: .minimized)
        if offSpace { try c.encode(offSpace, forKey: .offSpace) }
        try c.encode(onScreen, forKey: .onScreen); try c.encode(layer, forKey: .layer)
    }
}

public struct ComputahStartRequest: Equatable, Sendable {
    public let sessionID: String
    public let appID: String?
    public let pid: UInt32?
    public let windowID: UInt64?
    public let permissionFingerprint: String
    public let deliveryMode: ComputahDeliveryMode
    public let resetUserStop: Bool

    public init(
        sessionID: String = "computah-live",
        appID: String? = nil,
        pid: UInt32? = nil,
        windowID: UInt64? = nil,
        permissionFingerprint: String = "computah-live-v1",
        deliveryMode: ComputahDeliveryMode = .background,
        resetUserStop: Bool = true
    ) {
        self.sessionID = sessionID; self.appID = appID; self.pid = pid; self.windowID = windowID
        self.permissionFingerprint = permissionFingerprint; self.deliveryMode = deliveryMode
        self.resetUserStop = resetUserStop
    }
}

public struct ComputahStartResponse: Equatable, Codable, Sendable {
    public let leaseID: String
    public let generation: UInt64
    public let app: ComputahAppInfo
    public let windowID: UInt64?
    public let deliveryMode: ComputahDeliveryMode

    enum CodingKeys: String, CodingKey {
        case generation, app
        case leaseID = "lease_id"
        case windowID = "window_id"
        case deliveryMode = "delivery_mode"
    }

    public init(leaseID: String, generation: UInt64, app: ComputahAppInfo, windowID: UInt64?, deliveryMode: ComputahDeliveryMode = .background) {
        self.leaseID = leaseID; self.generation = generation; self.app = app
        self.windowID = windowID; self.deliveryMode = deliveryMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leaseID = try c.decode(String.self, forKey: .leaseID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        app = try c.decode(ComputahAppInfo.self, forKey: .app)
        windowID = try ComputahWindowIDWire.decodeOptional(from: c, forKey: .windowID)
        deliveryMode = try c.decode(ComputahDeliveryMode.self, forKey: .deliveryMode)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(leaseID, forKey: .leaseID); try c.encode(generation, forKey: .generation)
        try c.encode(app, forKey: .app)
        if let wid = windowID { try ComputahWindowIDWire.encode(wid, to: &c, forKey: .windowID) }
        try c.encode(deliveryMode, forKey: .deliveryMode)
    }
}

public struct ComputahStopResponse: Equatable, Codable, Sendable {
    public let stopped: Bool
    public let leaseID: String
    public let stopGeneration: UInt64

    enum CodingKeys: String, CodingKey {
        case stopped
        case leaseID = "lease_id"
        case stopGeneration = "stop_generation"
    }
}

public struct ComputahForegroundResponse: Equatable, Codable, Sendable {
    public let foregroundID: String
    public let leaseID: String
    public let active: Bool

    enum CodingKeys: String, CodingKey {
        case active
        case foregroundID = "foreground_id"
        case leaseID = "lease_id"
    }
}

public struct ComputahEndForegroundResponse: Equatable, Codable, Sendable {
    public let ended: Bool
    public let leaseID: String

    enum CodingKeys: String, CodingKey {
        case ended
        case leaseID = "lease_id"
    }
}

public struct ComputahObserveRequest: Equatable, Sendable {
    public let leaseID: String
    public let generation: UInt64?
    public let permissionFingerprint: String?
    public let windowID: UInt64?
    public let surface: ComputahObserveSurface
    public let query: String?
    public let whole: Bool
    public let disableDiffing: Bool
    public let skipDiffBaseline: Bool
    public let includeScreenshot: Bool
    public let includeOCR: Bool
    public let maxChars: Int?

    public init(
        leaseID: String,
        generation: UInt64? = nil,
        permissionFingerprint: String? = nil,
        windowID: UInt64? = nil,
        surface: ComputahObserveSurface = .window,
        query: String? = nil,
        whole: Bool = false,
        disableDiffing: Bool = true,
        skipDiffBaseline: Bool = false,
        includeScreenshot: Bool = true,
        includeOCR: Bool = false,
        maxChars: Int? = nil
    ) {
        self.leaseID = leaseID; self.generation = generation; self.permissionFingerprint = permissionFingerprint
        self.windowID = windowID; self.surface = surface; self.query = query; self.whole = whole
        self.disableDiffing = disableDiffing; self.skipDiffBaseline = skipDiffBaseline
        self.includeScreenshot = includeScreenshot; self.includeOCR = includeOCR; self.maxChars = maxChars
    }
}

public struct ComputahElementSummary: Equatable, Codable, Sendable {
    public let elementID: UInt32
    public let elementToken: String
    public let role: String
    public let label: String
    public let depth: Int
    public let value: String?
    public let bounds: ComputahRect?
    public let secure: Bool
    public let sensitive: Bool
    public let shortcut: String?
    public let flags: [String]
    public let verbs: [String]
    public let secondaryActions: [String]

    enum CodingKeys: String, CodingKey {
        case role, label, depth, value, bounds, secure, sensitive, shortcut, flags, verbs
        case elementID = "element_id"
        case elementToken = "element_token"
        case secondaryActions = "secondary_actions"
    }

    public init(
        elementID: UInt32, elementToken: String, role: String, label: String,
        depth: Int = 0, value: String? = nil, bounds: ComputahRect? = nil,
        secure: Bool = false, sensitive: Bool = false, shortcut: String? = nil,
        flags: [String] = [], verbs: [String] = [], secondaryActions: [String] = []
    ) {
        self.elementID = elementID; self.elementToken = elementToken; self.role = role; self.label = label
        self.depth = depth; self.value = value; self.bounds = bounds; self.secure = secure
        self.sensitive = sensitive; self.shortcut = shortcut; self.flags = flags
        self.verbs = verbs; self.secondaryActions = secondaryActions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        elementID = try c.decode(UInt32.self, forKey: .elementID)
        elementToken = try c.decode(String.self, forKey: .elementToken)
        role = try c.decode(String.self, forKey: .role)
        label = try c.decode(String.self, forKey: .label)
        depth = try c.decodeIfPresent(Int.self, forKey: .depth) ?? 0
        value = try c.decodeIfPresent(String.self, forKey: .value)
        bounds = try c.decodeIfPresent(ComputahRect.self, forKey: .bounds)
        secure = try c.decodeIfPresent(Bool.self, forKey: .secure) ?? false
        sensitive = try c.decodeIfPresent(Bool.self, forKey: .sensitive) ?? false
        shortcut = try c.decodeIfPresent(String.self, forKey: .shortcut)
        flags = try c.decodeIfPresent([String].self, forKey: .flags) ?? []
        verbs = try c.decodeIfPresent([String].self, forKey: .verbs) ?? []
        secondaryActions = try c.decodeIfPresent([String].self, forKey: .secondaryActions) ?? []
    }
}

public struct ComputahCapturedImage: Equatable, Codable, Sendable {
    public let dataURL: String
    public let width: UInt32
    public let height: UInt32
    public let scaleX: Double
    public let scaleY: Double
    public let windowID: UInt64
    public let capturedBounds: ComputahRect
    public let captureBackend: String?
    public let frameHash: String?
    public let unchanged: Bool

    enum CodingKeys: String, CodingKey {
        case width, height, unchanged
        case dataURL = "data_url"
        case scaleX = "scale_x"
        case scaleY = "scale_y"
        case windowID = "window_id"
        case capturedBounds = "captured_bounds"
        case captureBackend = "capture_backend"
        case frameHash = "frame_hash"
    }

    public init(
        dataURL: String, width: UInt32, height: UInt32, scaleX: Double, scaleY: Double,
        windowID: UInt64, capturedBounds: ComputahRect, captureBackend: String? = nil,
        frameHash: String? = nil, unchanged: Bool = false
    ) {
        self.dataURL = dataURL; self.width = width; self.height = height
        self.scaleX = scaleX; self.scaleY = scaleY; self.windowID = windowID
        self.capturedBounds = capturedBounds; self.captureBackend = captureBackend
        self.frameHash = frameHash; self.unchanged = unchanged
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dataURL = try c.decode(String.self, forKey: .dataURL)
        width = try c.decode(UInt32.self, forKey: .width)
        height = try c.decode(UInt32.self, forKey: .height)
        scaleX = try c.decode(Double.self, forKey: .scaleX)
        scaleY = try c.decode(Double.self, forKey: .scaleY)
        windowID = try ComputahWindowIDWire.decode(from: c, forKey: .windowID)
        capturedBounds = try c.decode(ComputahRect.self, forKey: .capturedBounds)
        captureBackend = try c.decodeIfPresent(String.self, forKey: .captureBackend)
        frameHash = try c.decodeIfPresent(String.self, forKey: .frameHash)
        unchanged = try c.decodeIfPresent(Bool.self, forKey: .unchanged) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dataURL, forKey: .dataURL); try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height); try c.encode(scaleX, forKey: .scaleX)
        try c.encode(scaleY, forKey: .scaleY)
        try ComputahWindowIDWire.encode(windowID, to: &c, forKey: .windowID)
        try c.encode(capturedBounds, forKey: .capturedBounds)
        try c.encodeIfPresent(captureBackend, forKey: .captureBackend)
        try c.encodeIfPresent(frameHash, forKey: .frameHash)
        if unchanged { try c.encode(unchanged, forKey: .unchanged) }
    }
}

public struct ComputahObserveResponse: Equatable, Codable, Sendable {
    public let snapshotID: String
    public let leaseID: String
    public let generation: UInt64
    public let windowID: UInt64
    public let title: String
    public let bounds: ComputahRect
    public let scaleX: Double
    public let scaleY: Double
    public let imageWidth: UInt32?
    public let imageHeight: UInt32?
    public let rootKind: String
    public let outputMode: String
    public let treeMarkdown: String
    public let traversalComplete: Bool
    public let truncated: Bool
    public let totalNodes: Int
    public let shownNodes: Int
    public let elements: [ComputahElementSummary]
    public let screenshot: ComputahCapturedImage?
    public let elapsedMS: UInt64

    enum CodingKeys: String, CodingKey {
        case generation, title, bounds, truncated, elements, screenshot
        case snapshotID = "snapshot_id"
        case leaseID = "lease_id"
        case windowID = "window_id"
        case scaleX = "scale_x"
        case scaleY = "scale_y"
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case rootKind = "root_kind"
        case outputMode = "output_mode"
        case treeMarkdown = "tree_markdown"
        case traversalComplete = "traversal_complete"
        case totalNodes = "total_nodes"
        case shownNodes = "shown_nodes"
        case elapsedMS = "elapsed_ms"
    }

    public init(
        snapshotID: String, leaseID: String, generation: UInt64, windowID: UInt64,
        title: String, bounds: ComputahRect, scaleX: Double = 1.0, scaleY: Double = 1.0,
        imageWidth: UInt32? = nil, imageHeight: UInt32? = nil, rootKind: String = "window",
        outputMode: String = "full", treeMarkdown: String = "", traversalComplete: Bool = true,
        truncated: Bool = false, totalNodes: Int = 0, shownNodes: Int = 0,
        elements: [ComputahElementSummary] = [], screenshot: ComputahCapturedImage? = nil, elapsedMS: UInt64 = 0
    ) {
        self.snapshotID = snapshotID; self.leaseID = leaseID; self.generation = generation
        self.windowID = windowID; self.title = title; self.bounds = bounds
        self.scaleX = scaleX; self.scaleY = scaleY; self.imageWidth = imageWidth; self.imageHeight = imageHeight
        self.rootKind = rootKind; self.outputMode = outputMode; self.treeMarkdown = treeMarkdown
        self.traversalComplete = traversalComplete; self.truncated = truncated
        self.totalNodes = totalNodes; self.shownNodes = shownNodes
        self.elements = elements; self.screenshot = screenshot; self.elapsedMS = elapsedMS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshotID = try c.decode(String.self, forKey: .snapshotID)
        leaseID = try c.decode(String.self, forKey: .leaseID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        windowID = try ComputahWindowIDWire.decode(from: c, forKey: .windowID)
        title = try c.decode(String.self, forKey: .title)
        bounds = try c.decode(ComputahRect.self, forKey: .bounds)
        scaleX = try c.decode(Double.self, forKey: .scaleX)
        scaleY = try c.decode(Double.self, forKey: .scaleY)
        imageWidth = try c.decodeIfPresent(UInt32.self, forKey: .imageWidth)
        imageHeight = try c.decodeIfPresent(UInt32.self, forKey: .imageHeight)
        rootKind = try c.decodeIfPresent(String.self, forKey: .rootKind) ?? "window"
        outputMode = try c.decodeIfPresent(String.self, forKey: .outputMode) ?? "full"
        treeMarkdown = try c.decodeIfPresent(String.self, forKey: .treeMarkdown) ?? ""
        traversalComplete = try c.decodeIfPresent(Bool.self, forKey: .traversalComplete) ?? true
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        totalNodes = try c.decodeIfPresent(Int.self, forKey: .totalNodes) ?? 0
        shownNodes = try c.decodeIfPresent(Int.self, forKey: .shownNodes) ?? 0
        elements = try c.decodeIfPresent([ComputahElementSummary].self, forKey: .elements) ?? []
        screenshot = try c.decodeIfPresent(ComputahCapturedImage.self, forKey: .screenshot)
        elapsedMS = try c.decodeIfPresent(UInt64.self, forKey: .elapsedMS) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(snapshotID, forKey: .snapshotID); try c.encode(leaseID, forKey: .leaseID)
        try c.encode(generation, forKey: .generation)
        try ComputahWindowIDWire.encode(windowID, to: &c, forKey: .windowID)
        try c.encode(title, forKey: .title); try c.encode(bounds, forKey: .bounds)
        try c.encode(scaleX, forKey: .scaleX); try c.encode(scaleY, forKey: .scaleY)
        try c.encodeIfPresent(imageWidth, forKey: .imageWidth); try c.encodeIfPresent(imageHeight, forKey: .imageHeight)
        try c.encode(rootKind, forKey: .rootKind); try c.encode(outputMode, forKey: .outputMode)
        try c.encode(treeMarkdown, forKey: .treeMarkdown)
        try c.encode(traversalComplete, forKey: .traversalComplete); try c.encode(truncated, forKey: .truncated)
        try c.encode(totalNodes, forKey: .totalNodes); try c.encode(shownNodes, forKey: .shownNodes)
        try c.encode(elements, forKey: .elements); try c.encodeIfPresent(screenshot, forKey: .screenshot)
        try c.encode(elapsedMS, forKey: .elapsedMS)
    }
}

public struct ComputahProtocolError: Equatable, Codable, Sendable, LocalizedError {
    public let code: String
    public let message: String
    public let refusal: String?

    public var errorDescription: String? {
        refusal.map { "[\($0)] \(message)" } ?? "[\(code)] \(message)"
    }

    public init(code: String, message: String, refusal: String? = nil) {
        self.code = code; self.message = message; self.refusal = refusal
    }
}

public enum ComputahActionEffect: Equatable, Sendable {
    case confirmed(evidenceCount: Int)
    case partial(deliveredCount: UInt32, reason: String)
    case unverifiable(reason: String, deliveryUncertain: Bool)
    case suspectedNoop(reason: String)
    case refused(code: String, reason: String)

    public var effectName: String {
        switch self {
        case .confirmed: return "confirmed"
        case .partial: return "partial"
        case .unverifiable: return "unverifiable"
        case .suspectedNoop: return "suspected_noop"
        case .refused: return "refused"
        }
    }

    public var isAccepted: Bool {
        switch self {
        case .confirmed: return true
        case .unverifiable(_, let uncertain): return !uncertain
        case .partial, .suspectedNoop, .refused: return false
        }
    }

    public var refusalCode: String? {
        switch self {
        case .refused(let code, _): return code
        case .partial: return "partial_delivery"
        case .suspectedNoop: return "suspected_noop"
        case .unverifiable(_, true): return "delivery_uncertain"
        case .confirmed, .unverifiable(_, false): return nil
        }
    }

    public var detailMessage: String? {
        switch self {
        case .confirmed(let count): return "Confirmed (\(count) readback evidence)"
        case .partial(let count, let reason): return "Partial (\(count)): \(reason)"
        case .unverifiable(let reason, _), .suspectedNoop(let reason), .refused(_, let reason): return reason
        }
    }
}

public struct ComputahDriverActionReceipt: Equatable, Decodable, Sendable {
    public let snapshotID: String
    public let leaseID: String
    public let generation: UInt64
    public let deliveryMode: ComputahDeliveryMode
    public let effect: ComputahActionEffect
    public let nonReplayableID: String?
    public let summary: String?
    public let elapsedMS: UInt64

    enum CodingKeys: String, CodingKey {
        case generation, effect, evidence, reason, code, summary
        case snapshotID = "snapshot_id"
        case leaseID = "lease_id"
        case deliveryMode = "delivery_mode"
        case deliveredCount = "delivered_count"
        case deliveryUncertain = "delivery_uncertain"
        case nonReplayableID = "non_replayable_id"
        case elapsedMS = "elapsed_ms"
    }

    private struct AnyEvidenceItem: Decodable {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshotID = try c.decode(String.self, forKey: .snapshotID)
        leaseID = try c.decode(String.self, forKey: .leaseID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        deliveryMode = try c.decode(ComputahDeliveryMode.self, forKey: .deliveryMode)
        nonReplayableID = try c.decodeIfPresent(String.self, forKey: .nonReplayableID)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        elapsedMS = try c.decodeIfPresent(UInt64.self, forKey: .elapsedMS) ?? 0

        let tag = try c.decode(String.self, forKey: .effect)
        switch tag {
        case "confirmed":
            effect = .confirmed(evidenceCount: ((try? c.decode([AnyEvidenceItem].self, forKey: .evidence)) ?? []).count)
        case "partial":
            effect = .partial(deliveredCount: try c.decode(UInt32.self, forKey: .deliveredCount), reason: try c.decode(String.self, forKey: .reason))
        case "unverifiable":
            effect = .unverifiable(reason: try c.decode(String.self, forKey: .reason), deliveryUncertain: try c.decodeIfPresent(Bool.self, forKey: .deliveryUncertain) ?? false)
        case "suspected_noop":
            effect = .suspectedNoop(reason: try c.decode(String.self, forKey: .reason))
        case "refused":
            effect = .refused(code: try c.decode(String.self, forKey: .code), reason: try c.decode(String.self, forKey: .reason))
        default:
            throw DecodingError.dataCorruptedError(forKey: .effect, in: c, debugDescription: "Unknown ActionEffect: \(tag)")
        }
    }
}

public enum ComputahAsyncEvent: Equatable, Sendable {
    case leaseStopped(leaseID: String, reason: String)
    case foregroundEnded(leaseID: String, foregroundID: String, reason: String)
    case shutdownAck
}

public enum ComputahServerMessage: Equatable, Sendable {
    case result(requestID: String, ok: Bool, resultData: Data?, error: ComputahProtocolError?)
    case event(ComputahAsyncEvent)
    case protocolError(message: String)
}

public enum ComputahClientError: Error, LocalizedError, Equatable {
    case binaryNotFound(String)
    case transportClosed(String)
    case timeout(String)
    case protocolError(String)
    case driverError(ComputahProtocolError)
    case invalidResponse(String)
    case missingLease

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let m), .transportClosed(let m), .protocolError(let m), .invalidResponse(let m): return m
        case .timeout(let id): return "computah driver request timed out (\(id))"
        case .driverError(let err): return err.errorDescription
        case .missingLease: return "Missing lease_id on source observation"
        }
    }
}

// MARK: - NDJSON Wire Serializer & Decoder

public enum ComputahNDJSONWire {
    public static func parseElementID(fromToken token: String) -> UInt32? {
        guard token.hasPrefix("el-") else { return nil }
        let rest = token.dropFirst(3)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return UInt32(rest[..<dash])
    }

    public static func resolveElementTarget(proposal: ValidatedActionProposal) -> (elementID: UInt32, elementToken: String)? {
        if let token = proposal.payload.elementToken, !token.isEmpty {
            if let match = proposal.sourceObservation.element(forToken: token) {
                return (match.elementID, match.elementToken)
            }
            if let explicitID = proposal.payload.elementID { return (explicitID, token) }
            if let parsedID = parseElementID(fromToken: token) { return (parsedID, token) }
            return (1, token)
        }
        if proposal.kind == .text, let pt = proposal.targetPointCG,
           let editable = proposal.sourceObservation.editableElement(atCGPoint: pt) {
            return (editable.elementID, editable.elementToken)
        }
        return nil
    }

    public static func encodeEnvelope(requestID: String, method: String, params: [String: Any] = [:]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: ["request_id": requestID, "method": method, "params": params],
            options: [.sortedKeys]
        )
        data.append(0x0A)
        return data
    }

    public static func encodeWindowsEnvelope(requestID: String, pid: UInt32? = nil, appID: String? = nil, leaseID: String? = nil) throws -> Data {
        var params: [String: Any] = [:]
        if let pid { params["pid"] = NSNumber(value: pid) }
        if let appID { params["app_id"] = appID }
        if let leaseID { params["lease_id"] = leaseID }
        return try encodeEnvelope(requestID: requestID, method: "windows", params: params)
    }

    public static func encodeStartEnvelope(requestID: String, request: ComputahStartRequest) throws -> Data {
        var params: [String: Any] = [
            "session_id": request.sessionID,
            "permission_fingerprint": request.permissionFingerprint,
            "delivery_mode": request.deliveryMode.rawValue,
            "reset_user_stop": request.resetUserStop
        ]
        if let appID = request.appID { params["app_id"] = appID }
        if let pid = request.pid { params["pid"] = NSNumber(value: pid) }
        if let wid = request.windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(wid) }
        return try encodeEnvelope(requestID: requestID, method: "start", params: params)
    }

    public static func encodeObserveEnvelope(requestID: String, request: ComputahObserveRequest) throws -> Data {
        var params: [String: Any] = [
            "lease_id": request.leaseID,
            "surface": request.surface.rawValue,
            "whole": request.whole,
            "disable_diffing": request.disableDiffing,
            "skip_diff_baseline": request.skipDiffBaseline,
            "include_screenshot": request.includeScreenshot,
            "include_ocr": request.includeOCR
        ]
        if let gen = request.generation { params["generation"] = NSNumber(value: gen) }
        if let fp = request.permissionFingerprint { params["permission_fingerprint"] = fp }
        if let wid = request.windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(wid) }
        if let q = request.query { params["query"] = q }
        if let maxChars = request.maxChars { params["max_chars"] = maxChars }
        return try encodeEnvelope(requestID: requestID, method: "observe", params: params)
    }

    public static func encodeForegroundEnvelope(requestID: String, leaseID: String, windowID: UInt64? = nil, reason: String, maxDurationMS: UInt64? = 5_000) throws -> Data {
        var params: [String: Any] = ["lease_id": leaseID, "reason": reason]
        if let windowID { params["window_id"] = ComputahWindowIDWire.jsonValue(windowID) }
        if let maxDurationMS { params["max_duration_ms"] = NSNumber(value: maxDurationMS) }
        return try encodeEnvelope(requestID: requestID, method: "foreground", params: params)
    }

    public static func encodeEndForegroundEnvelope(requestID: String, leaseID: String, foregroundID: String? = nil, reason: String? = nil) throws -> Data {
        var params: [String: Any] = ["lease_id": leaseID]
        if let foregroundID { params["foreground_id"] = foregroundID }
        if let reason { params["reason"] = reason }
        return try encodeEnvelope(requestID: requestID, method: "end_foreground", params: params)
    }

    /// Encodes `act` for `proposal`. Element targets emit `element_id` + `element_token`; point targets
    /// convert global CG desktop points into screenshot-pixel coordinates for `LeaseManager::map_screenshot_point`.
    public static func encodeActEnvelope(
        requestID: String,
        proposal: ValidatedActionProposal,
        deliveryMode: ComputahDeliveryMode = .background
    ) throws -> Data {
        guard let leaseID = proposal.sourceObservation.leaseID else {
            throw ComputahClientError.missingLease
        }
        let obs = proposal.sourceObservation
        let resolvedEl = resolveElementTarget(proposal: proposal)

        func actionTarget(_ ptCG: CGPoint?) -> [String: Any] {
            if let el = resolvedEl {
                return ["kind": "element", "element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            let shot = ptCG.map { obs.screenshotPoint(fromCGDesktopPoint: $0) } ?? .zero
            return ["kind": "point", "x": Double(shot.x), "y": Double(shot.y)]
        }

        let targetDict = actionTarget(proposal.targetPointCG)
        let kindDict: [String: Any]
        switch proposal.kind {
        case .click:
            kindDict = ["action": "click", "target": targetDict, "button": "left", "click_count": 1]
        case .doubleClick:
            kindDict = ["action": "click", "target": targetDict, "button": "left", "click_count": 2]
        case .rightClick:
            kindDict = ["action": "click", "target": targetDict, "button": "right", "click_count": 1]
        case .move:
            kindDict = ["action": "hover", "target": targetDict]
        case .text:
            var dict: [String: Any] = ["action": "type_text", "text": proposal.payload.text ?? "", "newline_mode": "auto"]
            if let el = resolvedEl {
                dict["target"] = ["element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            kindDict = dict
        case .hotkey:
            var dict: [String: Any] = ["action": "press_key", "chord": proposal.payload.hotkeyChord ?? "escape"]
            if let el = resolvedEl {
                dict["target"] = ["element_id": NSNumber(value: el.elementID), "element_token": el.elementToken]
            }
            kindDict = dict
        case .scroll:
            let rawDir = proposal.payload.scrollDirection?.lowercased() ?? "down"
            let dir = ["up", "down", "left", "right"].contains(rawDir) ? rawDir : "down"
            kindDict = ["action": "scroll", "target": targetDict, "direction": dir, "amount": max(1.0, proposal.payload.scrollAmount ?? 3.0)]
        case .drag:
            let pts = proposal.payload.points
            let mapPt: (CGPoint?) -> CGPoint = { pt in
                guard let pt else { return .zero }
                return proposal.payload.normalizedCoordinates ? obs.transform.normalizedToCGDesktop(pt) : pt
            }
            let fromShot = obs.screenshotPoint(fromCGDesktopPoint: mapPt(pts.first))
            let toShot = obs.screenshotPoint(fromCGDesktopPoint: mapPt(pts.last ?? pts.first))
            kindDict = [
                "action": "drag",
                "from": ["kind": "point", "x": Double(fromShot.x), "y": Double(fromShot.y)],
                "to": ["kind": "point", "x": Double(toShot.x), "y": Double(toShot.y)]
            ]
        default:
            kindDict = ["action": "hover", "target": targetDict]
        }

        var params: [String: Any] = [
            "lease_id": leaseID,
            "snapshot_id": obs.snapshotID,
            "tool_call_id": proposal.toolCallID,
            "delivery_mode": deliveryMode.rawValue,
            "kind": kindDict
        ]
        if let gen = obs.leaseGeneration { params["generation"] = NSNumber(value: gen) }
        return try encodeEnvelope(requestID: requestID, method: "act", params: params)
    }

    public static func encodeStopEnvelope(requestID: String, leaseID: String, reason: String, userInitiated: Bool = true) throws -> Data {
        try encodeEnvelope(requestID: requestID, method: "stop", params: ["lease_id": leaseID, "reason": reason, "user_initiated": userInitiated])
    }

    public static func decodeServerMessage(lineData: Data) throws -> ComputahServerMessage {
        guard let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let type = obj["type"] as? String
        else { throw ComputahClientError.invalidResponse("NDJSON frame missing object or `type`") }

        switch type {
        case "result":
            guard let requestID = obj["request_id"] as? String, let ok = obj["ok"] as? Bool else {
                throw ComputahClientError.invalidResponse("Result frame missing request_id or ok")
            }
            let resultData = (obj["result"].flatMap { $0 is NSNull ? nil : $0 }).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            let protoErr: ComputahProtocolError? = try (obj["error"].flatMap { $0 is NSNull ? nil : $0 }).map {
                try JSONDecoder().decode(ComputahProtocolError.self, from: JSONSerialization.data(withJSONObject: $0))
            }
            return .result(requestID: requestID, ok: ok, resultData: resultData, error: protoErr)

        case "event":
            guard let event = obj["event"] as? String else {
                throw ComputahClientError.invalidResponse("Event frame missing `event`")
            }
            switch event {
            case "lease_stopped":
                return .event(.leaseStopped(leaseID: (obj["lease_id"] as? String) ?? "", reason: (obj["reason"] as? String) ?? ""))
            case "foreground_ended":
                return .event(.foregroundEnded(leaseID: (obj["lease_id"] as? String) ?? "", foregroundID: (obj["foreground_id"] as? String) ?? "", reason: (obj["reason"] as? String) ?? ""))
            case "shutdown_ack":
                return .event(.shutdownAck)
            default:
                throw ComputahClientError.invalidResponse("Unknown async event: \(event)")
            }

        case "protocol_error":
            return .protocolError(message: (obj["message"] as? String) ?? "Protocol error")

        default:
            throw ComputahClientError.invalidResponse("Unknown server message type: \(type)")
        }
    }
}

// MARK: - Multi-Monitor Desk Map & App Bundle Resolver

public struct ComputahDisplayDescriptor: Equatable, Sendable {
    public let info: ComputahDisplayInfo
    public let name: String
    public let rotationDegrees: Int
    public let isBuiltIn: Bool
    public let mirrorsDisplayID: UInt32?

    public init(
        info: ComputahDisplayInfo,
        name: String,
        rotationDegrees: Int = 0,
        isBuiltIn: Bool = false,
        mirrorsDisplayID: UInt32? = nil
    ) {
        self.info = info
        self.name = name
        self.rotationDegrees = ((rotationDegrees % 360) + 360) % 360
        self.isBuiltIn = isBuiltIn
        self.mirrorsDisplayID = mirrorsDisplayID
    }
}

public enum ComputahDesktopContext {
    /// Enriches `computah` display bounds with human names (`"Laptop"` for built-in, else `NSScreen.localizedName`),
    /// rotation (`CGDisplayRotation`), and mirror state (`CGDisplayMirrorsDisplay`), collapsing mirrors into one.
    public static func describeLiveDisplays(_ displays: [ComputahDisplayInfo]) -> [ComputahDisplayDescriptor] {
        var screenNames: [UInt32: String] = [:]
        if Thread.isMainThread {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    screenNames[num.uint32Value] = screen.localizedName
                }
            }
        }
        return collapseMirrors(displays.map { d in
            let builtIn = CGDisplayIsBuiltin(d.displayID) != 0
            let rawName = screenNames[d.displayID]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name: String = builtIn ? "Laptop" : ((rawName?.isEmpty == false ? rawName! : "Display \(d.displayID)"))
            let rot = Int(CGDisplayRotation(d.displayID).rounded())
            let mirror = CGDisplayMirrorsDisplay(d.displayID)
            let mirrorID: UInt32? = (mirror != kCGNullDirectDisplay && mirror != d.displayID) ? mirror : nil
            return ComputahDisplayDescriptor(info: d, name: name, rotationDegrees: rot, isBuiltIn: builtIn, mirrorsDisplayID: mirrorID)
        })
    }

    /// Removes secondary displays that mirror another display in the list.
    public static func collapseMirrors(_ descriptors: [ComputahDisplayDescriptor]) -> [ComputahDisplayDescriptor] {
        descriptors.filter { $0.mirrorsDisplayID == nil }
    }

    /// Finds which display contains `cgPoint` (falling back to nearest display).
    public static func displayID(containingCGPoint cgPoint: CGPoint, displays: [ComputahDisplayInfo]) -> UInt32? {
        guard !displays.isEmpty else { return nil }
        if let hit = displays.first(where: { $0.bounds.contains(x: Double(cgPoint.x), y: Double(cgPoint.y)) }) {
            return hit.displayID
        }
        return displays.min { a, b in
            let da = hypot(Double(cgPoint.x) - Double(a.bounds.center.x), Double(cgPoint.y) - Double(a.bounds.center.y))
            let db = hypot(Double(cgPoint.x) - Double(b.bounds.center.x), Double(cgPoint.y) - Double(b.bounds.center.y))
            return da < db
        }?.displayID
    }

    /// Human-readable spatial relation of `display` relative to `reference` (e.g. `"right of Laptop"`, `"above Laptop"`).
    public static func relativePosition(of display: ComputahRect, to reference: ComputahRect, referenceName: String) -> String {
        let dx = Double(display.center.x) - Double(reference.center.x)
        let dy = Double(display.center.y) - Double(reference.center.y)
        let horizThreshold = (display.width + reference.width) * 0.25
        let vertThreshold = (display.height + reference.height) * 0.25

        let horiz: String? = dx > horizThreshold ? "right" : (dx < -horizThreshold ? "left" : nil)
        let vert: String? = dy < -vertThreshold ? "above" : (dy > vertThreshold ? "below" : nil)

        switch (vert, horiz) {
        case (let v?, let h?): return "\(v)-\(h) of \(referenceName)"
        case (let v?, nil): return "\(v) \(referenceName)"
        case (nil, let h?): return "\(h) of \(referenceName)"
        case (nil, nil): return "overlapping \(referenceName)"
        }
    }

    /// The text desk map sent with every screenshot: each display (name, id, position relative to the
    /// composer's display, rotation, scale, which one is shown) and its windows front to back.
    /// Callers drop windows Terra must not see before calling.
    public static func format(
        displays: [ComputahDisplayInfo],
        descriptors: [ComputahDisplayDescriptor]? = nil,
        windows: [ComputahWindowInfo],
        apps: [ComputahAppInfo],
        focusedWindowID: UInt64? = nil,
        shownDisplayID: UInt32? = nil,
        composerDisplayID: UInt32? = nil,
        cursorDisplayID: UInt32? = nil,
        maxWindowsPerDisplay: Int = 12
    ) -> String {
        let collapsed = collapseMirrors(descriptors ?? describeLiveDisplays(displays))
        let displayInfos = collapsed.map(\.info)
        let appNameByPID = Dictionary(apps.map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let reference = collapsed.first(where: { $0.info.displayID == composerDisplayID })
            ?? collapsed.first(where: { $0.info.isMain })
            ?? collapsed.first

        var windowsByDisplay: [UInt32: [ComputahWindowInfo]] = [:]
        for w in windows where w.onScreen && w.selectable && !w.minimized && !w.offSpace && w.bounds.width >= 48 && w.bounds.height >= 48 {
            if let owner = ComputahWindowSelector.ownerDisplayID(for: w, displays: displayInfos) {
                windowsByDisplay[owner, default: []].append(w)
            }
        }

        var lines = ["desk_map:"]
        for desc in collapsed {
            let d = desc.info
            var meta = ["id=\(d.displayID)"]
            if d.isMain { meta.append("main") }
            if let ref = reference, ref.info.displayID != d.displayID {
                meta.append(relativePosition(of: d.bounds, to: ref.info.bounds, referenceName: ref.name))
            }
            let rot = desc.rotationDegrees != 0 ? desc.rotationDegrees : (d.bounds.height > d.bounds.width ? 90 : 0)
            if rot != 0 { meta.append("rot=\(rot)°") }
            meta.append(String(format: "%.0fx", d.scale))
            if composerDisplayID == d.displayID { meta.append("composer") }
            if cursorDisplayID == d.displayID { meta.append("cursor") }
            if shownDisplayID == d.displayID { meta.append("shown") }
            lines.append("- Display \"\(desc.name)\" [\(meta.joined(separator: ", "))]:")

            let dispWins = windowsByDisplay[d.displayID] ?? []
            if dispWins.isEmpty { lines.append("    (no windows)") }
            for w in dispWins.prefix(maxWindowsPerDisplay) {
                let title = w.title.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                let clipped = title.count > 48 ? String(title.prefix(47)) + "…" : title
                let focus = focusedWindowID == w.windowID ? " (focused)" : ""
                lines.append("    \(appNameByPID[w.pid] ?? "pid \(w.pid)") — \"\(clipped)\"\(focus)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

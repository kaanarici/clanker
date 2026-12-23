import CoreGraphics
import Foundation

// MARK: - Monotonic & NTP Clock Helpers

public enum LiveClock {
    public static func monotonicNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    public static func monotonicSeconds() -> Double {
        Double(monotonicNanoseconds()) / 1_000_000_000.0
    }

    public static func ntpMilliseconds(date: Date = Date()) -> Int64 {
        // NTP epoch is 1900-01-01; Unix epoch offset is 2_208_988_800 seconds.
        let unixSeconds = date.timeIntervalSince1970
        return Int64((unixSeconds + 2_208_988_800.0) * 1000.0)
    }

    public static func elapsedMilliseconds(since startNS: UInt64, now nowNS: UInt64 = monotonicNanoseconds()) -> Double {
        guard nowNS >= startNS else { return 0 }
        return Double(nowNS - startNS) / 1_000_000.0
    }
}

// MARK: - Display & Coordinate Transform

/// Maps normalized source coordinates [0, 1] or source image pixels through a saved crop, scale,
/// and display transform into both CoreGraphics (y-down) and AppKit (y-up) desktop points,
/// flipping the vertical axis exactly once.
public struct CoordinateTransform: Equatable, Codable, Sendable {
    public let displayGeneration: UInt64
    public let displayID: UInt32
    /// Height of the primary display in points, used for exact single-flip CG <-> AppKit conversion.
    public let primaryDisplayHeight: CGFloat
    /// Capture target window/region rect in CoreGraphics top-left desktop points.
    public let targetBoundsCG: CGRect
    /// Optional crop within the captured image in normalized [0, 1] space.
    public let normalizedCrop: CGRect
    /// Source image dimensions in pixels.
    public let imagePixelSize: CGSize
    public let backingScaleFactor: CGFloat

    public init(
        displayGeneration: UInt64,
        displayID: UInt32,
        primaryDisplayHeight: CGFloat,
        targetBoundsCG: CGRect,
        normalizedCrop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        imagePixelSize: CGSize,
        backingScaleFactor: CGFloat = 2.0
    ) {
        self.displayGeneration = displayGeneration
        self.displayID = displayID
        self.primaryDisplayHeight = primaryDisplayHeight
        self.targetBoundsCG = targetBoundsCG
        self.normalizedCrop = normalizedCrop
        self.imagePixelSize = imagePixelSize
        self.backingScaleFactor = max(1.0, backingScaleFactor)
    }

    /// Map a normalized point (0...1, top-left origin) to CoreGraphics desktop points (y-down).
    public func normalizedToCGDesktop(_ normalized: CGPoint) -> CGPoint {
        let croppedX = normalizedCrop.origin.x + normalized.x * normalizedCrop.size.width
        let croppedY = normalizedCrop.origin.y + normalized.y * normalizedCrop.size.height
        return CGPoint(
            x: targetBoundsCG.origin.x + croppedX * targetBoundsCG.size.width,
            y: targetBoundsCG.origin.y + croppedY * targetBoundsCG.size.height
        )
    }

    /// Single-flip conversion from CoreGraphics desktop points (y-down from primary top-left)
    /// to AppKit global desktop points (y-up from primary bottom-left).
    /// Works identically for displays left of or below the primary screen (negative x/y)
    /// and for rotated portrait displays.
    public func cgDesktopToAppKitDesktop(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryDisplayHeight - cgPoint.y)
    }

    /// Single-flip inverse from AppKit global desktop points back to CoreGraphics desktop points.
    public func appKitDesktopToCGDesktop(_ appKitPoint: CGPoint) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)
    }

    /// Convert a CoreGraphics desktop point into local coordinates (y-up) inside a display overlay panel
    /// whose frame in AppKit global coordinates is `overlayAppKitFrame`.
    public func cgDesktopToOverlayLocal(_ cgPoint: CGPoint, overlayAppKitFrame: CGRect) -> CGPoint {
        let appKit = cgDesktopToAppKitDesktop(cgPoint)
        return CGPoint(
            x: appKit.x - overlayAppKitFrame.origin.x,
            y: appKit.y - overlayAppKitFrame.origin.y
        )
    }

    /// Map a normalized rect (top-left origin) into CoreGraphics desktop rect.
    public func normalizedRectToCGDesktop(_ normalizedRect: CGRect) -> CGRect {
        let tl = normalizedToCGDesktop(normalizedRect.origin)
        let br = normalizedToCGDesktop(
            CGPoint(x: normalizedRect.maxX, y: normalizedRect.maxY)
        )
        return CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
    }
}

// MARK: - Immutable Observation & Target Binding

/// Immutable local observation bound to a specific capture frame, session epoch, display transform,
/// Computah lease/snapshot, and target-region pixel hash.
public struct Observation: Equatable, Codable, Sendable {
    public let frameID: UInt64
    public let epoch: UInt64
    public let displayGeneration: UInt64
    public let captureMonotonicNS: UInt64
    public let captureNTPMS: Int64
    public let windowID: UInt64
    public let windowTitle: String
    public let windowBoundsCG: CGRect
    public let transform: CoordinateTransform
    public let leaseID: String?
    public let leaseGeneration: UInt64?
    public let snapshotID: String
    public let regionRevision: UInt64
    /// Fast perceptual hash of the target crop (excluding cursor and companion overlay)
    /// to catch in-place content changes that window-bounds pinning alone misses.
    public let targetRegionHash: UInt64
    public let elementToken: String?
    /// Accessibility elements returned by `computah` for this snapshot.
    public let computahElements: [ComputahElementSummary]
    /// Screenshot-to-window-point calibration returned by `computah` `observe`.
    public let computahScaleX: Double
    public let computahScaleY: Double
    public let computahImageWidth: UInt32?
    public let computahImageHeight: UInt32?
    /// Compact summary of all displays and on-screen windows across the desktop.
    public let desktopContext: String?

    public init(
        frameID: UInt64,
        epoch: UInt64,
        displayGeneration: UInt64,
        captureMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds(),
        captureNTPMS: Int64 = LiveClock.ntpMilliseconds(),
        windowID: UInt64,
        windowTitle: String = "",
        windowBoundsCG: CGRect,
        transform: CoordinateTransform,
        leaseID: String? = nil,
        leaseGeneration: UInt64? = nil,
        snapshotID: String,
        regionRevision: UInt64,
        targetRegionHash: UInt64,
        elementToken: String? = nil,
        computahElements: [ComputahElementSummary] = [],
        computahScaleX: Double = 1.0,
        computahScaleY: Double = 1.0,
        computahImageWidth: UInt32? = nil,
        computahImageHeight: UInt32? = nil,
        desktopContext: String? = nil
    ) {
        self.frameID = frameID
        self.epoch = epoch
        self.displayGeneration = displayGeneration
        self.captureMonotonicNS = captureMonotonicNS
        self.captureNTPMS = captureNTPMS
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowBoundsCG = windowBoundsCG
        self.transform = transform
        self.leaseID = leaseID
        self.leaseGeneration = leaseGeneration
        self.snapshotID = snapshotID
        self.regionRevision = regionRevision
        self.targetRegionHash = targetRegionHash
        self.elementToken = elementToken
        self.computahElements = computahElements
        self.computahScaleX = computahScaleX
        self.computahScaleY = computahScaleY
        self.computahImageWidth = computahImageWidth
        self.computahImageHeight = computahImageHeight
        self.desktopContext = desktopContext
    }

    /// Finds an element summary in this snapshot matching `token`.
    public func element(forToken token: String) -> ComputahElementSummary? {
        computahElements.first { $0.elementToken == token }
    }

    /// Center of an AX element in CoreGraphics global desktop coordinates, if known.
    public func elementCenterCG(forToken token: String) -> CGPoint? {
        guard let bounds = element(forToken: token)?.bounds else { return nil }
        return CGPoint(x: bounds.x + bounds.width * 0.5, y: bounds.y + bounds.height * 0.5)
    }

    /// Finds an editable AX element whose bounds contain `cgPoint`, preferring text fields/areas.
    public func editableElement(atCGPoint cgPoint: CGPoint) -> ComputahElementSummary? {
        let candidates = computahElements.filter { el in
            guard !el.secure, !el.sensitive, let b = el.bounds, b.contains(x: cgPoint.x, y: cgPoint.y) else {
                return false
            }
            return el.verbs.contains("type") || el.verbs.contains("set_value") || el.flags.contains("settable")
        }
        return candidates.min { ($0.bounds?.area ?? .infinity) < ($1.bounds?.area ?? .infinity) }
    }

    /// Converts a CoreGraphics global desktop point inside this window into `computah`'s
    /// screenshot-space pixel coordinates expected by `ActionTarget::Point`.
    public func screenshotPoint(fromCGDesktopPoint cgPoint: CGPoint) -> CGPoint {
        let sx = computahScaleX.isFinite && computahScaleX > 0 ? computahScaleX : 1.0
        let sy = computahScaleY.isFinite && computahScaleY > 0 ? computahScaleY : 1.0
        var px = (Double(cgPoint.x) - Double(windowBoundsCG.origin.x)) / sx
        var py = (Double(cgPoint.y) - Double(windowBoundsCG.origin.y)) / sy
        if let w = computahImageWidth {
            let maxW = Double(w)
            if px > maxW && px <= maxW + 1.0 { px = maxW }
            if px < 0 && px >= -1.0 { px = 0 }
        }
        if let h = computahImageHeight {
            let maxH = Double(h)
            if py > maxH && py <= maxH + 1.0 { py = maxH }
            if py < 0 && py >= -1.0 { py = 0 }
        }
        return CGPoint(x: px, y: py)
    }

    public func matchesLiveTarget(_ live: Observation, boundsTolerance: CGFloat = 2.0) -> Bool {
        guard epoch == live.epoch,
              displayGeneration == live.displayGeneration,
              windowID == live.windowID,
              regionRevision == live.regionRevision,
              targetRegionHash == live.targetRegionHash
        else { return false }

        if let expectedLease = leaseID, expectedLease != live.leaseID {
            return false
        }
        if let expectedGen = leaseGeneration, expectedGen != live.leaseGeneration {
            return false
        }
        if let expectedToken = elementToken, let liveToken = live.elementToken, expectedToken != liveToken {
            return false
        }

        let moved = abs(windowBoundsCG.origin.x - live.windowBoundsCG.origin.x) > boundsTolerance
            || abs(windowBoundsCG.origin.y - live.windowBoundsCG.origin.y) > boundsTolerance
            || abs(windowBoundsCG.size.width - live.windowBoundsCG.size.width) > boundsTolerance
            || abs(windowBoundsCG.size.height - live.windowBoundsCG.size.height) > boundsTolerance
        return !moved
    }
}

// MARK: - Command & Streaming Protocol

public enum CommandUpdateOp: String, Codable, Sendable {
    case begin
    case delta
    case ready
    case cancelled
}

public enum InkPrimitiveKind: String, Codable, Sendable, CaseIterable {
    case circle
    case polyline
    case rect
    case box
    case fill
    case line
    case arc
    case label
    case platter
    /// Hand-drawn arrow; points run from the tail to the head.
    case arrow
    /// Inverse frost spotlight: blurs the rest of the display and irises onto a clear target rect.
    case frost
}

public enum CommandKind: String, Codable, Sendable, CaseIterable {
    // Drawing & glass overlays (never touch OS input)
    case ink, circle, polyline, label, platter, frost, eraseInk, clearAnnotations
    // Interactive floating glass widgets
    case showWidget, dismissWidget
    // Multi-cursor helper orchestration
    case spawnHelper, stopHelper, steerHelper
    // Pointer and keyboard actions through computah
    case move, click, doubleClick, rightClick, drag, scroll, text, hotkey
    // Session control
    case look, wait, task, confirm, cancelConfirmation, openApp

    public var isAnnotationOnly: Bool {
        switch self {
        case .ink, .circle, .polyline, .label, .platter, .frost, .eraseInk, .clearAnnotations,
             .showWidget, .dismissWidget, .spawnHelper, .stopHelper, .steerHelper, .wait, .task:
            return true
        default:
            return false
        }
    }

    public var injectsOSInput: Bool {
        switch self {
        case .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey: return true
        default: return false
        }
    }
}

public enum ConfirmToolOutcome: String, Codable, Equatable, Sendable {
    case approved
    case cancelled
    case timeout
}

public struct InkStyle: Equatable, Codable, Sendable {
    public var colorHex: String
    public var strokeWidth: CGFloat
    public var opacity: CGFloat
    public var smoothing: CGFloat
    public var speedMultiplier: CGFloat
    public var dash: InkDash = .solid

    public init(
        colorHex: String = "#3B82F6",
        strokeWidth: CGFloat = 4.0,
        opacity: CGFloat = 0.94,
        smoothing: CGFloat = 0.42,
        speedMultiplier: CGFloat = 1.0,
        dash: InkDash = .solid
    ) {
        self.dash = dash
        self.colorHex = colorHex
        self.strokeWidth = strokeWidth
        self.opacity = opacity
        self.smoothing = smoothing
        self.speedMultiplier = speedMultiplier
    }
}

public enum InkDash: String, Codable, Sendable {
    case solid, dashed, dotted
}

public struct CommandPayload: Equatable, Codable, Sendable {
    public var points: [CGPoint]
    public var normalizedCoordinates: Bool
    public var inkKind: InkPrimitiveKind?
    public var inkStyle: InkStyle?
    public var fillHex: String?
    public var highlighter: Bool
    public var eraserRadius: CGFloat?
    public var labelFontSize: CGFloat?
    public var labelFontName: String?
    public var labelWeight: LabelWeight? = nil
    /// Corner radius of a label pill, panel or frost cut-out.
    public var cornerRadius: CGFloat?
    public var text: String?
    public var hotkeyChord: String?
    public var labelText: String?
    public var taskTitle: String?
    public var scrollDirection: String?
    public var scrollAmount: Double?
    public var explicitSpeedPtsPerSec: Double?
    public var elementID: UInt32?
    public var elementToken: String?
    public var targetLabel: String?
    /// For a click on a dropdown: the option to pick instead of opening it.
    public var option: String?
    /// Typing at a point: the field has one line and already holds something, which the new text takes the place of.
    public var replacesField = false
    public var targetDisplayID: UInt32?
    /// clear: drawing ids from the desk map, or every drawing when `clearAll`.
    public var clearIDs: [String]? = nil
    public var clearAll: Bool = false
    /// click: bring the clicked window's app to the front (real pointer, foreground).
    public var activateTarget: Bool = false
    /// type: press return once the text is in.
    public var submitAfterTyping: Bool = false
    /// Drawing: the model's own id for it. A stroke with an id already on screen edits that drawing.
    public var drawingID: String? = nil
    /// Drawing: the color the model asked for (nil keeps an edited label's color).
    public var requestedColorHex: String? = nil
    /// Drawing: the opacity the model asked for (nil keeps an edited drawing's).
    public var requestedOpacity: CGFloat? = nil
    public var labelStyle: LabelStyle? = nil
    public var requiresReview: Bool
    public var reviewSummary: String?
    public var beginsTyping: Bool
    public var durationMS: Int?
    public var toolCallID: String?
    /// Optional target rectangle (normalized or CG) for frost spotlights or pressed-well confirms.
    public var targetRect: CGRect? = nil
    /// Interactive glass widget fields (`show_widget` / `dismiss_widget`).
    public var widgetTitle: String? = nil
    public var widgetBlocks: [WidgetBlock]? = nil
    public var widgetHTML: String? = nil
    public var widgetSize: CGSize? = nil
    /// Multi-cursor helper orchestration fields (`spawn_helper` / `stop_helper`).
    public var helperName: String? = nil
    public var helperTask: String? = nil
    public var helperID: String? = nil

    public init(
        points: [CGPoint] = [],
        normalizedCoordinates: Bool = true,
        inkKind: InkPrimitiveKind? = nil,
        inkStyle: InkStyle? = nil,
        fillHex: String? = nil,
        highlighter: Bool = false,
        eraserRadius: CGFloat? = nil,
        labelFontSize: CGFloat? = nil,
        labelFontName: String? = nil,
        cornerRadius: CGFloat? = nil,
        text: String? = nil,
        hotkeyChord: String? = nil,
        labelText: String? = nil,
        taskTitle: String? = nil,
        scrollDirection: String? = nil,
        scrollAmount: Double? = nil,
        explicitSpeedPtsPerSec: Double? = nil,
        elementID: UInt32? = nil,
        elementToken: String? = nil,
        targetLabel: String? = nil,
        targetDisplayID: UInt32? = nil,
        requiresReview: Bool = false,
        reviewSummary: String? = nil,
        beginsTyping: Bool = false,
        durationMS: Int? = nil,
        toolCallID: String? = nil
    ) {
        self.points = points
        self.normalizedCoordinates = normalizedCoordinates
        self.inkKind = inkKind
        self.inkStyle = inkStyle
        self.fillHex = fillHex
        self.highlighter = highlighter
        self.eraserRadius = eraserRadius
        self.labelFontSize = labelFontSize
        self.labelFontName = labelFontName
        self.cornerRadius = cornerRadius
        self.text = text
        self.hotkeyChord = hotkeyChord
        self.labelText = labelText
        self.taskTitle = taskTitle
        self.scrollDirection = scrollDirection
        self.scrollAmount = scrollAmount
        self.explicitSpeedPtsPerSec = explicitSpeedPtsPerSec
        self.elementID = elementID
        self.elementToken = elementToken
        self.targetLabel = targetLabel
        self.targetDisplayID = targetDisplayID
        self.requiresReview = requiresReview
        self.reviewSummary = reviewSummary
        self.beginsTyping = beginsTyping
        self.durationMS = durationMS
        self.toolCallID = toolCallID
    }
}

/// Incremental command update with a begin/delta/ready/cancelled streaming lifecycle,
/// tagged with connection namespace, source observation NTP timestamp, and steering revision.
public struct CommandUpdate: Equatable, Codable, Sendable {
    public let connectionNamespace: UInt64
    public let sequenceID: UInt64
    public let commandID: String
    public let op: CommandUpdateOp
    public let kind: CommandKind
    public let sourceFrameID: UInt64
    public let inputVideoCaptureNTPMilliseconds: Int64
    public let steeringRevision: UInt64
    public let displayGeneration: UInt64
    public let payload: CommandPayload
    public let arrivedMonotonicNS: UInt64

    public init(
        connectionNamespace: UInt64 = 1,
        sequenceID: UInt64,
        commandID: String,
        op: CommandUpdateOp,
        kind: CommandKind,
        sourceFrameID: UInt64,
        inputVideoCaptureNTPMilliseconds: Int64 = LiveClock.ntpMilliseconds(),
        steeringRevision: UInt64 = 0,
        displayGeneration: UInt64 = 0,
        payload: CommandPayload = CommandPayload(),
        arrivedMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        self.connectionNamespace = connectionNamespace
        self.sequenceID = sequenceID
        self.commandID = commandID
        self.op = op
        self.kind = kind
        self.sourceFrameID = sourceFrameID
        self.inputVideoCaptureNTPMilliseconds = inputVideoCaptureNTPMilliseconds
        self.steeringRevision = steeringRevision
        self.displayGeneration = displayGeneration
        self.payload = payload
        self.arrivedMonotonicNS = arrivedMonotonicNS
    }
}

// MARK: - Settings, Presets & Enums

public enum CursorSpeedPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case deliberate
    case balanced
    case fast

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deliberate: return "Deliberate"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }

    /// Reference speed in desktop points/sec calibrated at 600 desktop points (logarithmic curve).
    public var calibratedPointsPerSecond: Double {
        switch self {
        case .deliberate: return 650.0
        case .balanced: return 1350.0
        case .fast: return 10_000.0
        }
    }
}

public enum CursorTreatment: String, Codable, Sendable, CaseIterable, Identifiable {
    case live
    case cua
    case black
    case clickEffects
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .live: return "Live Pointer"
        case .cua: return "Minimal Triangle"
        case .black: return "Classic Dark"
        case .clickEffects: return "Click Rings Only"
        case .system: return "System Cursor (Takeover)"
        }
    }

    public var description: String {
        switch self {
        case .system:
            return "Takes over the macOS pointer while acting. Move your mouse anytime to reclaim it."
        default:
            return "Keeps your physical pointer parked while the companion cursor points and draws."
        }
    }
}

public enum CursorMotionState: String, Codable, Sendable {
    case stationary
    case approach
    case flight
    case tracking
    case slow
}

public enum VoiceState: String, Codable, Sendable {
    case off
    case starting
    case listening
    case muted
    case paused
    case unavailable
}

public enum ConnectionHealth: String, Codable, Sendable {
    case normal
    case slow
    case reconnecting
    case offlineRehearsal
}

public enum ReasoningEffort: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    case low
    case medium
    case high

    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum ModelSpeedTier: String, Codable, Sendable, CaseIterable, Identifiable {
    case `default`
    case fast

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .default: return "Default"
        case .fast: return "Fast"
        }
    }
}

public enum ModelProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case offlineRehearsal
    case openAIResponses
    case anthropic
    case gemini
    case openRouter
    case customCompatible

    public var id: String { rawValue }

    /// Live providers shown in onboarding and Settings.
    public static let configurableLiveProviders: [ModelProviderKind] = [
        .openAIResponses,
        .anthropic,
        .gemini,
        .openRouter,
        .customCompatible
    ]

    public var shortName: String {
        switch self {
        case .offlineRehearsal: return "Practice"
        case .openAIResponses: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        case .openRouter: return "OpenRouter"
        case .customCompatible: return "Local / Compatible"
        }
    }

    public var displayName: String {
        switch self {
        case .offlineRehearsal: return "Offline Practice"
        case .openAIResponses: return "OpenAI (Default)"
        case .anthropic: return "Anthropic (Claude)"
        case .gemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .customCompatible: return "Local / OpenAI-Compatible"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .offlineRehearsal: return "gpt-6.1-terra (rehearsal)"
        case .openAIResponses: return "gpt-6.1-terra"
        case .anthropic: return "claude-sonnet-5-5"
        case .gemini: return "gemini-3.8-flash"
        case .openRouter: return "anthropic/claude-sonnet-5.5"
        case .customCompatible: return ""
        }
    }

    public var suggestedModelIDs: [String] {
        switch self {
        case .offlineRehearsal:
            return ["gpt-6.1-terra (rehearsal)"]
        case .openAIResponses:
            return ["gpt-6.1-terra"]
        case .anthropic:
            return ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"]
        case .gemini:
            return ["gemini-3.8-flash", "gemini-4-carbon", "gemini-4-neon"]
        case .openRouter:
            return [
                "anthropic/claude-sonnet-5.5",
                "anthropic/claude-haiku-5.5",
                "google/gemini-3.8-flash",
                "openai/gpt-6.1-terra"
            ]
        case .customCompatible:
            return []
        }
    }

    public var defaultEndpointURL: String {
        switch self {
        case .offlineRehearsal: return "local://rehearsal"
        case .openAIResponses: return "wss://api.openai.com/v1/responses"
        case .anthropic: return "https://api.anthropic.com/v1/messages"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/models"
        case .openRouter: return "https://openrouter.ai/api/v1/chat/completions"
        case .customCompatible: return "http://127.0.0.1:11434/v1"
        }
    }

    public var apiKeyPageURL: URL? {
        switch self {
        case .openAIResponses: return URL(string: "https://platform.openai.com/api-keys")
        case .anthropic: return URL(string: "https://console.anthropic.com/settings/keys")
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")
        case .openRouter: return URL(string: "https://openrouter.ai/keys")
        case .offlineRehearsal, .customCompatible: return nil
        }
    }

    public var envVarName: String? {
        switch self {
        case .offlineRehearsal: return nil
        case .openAIResponses: return "OPENAI_API_KEY"
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .gemini: return "GEMINI_API_KEY"
        case .openRouter: return "OPENROUTER_API_KEY"
        case .customCompatible: return "COMPUTAH_COMPATIBLE_API_KEY"
        }
    }

    public var requiresAPIKey: Bool {
        switch self {
        case .offlineRehearsal, .customCompatible: return false
        case .openAIResponses, .anthropic, .gemini, .openRouter: return true
        }
    }

    public var usesPersistentWebSocket: Bool {
        self == .openAIResponses
    }

    public var supportsNativeAudio: Bool {
        self == .openAIResponses
    }

    public var capabilityDisclosure: String {
        switch self {
        case .offlineRehearsal:
            return "100% local deterministic script & steering engine. Zero network traffic, zero spend."
        case .openAIResponses:
            return "Persistent Responses WebSocket (gpt-6.1-terra, Fast tier) with screen preloading, native mid-turn steering, and GPT-Live-Transcribe voice."
        case .anthropic:
            return "Streaming Messages API over HTTPS with full vision and tool streaming. Uses On-Device voice by default; follow-ups steer the next step."
        case .gemini:
            return "Streaming Gemini API over HTTPS with vision and tool calling. Uses On-Device voice by default; follow-ups steer the next step."
        case .openRouter:
            return "Streaming Chat Completions via OpenRouter with vision and tool calling. Uses On-Device voice by default; follow-ups steer the next step."
        case .customCompatible:
            return "Any OpenAI-compatible Chat Completions server (Ollama, LM Studio, vLLM, or custom). No API key needed for localhost; frames stay local on loopback."
        }
    }

    public static func isLocalEndpoint(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return false }
        if ["localhost", "::1", "[::1]"].contains(host) { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy {
            guard let value = UInt8($0) else { return false }
            return String(value) == $0
        }
    }
}

public enum TranscriptionBackendKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case appleOnDevice
    case gptLiveTranscribe
    case offlineStub

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleOnDevice: return "Apple On-Device"
        case .gptLiveTranscribe: return "gpt-live-transcribe (WebSocket)"
        case .offlineStub: return "Offline Test Stub"
        }
    }
}

public struct ModelConfiguration: Equatable, Codable, Sendable {
    public var provider: ModelProviderKind
    public var modelID: String
    public var reasoningEffort: ReasoningEffort
    public var speedTier: ModelSpeedTier
    public var endpointURL: String
    public var streamID: String
    public var promptCacheKey: String
    public var imageMaxSide: Int
    /// Explicitly false by default so no real data is ever sent without user opt-in.
    public var allowNetworkTransmission: Bool

    public init(
        provider: ModelProviderKind = .offlineRehearsal,
        modelID: String = "gpt-6.1-terra",
        reasoningEffort: ReasoningEffort = .low,
        speedTier: ModelSpeedTier = .fast,
        endpointURL: String = "wss://api.openai.com/v1/responses",
        streamID: String = "main",
        promptCacheKey: String = "computah-live-terra-v1",
        imageMaxSide: Int = 1024,
        allowNetworkTransmission: Bool = false
    ) {
        self.provider = provider
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.speedTier = speedTier
        self.endpointURL = endpointURL
        self.streamID = streamID
        self.promptCacheKey = promptCacheKey
        self.imageMaxSide = imageMaxSide
        self.allowNetworkTransmission = allowNetworkTransmission
    }

    /// Effort none: the step probe measured 495 ms of model time per step against 647 ms at low,
    /// with every click still on target.
    public static let preferredTerraFast = ModelConfiguration(
        provider: .openAIResponses,
        modelID: "gpt-6.1-terra",
        reasoningEffort: .none,
        speedTier: .fast,
        endpointURL: "wss://api.openai.com/v1/responses",
        streamID: "main",
        promptCacheKey: "computah-live-terra-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    /// The native-audio model over a Realtime WebSocket. It hears the mic and calls the same tools.
    public static let realtimeNative = ModelConfiguration(
        provider: .openAIResponses,
        modelID: "gpt-realtime-2.1",
        reasoningEffort: .low,
        speedTier: .default,
        endpointURL: "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1",
        streamID: "main",
        promptCacheKey: "computah-live-realtime-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    public var isRealtime: Bool { provider == .openAIResponses && endpointURL.contains("/v1/realtime") }
    public var isLocalEndpoint: Bool { ModelProviderKind.isLocalEndpoint(endpointURL) }
    public var requiresAPIKey: Bool { provider.requiresAPIKey }

    public static let defaultAnthropic = ModelConfiguration(
        provider: .anthropic,
        modelID: ModelProviderKind.anthropic.defaultModelID,
        reasoningEffort: .none,
        speedTier: .default,
        endpointURL: ModelProviderKind.anthropic.defaultEndpointURL,
        streamID: "main",
        promptCacheKey: "computah-live-anthropic-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    public static let defaultGemini = ModelConfiguration(
        provider: .gemini,
        modelID: ModelProviderKind.gemini.defaultModelID,
        reasoningEffort: .none,
        speedTier: .default,
        endpointURL: ModelProviderKind.gemini.defaultEndpointURL,
        streamID: "main",
        promptCacheKey: "computah-live-gemini-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    public static let defaultOpenRouter = ModelConfiguration(
        provider: .openRouter,
        modelID: ModelProviderKind.openRouter.defaultModelID,
        reasoningEffort: .none,
        speedTier: .default,
        endpointURL: ModelProviderKind.openRouter.defaultEndpointURL,
        streamID: "main",
        promptCacheKey: "computah-live-openrouter-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    public static let defaultLocalCompatible = ModelConfiguration(
        provider: .customCompatible,
        modelID: ModelProviderKind.customCompatible.defaultModelID,
        reasoningEffort: .none,
        speedTier: .default,
        endpointURL: ModelProviderKind.customCompatible.defaultEndpointURL,
        streamID: "main",
        promptCacheKey: "computah-live-local-v1",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )

    public static func defaultConfiguration(for provider: ModelProviderKind) -> ModelConfiguration {
        switch provider {
        case .offlineRehearsal: return .defaultOfflineRehearsal
        case .openAIResponses: return .preferredTerraFast
        case .anthropic: return .defaultAnthropic
        case .gemini: return .defaultGemini
        case .openRouter: return .defaultOpenRouter
        case .customCompatible: return .defaultLocalCompatible
        }
    }

    public static let defaultOfflineRehearsal = ModelConfiguration(
        provider: .offlineRehearsal,
        modelID: "gpt-6.1-terra (rehearsal)",
        reasoningEffort: .low,
        speedTier: .fast,
        endpointURL: "local://rehearsal",
        streamID: "main",
        promptCacheKey: "computah-live-rehearsal",
        imageMaxSide: 1024,
        allowNetworkTransmission: false
    )
}

public struct CompanionPreferences: Equatable, Codable, Sendable {
    private static let currentVoiceBackendMigrationVersion = 1

    public var model: ModelConfiguration = .defaultOfflineRehearsal
    public var transcriptionBackend: TranscriptionBackendKind = .appleOnDevice {
        didSet { voiceBackendMigrationVersion = Self.currentVoiceBackendMigrationVersion }
    }
    /// Persisted one-time migration marker: pre-migration files omit this key (`0` via defaults),
    /// upgrading legacy OpenAI `appleOnDevice` setups once to `gptLiveTranscribe` without overriding
    /// an explicit later choice to use on-device transcription.
    public var voiceBackendMigrationVersion: Int = 0
    public var cursorSpeed: CursorSpeedPreset = .balanced
    public var cursorTreatment: CursorTreatment = .live
    public var showLatencyHUD: Bool = false
    public var reduceMotionOverride: Bool = false
    public var pointerQuietPeriodMS: Int = 250
    public var keyboardQuietPeriodMS: Int = 350
    public var clickQuietPeriodMS: Int = 200
    public var rasterSmoothing: CGFloat = 0.42
    public var rasterSpeedMultiplier: CGFloat = 1.0
    public var voiceCuesEnabled: Bool = true
    public var audioWindowSeconds: Double = 8.0
    /// The command-line override lasts one launch. Only the user's setting persists.
    public var readOnlyGuidanceOnly: Bool = false
    public internal(set) var sharedApplicationID: String?
    /// The preference store merges only keys present in encoded defaults.
    private var sharingBundleID = ""
    public var preferredSharedApplicationID: String? {
        get { sharingBundleID.isEmpty ? nil : sharingBundleID }
        set { sharingBundleID = newValue ?? "" }
    }
    public var preferredExcludedApplicationIDs: [String] = []
    public internal(set) var excludedApplicationIDs: [String] = []
    public var speakReplies = false
    public var speechLocaleIdentifier = "en-US"
    public var guideOnlyEnabled = false
    public var useOfflinePractice = false
    public var compatibleServerIsKeyless = false
    public var guideOnly: Bool {
        get { sharedApplicationID != nil || !excludedApplicationIDs.isEmpty || readOnlyGuidanceOnly || guideOnlyEnabled }
        set { guideOnlyEnabled = newValue }
    }
    /// When enabled, the main task can request foreground control for actions.
    public var preferForegroundControl: Bool = true
    /// Let screen recordings show our overlays. Terra's screenshots leave them out either way.
    public var showOverlaysInRecordings: Bool = false
    /// `.transcribe`: GPT-Live-Transcribe turns speech into words for Terra. `.native`: the realtime
    /// model hears the mic itself and acts with the same tools.
    public var voiceMode: VoiceMode = .transcribe
    /// Live model spending stops at this total, in US dollars.
    public var spendCapUSD: Double = 30
    /// Silence that ends a spoken turn.
    public var endOfSpeechSilenceMS: Int = VoiceActivityMeter.defaultEndSilenceMS
    /// Longer silence used while the live transcript ends mid-phrase ("open the", "and").
    public var endOfSpeechHoldMS: Int = VoiceActivityMeter.defaultHoldSilenceMS
    /// Optional parallel helper agents (off by default; enable in Settings).
    public var enableHelpers: Bool = false
    /// Listen for a spoken wake word on this Mac (off until the person turns it on).
    public var wakeWordEnabled: Bool = false
    public var wakeWords: [String] = ["computer"]
    public var wakeWordSensitivity: WakeWordSensitivity = .balanced
    /// Include user-authored per-app instructions when that app is active or visible on screen.
    public var appNotesEnabled: Bool = true

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case model, transcriptionBackend, voiceBackendMigrationVersion
        case cursorSpeed, cursorTreatment, showLatencyHUD, reduceMotionOverride
        case pointerQuietPeriodMS, keyboardQuietPeriodMS, clickQuietPeriodMS
        case rasterSmoothing, rasterSpeedMultiplier, voiceCuesEnabled, audioWindowSeconds
        case readOnlyGuidanceOnly, sharedApplicationID, sharingBundleID
        case preferredExcludedApplicationIDs, excludedApplicationIDs
        case speakReplies, speechLocaleIdentifier, guideOnlyEnabled
        case useOfflinePractice, compatibleServerIsKeyless
        case preferForegroundControl, showOverlaysInRecordings, voiceMode
        case spendCapUSD, endOfSpeechSilenceMS, endOfSpeechHoldMS
        case enableHelpers, wakeWordEnabled, wakeWords, wakeWordSensitivity
        case appNotesEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CompanionPreferences()
        model = try c.decodeIfPresent(ModelConfiguration.self, forKey: .model) ?? d.model
        transcriptionBackend = try c.decodeIfPresent(TranscriptionBackendKind.self, forKey: .transcriptionBackend) ?? d.transcriptionBackend
        voiceBackendMigrationVersion = try c.decodeIfPresent(Int.self, forKey: .voiceBackendMigrationVersion) ?? 0
        cursorSpeed = try c.decodeIfPresent(CursorSpeedPreset.self, forKey: .cursorSpeed) ?? d.cursorSpeed
        cursorTreatment = try c.decodeIfPresent(CursorTreatment.self, forKey: .cursorTreatment) ?? d.cursorTreatment
        showLatencyHUD = try c.decodeIfPresent(Bool.self, forKey: .showLatencyHUD) ?? d.showLatencyHUD
        reduceMotionOverride = try c.decodeIfPresent(Bool.self, forKey: .reduceMotionOverride) ?? d.reduceMotionOverride
        pointerQuietPeriodMS = try c.decodeIfPresent(Int.self, forKey: .pointerQuietPeriodMS) ?? d.pointerQuietPeriodMS
        keyboardQuietPeriodMS = try c.decodeIfPresent(Int.self, forKey: .keyboardQuietPeriodMS) ?? d.keyboardQuietPeriodMS
        clickQuietPeriodMS = try c.decodeIfPresent(Int.self, forKey: .clickQuietPeriodMS) ?? d.clickQuietPeriodMS
        rasterSmoothing = try c.decodeIfPresent(CGFloat.self, forKey: .rasterSmoothing) ?? d.rasterSmoothing
        rasterSpeedMultiplier = try c.decodeIfPresent(CGFloat.self, forKey: .rasterSpeedMultiplier) ?? d.rasterSpeedMultiplier
        voiceCuesEnabled = try c.decodeIfPresent(Bool.self, forKey: .voiceCuesEnabled) ?? d.voiceCuesEnabled
        audioWindowSeconds = try c.decodeIfPresent(Double.self, forKey: .audioWindowSeconds) ?? d.audioWindowSeconds
        readOnlyGuidanceOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnlyGuidanceOnly) ?? d.readOnlyGuidanceOnly
        sharedApplicationID = try c.decodeIfPresent(String.self, forKey: .sharedApplicationID)
        sharingBundleID = try c.decodeIfPresent(String.self, forKey: .sharingBundleID) ?? ""
        preferredExcludedApplicationIDs = try c.decodeIfPresent([String].self, forKey: .preferredExcludedApplicationIDs) ?? d.preferredExcludedApplicationIDs
        excludedApplicationIDs = try c.decodeIfPresent([String].self, forKey: .excludedApplicationIDs) ?? d.excludedApplicationIDs
        speakReplies = try c.decodeIfPresent(Bool.self, forKey: .speakReplies) ?? d.speakReplies
        speechLocaleIdentifier = try c.decodeIfPresent(String.self, forKey: .speechLocaleIdentifier) ?? d.speechLocaleIdentifier
        guideOnlyEnabled = try c.decodeIfPresent(Bool.self, forKey: .guideOnlyEnabled) ?? d.guideOnlyEnabled
        useOfflinePractice = try c.decodeIfPresent(Bool.self, forKey: .useOfflinePractice) ?? d.useOfflinePractice
        compatibleServerIsKeyless = try c.decodeIfPresent(Bool.self, forKey: .compatibleServerIsKeyless) ?? d.compatibleServerIsKeyless
        preferForegroundControl = try c.decodeIfPresent(Bool.self, forKey: .preferForegroundControl) ?? d.preferForegroundControl
        showOverlaysInRecordings = try c.decodeIfPresent(Bool.self, forKey: .showOverlaysInRecordings) ?? d.showOverlaysInRecordings
        voiceMode = try c.decodeIfPresent(VoiceMode.self, forKey: .voiceMode) ?? d.voiceMode
        spendCapUSD = try c.decodeIfPresent(Double.self, forKey: .spendCapUSD) ?? d.spendCapUSD
        endOfSpeechSilenceMS = try c.decodeIfPresent(Int.self, forKey: .endOfSpeechSilenceMS) ?? d.endOfSpeechSilenceMS
        endOfSpeechHoldMS = try c.decodeIfPresent(Int.self, forKey: .endOfSpeechHoldMS) ?? d.endOfSpeechHoldMS
        enableHelpers = try c.decodeIfPresent(Bool.self, forKey: .enableHelpers) ?? d.enableHelpers
        wakeWordEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled) ?? d.wakeWordEnabled
        wakeWords = try c.decodeIfPresent([String].self, forKey: .wakeWords) ?? d.wakeWords
        wakeWordSensitivity = try c.decodeIfPresent(WakeWordSensitivity.self, forKey: .wakeWordSensitivity) ?? d.wakeWordSensitivity
        appNotesEnabled = try c.decodeIfPresent(Bool.self, forKey: .appNotesEnabled) ?? d.appNotesEnabled

        if voiceBackendMigrationVersion < Self.currentVoiceBackendMigrationVersion {
            if model.provider == .openAIResponses,
               !useOfflinePractice,
               transcriptionBackend == .appleOnDevice {
                transcriptionBackend = .gptLiveTranscribe
            }
            voiceBackendMigrationVersion = Self.currentVoiceBackendMigrationVersion
        }
    }
}

/// `.room` filters low rumble and needs a louder voice, for desks with fans or AC.
public enum WakeWordSensitivity: String, Codable, Sendable, CaseIterable, Identifiable {
    case balanced
    case room

    public var id: String { rawValue }
    public var displayName: String { self == .room ? "Room" : "Balanced" }
}

public enum AgentPhase: Equatable, Sendable {
    case idle, thinking, acting
}

public enum VoiceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case transcribe
    case native

    public var id: String { rawValue }
}

// MARK: - Interruption, Rejection & Action Review

public enum InterruptionReason: String, Codable, Sendable {
    case physicalPointerMoved = "pointer_interrupted"
    case physicalClick = "click_interrupted"
    case physicalKeystroke = "direct_key"
    case escapeKey = "escape"
    case stopButton = "stop_composer"
    case stopShortcut = "stop_shortcut"
    case userSteering = "steering"
    case displayChanged = "display_changed"
    case screenLocked = "screen_locked"
    case secureInputActive = "secure_input"
    case windowLost = "window_lost"
    case permissionRevoked = "permission_revoked"
    case disconnected = "disconnected"
}

public enum SessionRejectionReason: String, Codable, Sendable, Error {
    case staleConnectionNamespace = "stale_connection_namespace"
    case staleEpoch = "stale_epoch"
    case staleSteeringRevision = "stale_steering_revision"
    case staleDisplayGeneration = "stale_display_generation"
    case duplicateOrOutOfOrderSequence = "duplicate_or_out_of_order_sequence"
    case unknownSourceObservation = "unknown_source_observation"
    case targetMovedOrContentChanged = "target_moved_or_content_changed"
    case pendingReviewBlocksExecution = "pending_review"
    case quietPeriodActive = "quiet_period_active"
    case readOnlyModeActive = "read_only_mode"
    case secureInputOrLocked = "secure_input_or_locked"
    case cancelled = "cancelled"
    case unacknowledgedReconnectReplayBlocked = "unacknowledged_reconnect_replay_blocked"
    case previewCannotInjectInput = "preview_cannot_inject_input"
}

public struct ActionReviewRequest: Equatable, Identifiable, Codable, Sendable {
    public let id: String
    public let commandID: String
    public let kind: CommandKind
    public let title: String
    public let summary: String
    public let targetDescription: String
    public let sourceObservation: Observation
    public let requestedAtMonotonicNS: UInt64

    public init(
        id: String = UUID().uuidString,
        commandID: String,
        kind: CommandKind,
        title: String,
        summary: String,
        targetDescription: String,
        sourceObservation: Observation,
        requestedAtMonotonicNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        self.id = id
        self.commandID = commandID
        self.kind = kind
        self.title = title
        self.summary = summary
        self.targetDescription = targetDescription
        self.sourceObservation = sourceObservation
        self.requestedAtMonotonicNS = requestedAtMonotonicNS
    }
}

public enum ReviewDecision: String, Codable, Sendable {
    case approved
    case approvedWithVoice
    case denied
    case cancelledByTakeover
}

// MARK: - Telemetry & Latency Qualification

public struct CommandTimingSample: Equatable, Codable, Sendable {
    public let commandID: String
    public let kind: CommandKind
    public let captureToReadyMS: Double
    public let readyToStartMS: Double
    public let executionMS: Double
    public let pictureAgeAtResponseMS: Double

    public init(
        commandID: String,
        kind: CommandKind,
        captureToReadyMS: Double,
        readyToStartMS: Double,
        executionMS: Double,
        pictureAgeAtResponseMS: Double
    ) {
        self.commandID = commandID
        self.kind = kind
        self.captureToReadyMS = captureToReadyMS
        self.readyToStartMS = readyToStartMS
        self.executionMS = executionMS
        self.pictureAgeAtResponseMS = pictureAgeAtResponseMS
    }
}

public struct LiveTelemetrySnapshot: Equatable, Codable, Sendable {
    public var capturedFrames: UInt64 = 0
    public var droppedFrames: UInt64 = 0
    public var dispatchedFrames: UInt64 = 0
    public var acceptedCommands: UInt64 = 0
    public var executedActions: UInt64 = 0
    public var staleCommandsRejected: UInt64 = 0
    public var duplicateCompletionsRejected: UInt64 = 0
    public var steeringInterruptions: UInt64 = 0
    public var physicalTakeovers: UInt64 = 0
    public var clicks: UInt64 = 0
    public var keyPresses: UInt64 = 0
    public var charactersTyped: UInt64 = 0
    public var lastPictureAgeMS: Double = 0
    public var lastFirstVisibleMarkMS: Double = 0
    public var lastSteeringCancelMS: Double = 0
    public var renderFPS: Double = 60.0
    public var timingSamples: [CommandTimingSample] = []
    public var steeringCancelSamplesMS: [Double] = []
    public var renderFrameSamplesMS: [Double] = []

    public init() {}

    public static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

}

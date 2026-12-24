import CoreGraphics
import Foundation

public enum CommandKind: String, Codable, Sendable, CaseIterable {
    // Drawing & glass overlays (never touch OS input)
    case ink, circle, polyline, label, platter, frost, eraseInk, clearAnnotations
    // Interactive floating glass widgets
    case showWidget
    // Multi-cursor helper orchestration
    case spawnHelper, stopHelper, steerHelper
    // Pointer and keyboard actions through computah
    case move, hover, click, doubleClick, rightClick, drag, scroll, text, hotkey
    // Session control
    case look, wait, task, confirm, cancelConfirmation, openApp, placeWindow, menuCommand

    public var isAnnotationOnly: Bool {
        switch self {
        case .ink, .circle, .polyline, .label, .platter, .frost, .eraseInk, .clearAnnotations,
             .showWidget, .spawnHelper, .stopHelper, .steerHelper, .wait, .task:
            return true
        default:
            return false
        }
    }

    /// Does something in an app, which Guide only doesn't allow.
    public var actsInApps: Bool {
        switch self {
        case .hover, .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey, .openApp, .placeWindow, .menuCommand: return true
        default: return false
        }
    }
}

public enum CommandUpdateOp: String, Codable, Sendable {
    case begin
    case delta
    case ready
    case cancelled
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
    /// A click on a full-screen toolbar: it only takes real clicks, and never the keyboard.
    public var onFullScreenBar = false
    /// For a click: "cmd" adds to a selection, "shift" extends it.
    public var heldKey: String?
    /// Typing at a point: the field has one line and already holds something, which the new text takes the place of.
    public var replacesField = false
    /// Line breaks go in as Shift-Return: in a chat box plain Return would send what is there so far.
    public var softLineBreaks = false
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

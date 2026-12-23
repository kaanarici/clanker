import CoreGraphics
import Foundation

public struct RenderedInkStroke: Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: InkPrimitiveKind
    public var style: InkStyle
    public var rawControlPoints: [CGPoint]
    public var samples: [InkRibbonSample]
    public var revealedCount: Int
    public var isFinalized: Bool
    public var isCancelled: Bool
    public var cancelFade: CGFloat
    public var createdAtSec: Double
    public var completedAtSec: Double?
    /// Fractional samples carried between ticks so drawing speed is independent of frame rate.
    public var revealCarry: Double = 0
    /// Interior colour for closed shapes (circle, rect, box, fill), "#RRGGBB" or "#RRGGBBAA".
    public var fillHex: String? = nil
    /// Highlighter: a wide translucent marker drawn beneath text and ink.
    public var highlighter: Bool = false
    /// Sample indices removed by the eraser; segments touching them are not drawn.
    public var erasedSamples: Set<Int> = []
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    public var visibleSamples: ArraySlice<InkRibbonSample> {
        let count = min(revealedCount, samples.count)
        return samples[0..<max(0, count)]
    }
}

public struct CalloutLabelState: Equatable, Identifiable, Sendable {
    public let id: String
    public var anchorCG: CGPoint
    public var fullText: String
    public var revealedCharacters: Int
    public var createdAtSec: Double
    /// 1 while shown; falls to 0 as the label is dismissed.
    public var opacity: CGFloat
    public var isCancelled: Bool
    /// Text colour; nil picks whichever reads best on the pill.
    public var colorHex: String? = nil
    /// Pill (or panel) colour; nil uses the style's own.
    public var fillHex: String? = nil
    public var fontSize: CGFloat = 15
    public var weight: LabelWeight = .regular
    /// The opacity the agent asked for, apart from the dismiss fade.
    public var baseOpacity: CGFloat = 1
    /// Set for panels: a glass panel behind the text, in desktop CG points.
    public var platterRect: CGRect? = nil
    /// Shown whole at once (Reduce Motion).
    public var writtenInstantly: Bool = false
    /// Font family or PostScript name; nil uses the system font.
    public var fontName: String? = nil
    /// Corner radius of the pill or panel; nil means fully rounded (panels up to 22 pt).
    public var cornerRadius: CGFloat? = nil
    public var style: LabelStyle = .light
    /// Set when an edit changes how the label looks or where it sits, with the look before it.
    public var restyledAtSec: Double? = nil
    public var previousLook: LabelLook? = nil
    /// The point the label's connector line runs to; nil draws no line.
    public var tetherAnchorCG: CGPoint? = nil
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    public var visibleText: String {
        guard revealedCharacters > 0 else { return "" }
        if revealedCharacters >= fullText.count { return fullText }
        return String(fullText.prefix(revealedCharacters))
    }

    public var look: LabelLook {
        get {
            LabelLook(anchorCG: anchorCG, text: fullText, colorHex: colorHex, fillHex: fillHex, fontSize: fontSize,
                      weight: weight, fontName: fontName, style: style, baseOpacity: baseOpacity,
                      cornerRadius: cornerRadius, tetherAnchorCG: tetherAnchorCG)
        }
        set {
            anchorCG = newValue.anchorCG; fullText = newValue.text; colorHex = newValue.colorHex; fillHex = newValue.fillHex
            fontSize = newValue.fontSize; weight = newValue.weight; fontName = newValue.fontName; style = newValue.style
            baseOpacity = newValue.baseOpacity; cornerRadius = newValue.cornerRadius; tetherAnchorCG = newValue.tetherAnchorCG
        }
    }
}

/// What a label looks like, so an edit can animate from the old look to the new one.
public struct LabelLook: Equatable, Sendable {
    public var anchorCG: CGPoint
    public var text: String
    public var colorHex: String?
    public var fillHex: String?
    public var fontSize: CGFloat
    public var weight: LabelWeight
    public var fontName: String?
    public var style: LabelStyle
    public var baseOpacity: CGFloat
    public var cornerRadius: CGFloat?
    public var tetherAnchorCG: CGPoint?
}

/// How a label is drawn: light text with a dark halo, dark text with a light halo, or plain text.
public enum LabelStyle: String, Codable, Sendable, CaseIterable {
    case light, dark, plain
}

public enum LabelWeight: String, Codable, Sendable {
    case regular, medium, semibold, bold, heavy
}

/// An inverse spotlight: the rest of the display frosts over while a crystal-clear window
/// irises onto `targetRectCG` with a luminous glass rim.
public struct FrostSpotlightState: Equatable, Identifiable, Sendable {
    public let id: String
    public var targetRectCG: CGRect
    public var createdAtSec: Double
    public var isCancelled: Bool
    public var cancelFade: CGFloat
    public var ownerID: String?
    public var accentColor: AgentColor
    /// Rim colour and corner radius the agent asked for; nil uses its identity colour and a soft corner.
    public var colorHex: String? = nil
    public var cornerRadius: CGFloat? = nil

    public init(
        id: String,
        targetRectCG: CGRect,
        createdAtSec: Double,
        isCancelled: Bool = false,
        cancelFade: CGFloat = 1.0,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) {
        self.id = id
        self.targetRectCG = targetRectCG
        self.createdAtSec = createdAtSec
        self.isCancelled = isCancelled
        self.cancelFade = cancelFade
        self.ownerID = ownerID
        self.accentColor = accentColor
    }

    /// Cubic ease-out iris progress (0 = full screen, 1 = focused around targetRectCG).
    public func irisProgress(at nowSec: Double, reduceMotion: Bool = false) -> Double {
        if reduceMotion { return Double(cancelFade) }
        let t = min(1, max(0, (nowSec - createdAtSec) / 0.38))
        let eased = 1 - pow(1 - t, 3)
        return eased * Double(cancelFade)
    }
}

public struct ClickRipple: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let centerCG: CGPoint
    public let createdAtSec: Double
    public let durationSec: Double
    public let isRightClick: Bool

    public func progress(at nowSec: Double) -> CGFloat {
        let elapsed = nowSec - createdAtSec
        guard durationSec > 0 else { return 1 }
        return CGFloat(min(1.0, max(0.0, elapsed / durationSec)))
    }

    public func isExpired(at nowSec: Double) -> Bool {
        (nowSec - createdAtSec) >= durationSec
    }
}

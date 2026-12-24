import CoreGraphics
import Foundation

public struct OverlayWidgetState: Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var blocks: [WidgetBlock]
    public var html: String
    public var anchorCG: CGPoint
    public var size: CGSize
    public var phase: WidgetPhase
    public var createdAtSec: Double
    public var readyAtSec: Double?
    public var buildingCallID: String?
    public var ownerID: String?
    public var accentColor: AgentColor
    public var pinned: Bool

    public static let minSize = CGSize(width: 240, height: 150)
    public static let maxSize = CGSize(width: 720, height: 600)
    public static let defaultSize = CGSize(width: 390, height: 300)

    public init(
        id: String,
        title: String,
        blocks: [WidgetBlock] = [],
        html: String = "",
        anchorCG: CGPoint,
        size: CGSize = OverlayWidgetState.defaultSize,
        phase: WidgetPhase = .building,
        createdAtSec: Double = LiveClock.monotonicSeconds(),
        readyAtSec: Double? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        pinned: Bool = false
    ) {
        self.id = id
        self.title = title
        self.blocks = blocks
        self.html = html
        self.anchorCG = anchorCG
        self.size = Self.clampedSize(size)
        self.phase = phase
        self.createdAtSec = createdAtSec
        self.readyAtSec = readyAtSec
        self.ownerID = ownerID
        self.accentColor = accentColor
        self.pinned = pinned
    }

    /// Estimate complete native rows once at commit. Long text and web content retain scrolling.
    public static func fittedSize(_ requested: CGSize, blocks: [WidgetBlock]) -> CGSize {
        let size = clampedSize(requested)
        guard !blocks.isEmpty else { return size }
        let compact = blocks.filter { if case .metric = $0 { return true }; return false }.count > 1
        var height = 32 + 12 * (blocks.count - 1)
        for block in blocks {
            switch block {
            case .metric: height += compact ? 24 : 51
            case .picker: height += 56
            case .toggle: height += 24
            case .slider: height += 48
            case .actions: height += 34
            case .checklist(let items): height += items.count * 26
            case .chart(let style, let points, let formula, let h):
                if ["horizontal", "bar", "horizontal_bar"].contains(style), (1...5).contains(points.count),
                   formula == nil, points.allSatisfy({ $0.y >= 0 }) {
                    height += points.count * 40
                } else {
                    height += Int(min(240, max(96, h ?? 128))) + 24
                }
            case .text(let body, _):
                let capacity = max(14, Int((size.width - 56) / 7))
                height += max(1, (body.count + capacity - 1) / capacity) * 19
            case .html: return size
            }
        }
        return clampedSize(CGSize(width: size.width, height: CGFloat(height)))
    }

    public static func clampedSize(_ raw: CGSize) -> CGSize {
        CGSize(
            width: min(maxSize.width, max(minSize.width, raw.width.isFinite ? raw.width : defaultSize.width)),
            height: min(maxSize.height, max(minSize.height, raw.height.isFinite ? raw.height : defaultSize.height))
        )
    }
}

public enum WidgetPhase: String, Codable, Equatable, Sendable {
    /// Streaming arguments from the model: shows a frosted Liquid Glass shimmer card (or blocks as they arrive).
    case building
    /// Widget is complete and live.
    case ready
}

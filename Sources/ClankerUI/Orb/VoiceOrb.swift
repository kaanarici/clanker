import AppKit
import ClankerCore

/// The orb is the voice: it is on screen only while the mic is on. Typing, the bar and the work pill
/// stand on their own, centred on the orb's spot, so the Dock flight, the cursor's home and the hover
/// zone keep one point. A typed composer still leaves the Dock tile as its orb, and widens into the bar.
package enum VoiceOrb {
    /// The bar's one-line height (its minimum).
    static let barHeight: CGFloat = 40
    /// One width, empty or full: text wraps at a fixed measure, so the caret and the bar's edges never
    /// jump as words arrive.
    package static let barWidth: CGFloat = 290
    /// How far the orb rests over the voice pill's top edge.
    static let pillOverlap: CGFloat = 5

    package static func shows(_ voice: VoiceState) -> Bool {
        voice == .starting || voice == .listening || voice == .muted
    }

    /// With voice: 0 for most of the flight, then eases to 1 while the orb is still slowing into its spot,
    /// so the pill grows out from under it as it arrives rather than after.
    static func arrival(_ progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - 0.68) / 0.32))
        return t * t * (3 - 2 * t)
    }

    /// Where the bar or pill starts below the orb's top edge.
    static func contentTop(orb: Bool, expanded: Bool) -> CGFloat {
        let size = ComposerPanelController.orbSize
        if orb { return expanded ? size + 6 : size - pillOverlap }
        return (size - (expanded ? barHeight : pill(orb: false).height)) / 2
    }

    /// Under the orb the pill is a small caption, half the orb's height; alone it reads at the status pill's
    /// size. Either way Stop is a little over half the pill's height, on the centre of its round end.
    static func pill(orb: Bool) -> (height: CGFloat, font: CGFloat, stop: CGFloat, inset: CGFloat, gap: CGFloat) {
        orb ? (24, 12, 14, 10, 6) : (30, 13, 18, 12, 8)
    }

    /// A hovered helper's tag: as tall as its sphere.
    static let tagHeight: CGFloat = 20

    /// How far a hovered tag's centre sits above its sphere's. Opening outward it rides the sphere's row;
    /// opening back over the bar or editor it lifts into the clear strip above their glass (2pt off the rim),
    /// so it never covers their words or the editor's corner control.
    /// Beside the editor, whose glass sits `editorDrop` lower, the tag stays inside the panel's top edge.
    /// It never rises past the top of the screen's usable area, which the panel reaches a little past.
    static func tagLift(dy: CGFloat, outward: Bool, editor: Bool = true) -> CGFloat {
        if outward { return 0 }
        let rim = contentTop(orb: false, expanded: true) + (editor ? editorDrop : 0) - ComposerPanelController.orbSize / 2
        let screenTop = ComposerPanelController.orbCenterFromTop - ComposerPanelController.topOverhang
        return dy + min(tagHeight / 2 + 2 - rim, screenTop - tagHeight / 2)
    }

    /// How far the open editor's glass sits below the bar's top, leaving room above it for a helper's tag
    /// within the screen's usable area (the panel's top reaches a little past it).
    static let editorDrop: CGFloat = 8

    /// Whether a typed marble at `dx` rides beside the editor rather than the bar.
    static func besideEditor(dx: CGFloat) -> Bool {
        abs(dx) > barWidth / 2 + 10 + TeammateSlots.marbleDiameter / 2 + 1
    }

    /// The live marble layout: what the composer draws, the hover poll hit-tests and Core launches helper
    /// cursors from and retires them into.
    @MainActor
    static func marbleOffsets(controller: LiveCompanionController, flight: ComposerFlight) -> (Int, Int) -> CGVector {
        { [weak controller, weak flight] i, n in
            marbleOffset(index: i, count: n, orb: controller.map { shows($0.voiceState) } ?? true,
                         contentWidth: flight?.contentWidth ?? 0)
        }
    }

    /// A hovered marble's name and Stop open outward when they fit in the panel, and back over the bar's end
    /// when they don't (the expanded editor reaches almost to the panel's edges).
    static func tagOpensOutward(dx: CGFloat, name: String) -> Bool {
        abs(dx) + TeammateSlots.marbleDiameter / 2 + 6 + tagSpan(name: name) <= ComposerPanelController.panelSize.width / 2 - 4
    }

    /// The hovered tag's widest extent past the sphere and its 6pt gap: the name as set (plus the ×,
    /// padding and a little slack), capped at the room outside the bar so any name opens outward there
    /// and a wider one truncates.
    static func tagSpan(name: String) -> CGFloat {
        let set = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: tagFontSize, weight: .semibold)]).width
        return min(tagMaxSpan, ceil(set) + 37)
    }

    static let tagMaxSpan = ComposerPanelController.panelSize.width / 2 - 4
        - marbleOffset(index: 0, count: 1, orb: false, contentWidth: barWidth).dx - TeammateSlots.marbleDiameter / 2 - 6

    static let tagFontSize: CGFloat = 11.5

    /// Helper marbles: on the orb's shoulders with voice; typed, beside the bar's or pill's ends on its
    /// first line (the third under the first), clear of the glass and its corner ×.
    package static func marbleOffset(index: Int, count: Int, orb: Bool, contentWidth: CGFloat) -> CGVector {
        if orb { return TeammateSlots.offset(index: index, count: count) }
        let d = TeammateSlots.marbleDiameter
        let x = contentWidth / 2 + 10 + d / 2
        switch index {
        case 0: return CGVector(dx: x, dy: 0)
        case 1: return CGVector(dx: -x, dy: 0)
        default: return CGVector(dx: x, dy: d + 4)
        }
    }
}

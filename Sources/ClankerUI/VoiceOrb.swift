import ClankerCore
import CoreGraphics
import Foundation

/// The orb is the voice: it is on screen only while the mic is on. Typing, the bar and the work pill
/// stand on their own, centred on the orb's spot, so the Dock flight, the cursor's home and the hover
/// zone keep one point. The orb still carries a typed composer out of the Dock tile (whose artwork is
/// the orb) and melts into the bar as it lands.
enum VoiceOrb {
    /// The bar's one-line height (its minimum).
    static let barHeight: CGFloat = 36

    static func shows(_ voice: VoiceState) -> Bool {
        voice == .starting || voice == .listening || voice == .muted
    }

    /// 0 for most of the flight, then eases to 1 while the orb is still slowing into its spot, so the
    /// bar or pill grows out of it as it arrives rather than after.
    static func arrival(_ progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - 0.68) / 0.32))
        return t * t * (3 - 2 * t)
    }

    /// How much orb is on screen. Typed, it hands over to the bar on the same beat the bar arrives;
    /// without a Dock position there is no flight, so no orb.
    static func weight(voice: Bool, progress: CGFloat, inPlace: Bool) -> CGFloat {
        if voice { return 1 }
        return inPlace ? 0 : 1 - arrival(progress)
    }

    /// Where the bar or pill starts below the orb's top edge.
    static func contentTop(orb: Bool, expanded: Bool) -> CGFloat {
        let size = ComposerPanelController.orbSize
        if orb { return expanded ? size + 6 : size - 4 }
        return (size - (expanded ? barHeight : pill(orb: false).height)) / 2
    }

    /// Under the orb the pill is a small caption; alone it reads at the status pill's size. Stop sits
    /// on the centre of the round end either way.
    static func pill(orb: Bool) -> (height: CGFloat, font: CGFloat, stop: CGFloat, trailing: CGFloat) {
        orb ? (24, 12, 16, 4) : (30, 13, 20, 5)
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

    /// The hovered tag's widest extent (its name is capped to fit), past the sphere and its 6pt gap.
    static func tagSpan(name: String) -> CGFloat {
        CGFloat(max(4, min(20, name.count))) * 7.2 + 44
    }

    /// Helper marbles: on the orb's shoulders with voice; typed, beside the bar's or pill's ends on its
    /// first line (the third under the first), clear of the glass and its corner ×.
    static func marbleOffset(index: Int, count: Int, orb: Bool, contentWidth: CGFloat) -> CGVector {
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

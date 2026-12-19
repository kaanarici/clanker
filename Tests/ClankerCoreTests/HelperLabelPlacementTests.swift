import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class HelperLabelPlacementTests: XCTestCase {
    @MainActor
    func testLongNamesFitBetweenTheVisibleEdgesAndTheTypingSurface() {
        _ = NSApplication.shared
        let screen = CGRect(x: -1280, y: 200, width: 1280, height: 800)
        let size = ComposerPanelController.panelSize
        let panel = CGRect(origin: ComposerPanelController.openOrigin(on: screen, size: size), size: size)
        let home = panel.maxY - ComposerPanelController.orbCenterFromTop
        for name in ["Compare itineraries", "確認預訂資訊並整理所有出行時間與相關費用", String(repeating: "W", count: 20)] {
            let helper = HelperSummary(id: "h", name: name, task: "", color: .teal, phase: .acting)
            let tag = TeammateMarbles(helpers: [helper], animated: false) { _ in }.tag(helper)
            let measured = NSHostingView(rootView: tag.fixedSize()).fittingSize
            for width in [VoiceOrb.barWidth, ExpandedComposerView.size.width] {
                let editor = width == ExpandedComposerView.size.width
                let surfaceTop = home + VoiceOrb.barHeight / 2 - (editor ? VoiceOrb.editorDrop : 0)
                for slot in 0..<3 {
                    let offset = VoiceOrb.marbleOffset(index: slot, count: 3, orb: false, contentWidth: width)
                    let outward = VoiceOrb.tagOpensOutward(dx: offset.dx, name: name)
                    let lift = VoiceOrb.tagLift(dy: offset.dy, outward: outward, editor: VoiceOrb.besideEditor(dx: offset.dx))
                    let y = home - offset.dy + lift
                    let context = "\(name), width \(width), slot \(slot)"
                    XCTAssertLessThan(y + measured.height / 2, screen.maxY, context)
                    if outward {
                        let farEdge = abs(offset.dx) + TeammateSlots.marbleDiameter / 2 + 6 + measured.width
                        XCTAssertLessThanOrEqual(farEdge, panel.width / 2, context)
                    } else {
                        XCTAssertGreaterThan(y - measured.height / 2, surfaceTop, context)
                    }
                }
            }
        }
    }
}

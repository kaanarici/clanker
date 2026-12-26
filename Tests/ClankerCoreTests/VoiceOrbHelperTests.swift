import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Helpers with the voice-only orb: Core's helper cursors, the drawn marbles and the hover poll share one
/// live layout, and a hovered tag's name and Stop stay reachable at both ends of the expanded editor.
final class VoiceOrbHelperTests: XCTestCase {
    /// Core launches each helper cursor from, and retires it into, the marble the composer draws and the
    /// hover poll finds: beside the bar when typing, on the orb's shoulders with voice.
    @MainActor
    func testHelperCursorsLaunchAndRetireAtTheDrawnMarble() {
        let screenHeight: CGFloat = 982
        let panel = CGRect(x: 400, y: 300, width: 720, height: 600)
        // CursorHome's orb centre: AppKit y-up converted to CG y-down on the primary display.
        let orbCG = CGPoint(x: panel.midX, y: screenHeight - (panel.maxY - ComposerPanelController.orbCenterFromTop))
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        ctrl.publishFreshFixtureObservation()
        ctrl.orbHomeCG = { orbCG }
        let flight = ComposerFlight()
        flight.contentWidth = 640
        ctrl.helperSlotOffset = VoiceOrb.marbleOffsets(controller: ctrl, flight: flight)

        let a = try! ctrl.spawnHelper(name: "Pricing", task: "Check pricing").get()
        let b = try! ctrl.spawnHelper(name: "Docs", task: "Read docs").get()
        func drawn(_ i: Int, orb: Bool) -> CGPoint {
            let o = VoiceOrb.marbleOffset(index: i, count: 2, orb: orb, contentWidth: 640)
            return CGPoint(x: orbCG.x + o.dx, y: orbCG.y + o.dy)
        }
        func hovered(_ cg: CGPoint, orb: Bool) -> String? {
            ComposerPanelController.hoveredHelperID(mouseLocation: CGPoint(x: cg.x, y: screenHeight - cg.y), panelFrame: panel,
                                                    helpers: ctrl.activeHelpers, currentHoveredID: nil, orb: orb, contentWidth: 640)
        }
        // Typed: the first launched from its own marble (then alone, so slot 0 of 1), and both now rest beside the editor.
        let origins = ctrl.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds()).helpers
        XCTAssertEqual(origins.first { $0.id == a.id }?.orbOriginCG,
                       CGPoint(x: orbCG.x + VoiceOrb.marbleOffset(index: 0, count: 1, orb: false, contentWidth: 640).dx, y: orbCG.y))
        XCTAssertEqual(origins.first { $0.id == b.id }?.orbOriginCG, drawn(1, orb: false))
        for (i, h) in [a, b].enumerated() {
            let home = ctrl.marbleHomeCG(for: h.id)!
            XCTAssertEqual(home, drawn(i, orb: false))
            XCTAssertNotEqual(home, TeammateSlots.point(around: orbCG, index: i, count: 2), "not the hidden orb's ring")
            XCTAssertEqual(hovered(home, orb: false), h.id, "Core's home is where the poll finds the marble")
        }
        // With voice the same helpers go home to the orb's shoulders.
        ctrl.voiceState = .listening
        for (i, h) in [a, b].enumerated() {
            let home = ctrl.marbleHomeCG(for: h.id)!
            XCTAssertEqual(home, TeammateSlots.point(around: orbCG, index: i, count: 2))
            XCTAssertEqual(hovered(home, orb: true), h.id)
        }
        // Retired typed, the cursor flies into the marble beside the editor.
        ctrl.voiceState = .off
        let target = drawn(0, orb: false)
        ctrl.stopHelper(id: a.id)
        var pos = CGPoint.zero
        for step in 1...40 {
            pos = ctrl.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds() + Double(step) * 0.05).helpers
                .first { $0.id == a.id }?.cursor.positionCG ?? pos
        }
        XCTAssertEqual(pos.x, target.x, accuracy: 2)
        XCTAssertEqual(pos.y, target.y, accuracy: 2)
    }

    /// A hovered helper's name and Stop stay inside the panel at both ends of the expanded editor, and the
    /// poll's hit area opens on the same side the tag is drawn.
    func testHoveredHelperTagsStayInThePanelAtBothEndsOfTheEditor() {
        let half = ComposerPanelController.panelSize.width / 2
        let r = TeammateSlots.marbleDiameter / 2
        let panel = CGRect(x: 0, y: 0, width: 720, height: 600)
        let centre = CGPoint(x: panel.midX, y: panel.maxY - ComposerPanelController.orbCenterFromTop)
        for name in ["Ann", "Research", String(repeating: "W", count: 20)] {
            let helpers = (0..<3).map { HelperSummary(id: "h\($0)", name: name, task: "", color: .teal, phase: .acting) }
            for (width, orb) in [(CGFloat(640), false), (336, false), (256, false), (256, true)] {
                for i in 0..<3 {
                    let o = VoiceOrb.marbleOffset(index: i, count: 3, orb: orb, contentWidth: width)
                    let outward = VoiceOrb.tagOpensOutward(dx: o.dx, name: name)
                    let right = (o.dx >= 0) == outward
                    let far = right ? o.dx + r + 6 + VoiceOrb.tagSpan(name: name) : o.dx - r - 6 - VoiceOrb.tagSpan(name: name)
                    XCTAssertLessThanOrEqual(abs(far), half, "\(name) at \(width) clips")
                    // The pointer on the tag's far end (its ×) keeps the helper open.
                    let x = centre.x + (right ? far - 12 : far + 12)
                    XCTAssertEqual(ComposerPanelController.hoveredHelperID(
                        mouseLocation: CGPoint(x: x, y: centre.y - o.dy), panelFrame: panel, helpers: helpers,
                        currentHoveredID: helpers[i].id, orb: orb, contentWidth: width), helpers[i].id, "\(name) \(width) \(i)")
                    if orb { XCTAssertTrue(outward, "voice tags always open outward") }
                }
            }
            XCTAssertFalse(VoiceOrb.tagOpensOutward(dx: 340, name: name), "the editor leaves no room outside")
        }
        XCTAssertTrue(VoiceOrb.tagOpensOutward(dx: 148, name: "Research"), "beside the bar a short name opens outward")
    }

    /// The drawn tag is never wider than the room the layout and the hit area give it, however wide the name.
    @MainActor
    func testTheDrawnTagFitsItsSpan() {
        _ = NSApplication.shared
        for name in ["Ann", "Research", String(repeating: "W", count: 20), String(repeating: "i", count: 20)] {
            let h = HelperSummary(id: "h", name: name, task: "", color: .teal, phase: .acting)
            let tag = TeammateMarbles(helpers: [h], animated: false) { _ in }.tag(h)
            let width = NSHostingView(rootView: tag.fixedSize()).fittingSize.width
            XCTAssertLessThanOrEqual(width, VoiceOrb.tagSpan(name: name) + 0.5, name)
            XCTAssertGreaterThan(width, 40, name)
        }
    }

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

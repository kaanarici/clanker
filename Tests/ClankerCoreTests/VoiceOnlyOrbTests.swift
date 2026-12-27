import AppKit
import MetalKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// The orb is the voice: it is on screen only while the mic is on. Typing, the bar and the work pill
/// stand on their own in the orb's spot; the orb from the Dock tile widens into them.
final class VoiceOnlyOrbTests: XCTestCase {
    func testTheOrbShowsOnlyWhileTheMicIsOn() {
        for voice: VoiceState in [.starting, .listening, .muted] { XCTAssertTrue(VoiceOrb.shows(voice), "\(voice)") }
        for voice: VoiceState in [.off, .paused, .unavailable] { XCTAssertFalse(VoiceOrb.shows(voice), "\(voice)") }
        let r = TeammateSlots.marbleDiameter / 2
        for n in 1...3 {
            let pts = (0..<n).map { TeammateSlots.offset(index: $0, count: n) }
            for (i, p) in pts.enumerated() {
                XCTAssertGreaterThanOrEqual(hypot(p.dx, p.dy) - r, 29 + 2, "touches orb")
                XCTAssertLessThan(p.dy + r, 23, "drops onto the pill")
                for q in pts[(i + 1)...] { XCTAssertGreaterThan(hypot(p.dx - q.dx, p.dy - q.dy), 2 * r) }
            }
        }
    }

    /// Typed, one piece of glass goes from the orb's circle to the bar and back: its width only ever grows
    /// with the flight, nothing steps, and there is never a frame with neither the orb's colour nor the words.
    func testTypedOrbWidensIntoTheBarWithoutAStep() {
        let bar = CGRect(x: 0, y: 0, width: VoiceOrb.barWidth, height: VoiceOrb.barHeight)
        func glass(_ p: CGFloat) -> CGRect {
            WideningOrb(open: OrbFlight.widen(p), radius: 20, centre: 20).path(in: bar).boundingRect
        }
        XCTAssertEqual(glass(0.2).width, OrbFlight.sphere, accuracy: 0.01, "a circle for the first part of the flight")
        XCTAssertEqual(glass(0.2).height, OrbFlight.sphere, accuracy: 0.01)
        XCTAssertEqual(glass(1), bar)
        XCTAssertEqual(glass(1.04), bar, "a rubber-banded swipe never stretches the bar")
        let motion = DockFlight(from: 0, to: 1, velocity: 0)
        var last = glass(0), frames = 0
        for i in 0...Int(motion.duration * 120) + 1 {
            let p = motion.sample(at: Double(i) / 120).progress, now = glass(p)
            XCTAssertGreaterThanOrEqual(now.width, last.width - 0.001)
            XCTAssertLessThan(now.width - last.width, 45, "jumps at \(p)")
            XCTAssertEqual(now.midX, bar.midX, accuracy: 0.01)
            XCTAssertEqual(now.midY, bar.midY, accuracy: 0.01, "stays on the orb's spot")
            if now.width > last.width + 0.5 { frames += 1 }
            XCTAssertGreaterThan(OrbFlight.picture(p, typed: true) + OrbFlight.words(p), 0.1, "empty glass at \(p)")
            last = now
        }
        XCTAssertGreaterThan(frames, 12, "slow enough to be seen widening")
        // A draft of several lines opens from the first line, where the orb is.
        let tall = CGRect(x: 0, y: 0, width: 336, height: 88)
        XCTAssertEqual(WideningOrb(open: 0, radius: 18, centre: 18).path(in: tall).boundingRect.midY, 18, accuracy: 0.01)
    }

    /// At the Dock there is only the tile's own picture; with voice the live orb is all there before it goes.
    func testOnlyTheTilesPictureTouchesTheDock() {
        for typed in [false, true] { XCTAssertEqual(OrbFlight.picture(0, typed: typed), 1) }
        XCTAssertEqual([OrbFlight.live(0), OrbFlight.glass(0), OrbFlight.widen(0), OrbFlight.words(0)], [0, 0, 0, 0])
        for p in stride(from: 0.0, through: 1.0, by: 0.01) where OrbFlight.picture(p, typed: false) < 1 {
            XCTAssertEqual(OrbFlight.live(p), 1, "both thin at \(p)")
        }
        XCTAssertEqual(OrbFlight.picture(1, typed: true), 0)
        XCTAssertEqual(OrbFlight.words(1), 1)
    }

    /// Without the orb the bar and the work pill sit centred on the orb's spot, so the Dock flight,
    /// the cursor's home and the hover zone keep the same point; with it they hang under the orb.
    func testTypedContentIsCentredOnTheOrbsSpot() {
        let orb = ComposerPanelController.orbSize
        XCTAssertEqual(VoiceOrb.contentTop(orb: false, expanded: true) + VoiceOrb.barHeight / 2, orb / 2)
        XCTAssertEqual(VoiceOrb.contentTop(orb: false, expanded: false) + VoiceOrb.pill(orb: false).height / 2, orb / 2)
        XCTAssertGreaterThanOrEqual(VoiceOrb.contentTop(orb: true, expanded: true), orb)
        XCTAssertLessThan(VoiceOrb.contentTop(orb: true, expanded: false), orb, "the voice pill tucks under the orb")
    }

    /// Alone, the work pill reads at the status pill's size, and Stop sits on the centre of its round end.
    func testTheTypedWorkPillStandsOnItsOwn() {
        for orb in [false, true] {
            let m = VoiceOrb.pill(orb: orb)
            XCTAssertEqual(m.stop / m.height, 0.59, accuracy: 0.02, "Stop fills the round end evenly")
        }
        XCTAssertEqual(VoiceOrb.pill(orb: false).height, 30)
        XCTAssertEqual(VoiceOrb.pill(orb: false).font, 13)
        XCTAssertGreaterThan(VoiceOrb.pill(orb: false).stop, VoiceOrb.pill(orb: true).stop)
    }

    /// Typing, helper marbles rest beside the bar or pill's ends, clear of its glass, its corner × and each other.
    func testTypedHelperMarblesClearTheBarAndEachOther() {
        let r = TeammateSlots.marbleDiameter / 2
        for width: CGFloat in [120, 256, 336, 640] {
            for n in 1...3 {
                let pts = (0..<n).map { VoiceOrb.marbleOffset(index: $0, count: n, orb: false, contentWidth: width) }
                for (i, p) in pts.enumerated() {
                    XCTAssertGreaterThanOrEqual(abs(p.dx) - r, width / 2 + 10, "touches the bar")
                    XCTAssertLessThanOrEqual(abs(p.dx) + r, ComposerPanelController.panelSize.width / 2 - 10, "leaves the panel")
                    XCTAssertLessThanOrEqual(abs(p.dy) + r, VoiceOrb.barHeight, "drops below the bar's first line")
                    for q in pts[(i + 1)...] { XCTAssertGreaterThan(hypot(p.dx - q.dx, p.dy - q.dy), 2 * r) }
                }
                XCTAssertGreaterThan(pts[0].dx, 0)
                if n > 1 { XCTAssertLessThan(pts[1].dx, 0) }
            }
        }
        XCTAssertEqual(VoiceOrb.marbleOffset(index: 1, count: 2, orb: true, contentWidth: 256), TeammateSlots.offset(index: 1, count: 2))
    }

    /// The polled hover finds typed marbles where they are drawn, beside the bar, not on the orb's ring.
    func testPolledHoverFindsTypedMarblesBesideTheBar() {
        let panel = CGRect(x: 500, y: 600, width: 720, height: 600)
        let helpers = [
            HelperSummary(id: "h1", name: "Pricing", task: "Check pricing", color: .teal, phase: .acting),
            HelperSummary(id: "h2", name: "Docs", task: "Read docs", color: .amber, phase: .thinking),
        ]
        let centre = CGPoint(x: panel.midX, y: panel.maxY - ComposerPanelController.orbCenterFromTop)
        for i in 0..<2 {
            let o = VoiceOrb.marbleOffset(index: i, count: 2, orb: false, contentWidth: 256)
            let typed = CGPoint(x: centre.x + o.dx, y: centre.y - o.dy)
            XCTAssertEqual(ComposerPanelController.hoveredHelperID(mouseLocation: typed, panelFrame: panel, helpers: helpers,
                                                                   currentHoveredID: nil, orb: false, contentWidth: 256), helpers[i].id)
            let ring = TeammateSlots.offset(index: i, count: 2)
            XCTAssertNil(ComposerPanelController.hoveredHelperID(mouseLocation: CGPoint(x: centre.x + ring.dx, y: centre.y - ring.dy),
                                                                 panelFrame: panel, helpers: helpers, currentHoveredID: nil,
                                                                 orb: false, contentWidth: 256), "no ghost hover over the bar")
        }
    }

    /// Typed composer still fits the panel width, in every mode, with and without voice.
    @MainActor
    func testEveryComposerFormFitsTheFlightFrame() {
        _ = NSApplication.shared
        for voice: VoiceState in [.off, .listening] {
            for running in [false, true] {
                let c = LiveCompanionController(deltaIntervalMS: 0)
                c.voiceState = voice
                c.isSessionRunning = running
                let host = FirstMouseHostingView(rootView: ComposerDockView(controller: c, onHide: {}))
                XCTAssertEqual(host.fittingSize.width, ComposerPanelController.panelSize.width)
            }
        }
    }

    /// The colour inside the glass orb visibly flows, a voice stirs it more, no frame jumps, and its edge stays clear
    /// for the glass. Drawn offscreen by the real shader.
    func testTheOrbsColourKeepsFlowing() throws {
        guard let (device, pipeline, queue) = OrbRenderer.shared else { throw XCTSkip("no GPU here") }
        let n = 32
        let about = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: n, height: n, mipmapped: false)
        about.usage = [.renderTarget]
        about.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: about))
        func frame(_ phase: Float, _ speech: Float) throws -> [UInt8] {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
            var u = SIMD4<Float>(phase, speech, 1, 1)
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBytes(&u, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: n * n * 4)
            texture.getBytes(&bytes, bytesPerRow: n * 4, from: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0)
            return bytes
        }
        func apart(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count) }
        /// Mean change over each of eight seconds, and the largest between two frames at 60 Hz.
        func motion(_ level: Float) throws -> (second: Double, frame: Double) {
            var speech = level, phase: Float = 0, seconds: [Double] = [], step = 0.0
            var last = try frame(phase, speech), mark = last
            for i in 1...480 {
                (speech, phase) = OrbRenderer.step(speech: speech, phase: phase, level: level == 0 ? 0 : 0.12 + 0.88 * level, dt: 1 / 60, still: false)
                // Two neighbouring frames, six times a second.
                guard i % 10 < 2 else { continue }
                let now = try frame(phase, speech)
                if i % 10 == 1 { step = max(step, apart(last, now)) }
                last = now
                if i % 60 == 0 { seconds.append(apart(mark, now)); mark = now }
            }
            return (seconds.reduce(0, +) / Double(seconds.count), step)
        }
        let rest = try motion(0), talking = try motion(0.7)
        XCTAssertGreaterThan(rest.second, 2, "alive at rest")
        XCTAssertGreaterThan(talking.second, rest.second * 1.5, "and stirred by a voice")
        XCTAssertLessThan(max(rest.frame, talking.frame), 1, "always a glide, never a jump")
        let still = try frame(1, 0), edge = (n / 2 * n + 1) * 4 + 3   // 96% of the way out
        XCTAssertLessThan(still[edge], 70, "the rim is left to the glass")
    }

    /// Core launches each helper cursor from, and retires it into, the marble the composer draws and the hover poll finds.
    @MainActor
    func testHelperCursorsLaunchAndRetireAtTheDrawnMarble() {
        let screenHeight: CGFloat = 982
        let panel = CGRect(x: 400, y: 300, width: 720, height: 600)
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
        ctrl.voiceState = .listening
        for (i, h) in [a, b].enumerated() {
            let home = ctrl.marbleHomeCG(for: h.id)!
            XCTAssertEqual(home, TeammateSlots.point(around: orbCG, index: i, count: 2))
            XCTAssertEqual(hovered(home, orb: true), h.id)
        }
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

    /// A hovered helper's name and Stop stay inside the panel at both ends of the editor, and cold hover never hits empty tag space.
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
                    let tagPt = CGPoint(x: centre.x + (right ? far - 12 : far + 12), y: centre.y - o.dy)
                    XCTAssertEqual(ComposerPanelController.hoveredHelperID(
                        mouseLocation: tagPt, panelFrame: panel, helpers: helpers,
                        currentHoveredID: helpers[i].id, orb: orb, contentWidth: width), helpers[i].id, "\(name) \(width) \(i)")
                    if orb { XCTAssertTrue(outward, "voice tags always open outward") }
                }
            }
            XCTAssertFalse(VoiceOrb.tagOpensOutward(dx: 340, name: name), "the editor leaves no room outside")
        }
        // Cold hover outside the marble does not trigger the unexpanded tag area.
        let single = [HelperSummary(id: "h0", name: "Pricing", task: "", color: .teal, phase: .acting)]
        let o0 = VoiceOrb.marbleOffset(index: 0, count: 1, orb: true, contentWidth: 256)
        let coldPt = CGPoint(x: centre.x + o0.dx + r + 30, y: centre.y - o0.dy)
        XCTAssertNil(ComposerPanelController.hoveredHelperID(mouseLocation: coldPt, panelFrame: panel, helpers: single, currentHoveredID: nil, orb: true, contentWidth: 256))
        XCTAssertTrue(VoiceOrb.tagOpensOutward(dx: 148, name: "Research"), "beside the bar a short name opens outward")
    }

    /// Drawn helper tags fit their span and stay between the visible screen edges and the typing surface.
    @MainActor
    func testHelperTagsFitTheirSpanAndStayClearOfEdgesAndTypingSurface() {
        _ = NSApplication.shared
        for name in ["Ann", "Research", String(repeating: "W", count: 20), String(repeating: "i", count: 20)] {
            let h = HelperSummary(id: "h", name: name, task: "", color: .teal, phase: .acting)
            let width = NSHostingView(rootView: TeammateMarbles(helpers: [h], animated: false) { _ in }.tag(h).fixedSize()).fittingSize.width
            XCTAssertLessThanOrEqual(width, VoiceOrb.tagSpan(name: name) + 0.5, name)
            XCTAssertGreaterThan(width, 40, name)
        }
        let screen = CGRect(x: -1280, y: 200, width: 1280, height: 800)
        let size = ComposerPanelController.panelSize
        let panel = CGRect(origin: ComposerPanelController.openOrigin(on: screen, size: size), size: size)
        let home = panel.maxY - ComposerPanelController.orbCenterFromTop
        for name in ["Compare itineraries", "確認預訂資訊並整理所有出行時間與相關費用", String(repeating: "W", count: 20)] {
            let helper = HelperSummary(id: "h", name: name, task: "", color: .teal, phase: .acting)
            let measured = NSHostingView(rootView: TeammateMarbles(helpers: [helper], animated: false) { _ in }.tag(helper).fixedSize()).fittingSize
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
                        XCTAssertLessThanOrEqual(abs(offset.dx) + TeammateSlots.marbleDiameter / 2 + 6 + measured.width, panel.width / 2, context)
                    } else {
                        XCTAssertGreaterThan(y - measured.height / 2, surfaceTop, context)
                    }
                }
            }
        }
    }
}

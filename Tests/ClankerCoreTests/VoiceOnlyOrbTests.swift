import AppKit
import XCTest
import ClankerCore
@testable import ClankerUI

/// The orb is the voice: it is on screen only while the mic is on. Typing, the bar and the work pill
/// stand on their own in the orb's spot; the orb only carries the composer out of the Dock tile.
final class VoiceOnlyOrbTests: XCTestCase {
    func testTheOrbShowsOnlyWhileTheMicIsOn() {
        for voice: VoiceState in [.starting, .listening, .muted] { XCTAssertTrue(VoiceOrb.shows(voice), "\(voice)") }
        for voice: VoiceState in [.off, .paused, .unavailable] { XCTAssertFalse(VoiceOrb.shows(voice), "\(voice)") }
    }

    /// Typing: the orb leaves the Dock tile (whose artwork is the orb), melts into the bar as it lands
    /// and is gone at rest. Without a Dock position the bar fades in place with no orb at all.
    func testTypedFlightCarriesTheOrbOutOfTheDockAndRestsWithout() {
        XCTAssertEqual(VoiceOrb.weight(voice: false, progress: 0, inPlace: false), 1)
        XCTAssertEqual(VoiceOrb.weight(voice: false, progress: 0.5, inPlace: false), 1)
        XCTAssertEqual(VoiceOrb.weight(voice: false, progress: 1, inPlace: false), 0)
        XCTAssertEqual(VoiceOrb.weight(voice: false, progress: 1.04, inPlace: false), 0, "overshoot never brings it back")
        for p in stride(from: 0.0, through: 1.0, by: 0.05) {
            XCTAssertEqual(VoiceOrb.weight(voice: false, progress: p, inPlace: true), 0)
            XCTAssertEqual(VoiceOrb.weight(voice: true, progress: p, inPlace: false), 1)
            XCTAssertEqual(VoiceOrb.weight(voice: true, progress: p, inPlace: true), 1)
        }
        // The orb and the bar hand over on the same beat: as one grows the other melts, never a frame of neither.
        var previous: CGFloat = 1
        for p in stride(from: 0.0, through: 1.0, by: 0.01) {
            let w = VoiceOrb.weight(voice: false, progress: p, inPlace: false)
            XCTAssertLessThanOrEqual(w, previous)
            XCTAssertEqual(w + VoiceOrb.arrival(p), 1, accuracy: 1e-9)
            previous = w
        }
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
            XCTAssertEqual((m.height - m.stop) / 2, m.trailing, accuracy: 0.01)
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

    /// A finished typed task never flies the cursor home into an orb that isn't there; it fades where it rests.
    func testTheCursorFliesHomeOnlyIntoAVisibleOrb() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let orb = CGPoint(x: 756, y: 41)
        let near = CGPoint(x: 900, y: 400)
        XCTAssertTrue(CursorHomeRoute.goesHome(from: near, to: orb, orbShown: true, displays: [laptop]))
        XCTAssertFalse(CursorHomeRoute.goesHome(from: near, to: orb, orbShown: false, displays: [laptop]))
        XCTAssertFalse(CursorHomeRoute.goesHome(from: near, to: nil, orbShown: true, displays: [laptop]))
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
                let host = FirstMouseHostingView(rootView: ComposerDockView(controller: c, isStaticSnapshot: true, onHide: {}))
                XCTAssertEqual(host.fittingSize.width, ComposerPanelController.panelSize.width)
            }
        }
    }
}

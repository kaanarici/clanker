import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

/// Helpers: their marbles beside the bar, the pill and the orb, and a helper's cursor leaving its marble and
/// shrinking back into it.
@MainActor
extension Shots {
    private static let team = [
        HelperSummary(id: "h0", name: "Research", task: "", color: .teal, phase: .acting),
        HelperSummary(id: "h1", name: "Quarterly inbox swee", task: "", color: .amber, phase: .waitingForConfirm),
        HelperSummary(id: "h2", name: "Calendar", task: "", color: .violet, phase: .thinking)
    ]

    /// The composer with stand-in helpers laid where it lays its own, over the orb's spot.
    private static func staffed(_ c: LiveCompanionController, _ helpers: [HelperSummary], hover: String?, width: CGFloat, light: Bool) -> some View {
        let orb = VoiceOrb.shows(c.voiceState)
        return dock(c, light: light).overlay(alignment: .top) {
            TeammateMarbles(helpers: helpers, hoveredID: hover,
                            offset: { VoiceOrb.marbleOffset(index: $0, count: $1, orb: orb, contentWidth: width) }, onStop: { _ in })
                .frame(width: ComposerPanelController.orbSize, height: ComposerPanelController.orbSize)
                .padding(.top, 30 + 18)
        }
    }

    static func helpers(in dir: URL) async throws {
        let size = CGSize(width: 720, height: 180), pillWidth: CGFloat = 216
        for look in Look.allCases {
            var views: [(name: String, size: CGSize, view: AnyView)] = (1...3).map { n in
                ("helpers_voice_\(n)_\(look)", size, AnyView(staffed(controller { voice($0); running($0) }, Array(team.prefix(n)), hover: nil, width: 0, light: look.isLight)))
            }
            for (name, width, configure) in [("bar", VoiceOrb.barWidth, { _ in }), ("pill", pillWidth, running)] as [(String, CGFloat, (LiveCompanionController) -> Void)] {
                for hover in ["h0", "h1"] {
                    views.append(("helpers_\(name)_\(hover)_\(look)", size, AnyView(staffed(controller(configure), team, hover: hover, width: width, light: look.isLight))))
                }
            }
            try await grabTogether(views, look, in: dir)
        }
        try await capture(launch(), "helpers_launch", CGSize(width: 1000, height: 300), in: dir)
    }

    /// Popping out of its marble, flying, working with its tag, then shrinking home.
    private static func launch() -> some View {
        let frame = CGSize(width: 250, height: 300)
        let orb = CGPoint(x: frame.width / 2, y: 190 + ComposerPanelController.orbCenterFromTop)
        let home = TeammateSlots.point(around: orb, index: 0, count: 1), target = CGPoint(x: 70, y: 40)
        let stops: [(String, CGPoint, Double, returns: Bool)] = [
            ("launch", CGPoint(x: home.x - 6, y: home.y - 10), 0.07, false),
            ("flight", CGPoint(x: (home.x + target.x) / 2, y: (home.y + target.y) / 2), 0.4, false),
            ("working", target, 1.2, false),
            ("home", home, 0.12, true)
        ]
        return HStack(spacing: 0) {
            ForEach(Array(stops.enumerated()), id: \.offset) { _, stop in
                let c = controller(), t = LiveClock.monotonicSeconds(), engine = c.overlayEngine
                let _ = {
                    engine.registerHelper(id: "h0", name: "Research", color: .teal, orbOriginCG: home, nowSec: t)
                    engine.setHelperPhase(id: "h0", phase: .acting, nowSec: t)
                    engine.moveHelperCursor(id: "h0", to: stop.returns ? target : stop.1, reduceMotion: true)
                    if stop.returns { engine.retireHelper(id: "h0", toOrbCG: home, reduceMotion: true, nowSec: t) }
                    c.stepRenderClock(nowSec: t + stop.2)
                }()
                ZStack(alignment: .top) {
                    dock(controller { voice($0); running($0) }, top: 190).frame(width: frame.width)
                    OverlayCanvasView(snapshot: c.renderSnapshot, cursorOpacity: 0)
                    Text(stop.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.top, 8)
                }
                .frame(width: frame.width, height: frame.height)
                .clipped()
            }
        }
    }
}

import AppKit
import ComputahLiveCore
import SwiftUI

/// On-screen captures of the composer chrome with helpers: the marble concepts side by side, the
/// chosen marbles with 0–3 teammates (a centre guide proves the orb never moves), and a filmstrip of a
/// helper cursor leaving its marble and shrinking back into it.
@MainActor
extension LiveDesignShots {
    static let sampleHelpers: [HelperSummary] = [
        HelperSummary(id: "h0", name: "Research", task: "", color: .teal, phase: .acting),
        HelperSummary(id: "h1", name: "Inbox", task: "", color: .amber, phase: .waitingForConfirm),
        HelperSummary(id: "h2", name: "Calendar", task: "", color: .violet, phase: .thinking)
    ]
    /// The orb's centre inside a composer placed at the top of a column (18 pt padding + radius).
    static let orbY: CGFloat = 47

    static func generateChrome(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let col = CGSize(width: 250, height: 150)

            let concepts = HStack(spacing: 0) {
                conceptColumn("A  Shoulder marbles") { dock(helpers: sampleHelpers, hover: "h0") }
                conceptColumn("B  Crown beads") { dock(helpers: []).overlay(alignment: .top) { crownBeads } }
                conceptColumn("C  Marble rail") { dock(helpers: []).overlay(alignment: .top) { marbleRail } }
            }
            urls.append(try await stage(overlay: concepts.padding(.top, 20), dark: dark, name: "chrome_concepts_\(suffix)",
                                        size: CGSize(width: col.width * 3 + 40, height: 230), in: dir))

            let counts = HStack(spacing: 0) {
                ForEach(0..<5) { i in
                    let n = min(i, 3)
                    column(i == 4 ? "3 · hover" : "\(n) helper\(n == 1 ? "" : "s")", size: col) {
                        dock(helpers: Array(sampleHelpers.prefix(n)), hover: i == 4 ? "h1" : nil)
                    }
                }
            }
            urls.append(try await stage(overlay: counts.padding(.top, 20), dark: dark, name: "chrome_marbles_\(suffix)",
                                        size: CGSize(width: col.width * 5 + 20, height: 210), in: dir))

            urls.append(try await stage(overlay: launchFilmstrip(), dark: dark, name: "chrome_launch_\(suffix)",
                                        size: CGSize(width: 1000, height: 300), in: dir))

            // A helper working right beside the agent's label: its tag steps aside instead of covering it.
            let tags = LiveCompanionController(deltaIntervalMS: 0)
            let t = LiveClock.monotonicSeconds()
            let post = CGPoint(x: postButton.midX, y: postButton.midY)
            tags.overlayEngine.upsertLabel(id: "a", anchorCG: post, text: "Post it when you're ready",
                                           colorHex: dark ? "#FFFFFF" : "#1C1C1E", fontSize: 15,
                                           style: dark ? .dark : .light, tetherAnchorCG: post, nowSec: t)
            tags.overlayEngine.registerHelper(id: "h1", name: "Inbox", color: .amber, orbOriginCG: nil, nowSec: t)
            tags.overlayEngine.moveHelperCursor(id: "h1", to: CGPoint(x: 430, y: 300), reduceMotion: true)
            tags.overlayEngine.setHelperPhase(id: "h1", phase: .waitingForConfirm, nowSec: t + 2)
            tags.stepRenderClock(nowSec: t + 3)
            urls.append(try await stage(overlay: overlay(tags), dark: dark, name: "chrome_tag_clear_\(suffix)", in: dir))
        }
        return urls
    }

    private static func dock(helpers: [HelperSummary], hover: String? = nil, task: String = "Sorting the inbox") -> some View {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        ctrl.isSessionRunning = true
        ctrl.isCompactVoiceMode = true
        ctrl.taskLabel = task
        var view = ComposerDockView(controller: ctrl, isStaticSnapshot: false)
        view.previewHelpers = helpers
        view.previewHover = hover
        return view.frame(width: 452, height: 140).fixedSize()
    }

    /// One labelled column with a hairline guide through its centre, so any drift of the orb shows.
    private static func column<V: View>(_ title: String, size: CGSize, @ViewBuilder _ content: () -> V) -> some View {
        ZStack(alignment: .top) {
            Rectangle().fill(Color.red.opacity(0.55)).frame(width: 0.5).frame(maxHeight: .infinity)
            content().frame(width: size.width, height: size.height, alignment: .top)
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(width: size.width, height: size.height + 30)
    }

    private static func conceptColumn<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        ZStack(alignment: .top) {
            content().frame(width: 250, height: 160, alignment: .top)
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(width: 250 + 13, height: 190)
    }

    private static func bead(_ h: HelperSummary, size: CGFloat) -> some View {
        LuminousVoiceOrbView(voiceLevel: 0.15, isListening: false, phase: 0.8, size: size, animated: true)
            .hueRotation(h.color.hueAngle)
    }

    /// B: small beads set into the orb's upper rim like a crown.
    private static var crownBeads: some View {
        ZStack {
            ForEach(Array(sampleHelpers.enumerated()), id: \.offset) { i, h in
                let a = (-150 + 60 * Double(i)) * .pi / 180
                bead(h, size: 13).offset(x: 31 * cos(a), y: 31 * sin(a))
            }
        }
        .frame(width: 58, height: 58)
        .padding(.top, 18)
    }

    /// C: a row of marbles hanging under the pill.
    private static var marbleRail: some View {
        HStack(spacing: 8) { ForEach(sampleHelpers) { bead($0, size: 16) } }
            .padding(.top, 108)
    }

    /// A helper cursor popping out of its marble, flying, working with its tag, then shrinking home.
    private static func launchFilmstrip() -> some View {
        let frame = CGSize(width: 250, height: 300)
        let orb = CGPoint(x: frame.width / 2, y: frame.height - 140 + orbY)
        let home = TeammateSlots.point(around: orb, index: 0, count: 1)
        let target = CGPoint(x: 70, y: 40)
        let stops: [(String, CGPoint, Double, Bool)] = [
            ("launch", CGPoint(x: home.x - 6, y: home.y - 10), 0.07, false),
            ("flight", CGPoint(x: (home.x + target.x) / 2, y: (home.y + target.y) / 2), 0.4, false),
            ("working", target, 1.2, false),
            ("home", home, 0.12, true)
        ]
        return HStack(spacing: 0) {
            ForEach(Array(stops.enumerated()), id: \.offset) { _, s in
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t = LiveClock.monotonicSeconds()
                let e = ctrl.overlayEngine
                e.registerHelper(id: "h0", name: "Research", color: .teal, orbOriginCG: home, nowSec: t)
                e.setHelperPhase(id: "h0", phase: .acting, nowSec: t)
                e.moveHelperCursor(id: "h0", to: s.3 ? target : s.1, reduceMotion: true)
                if s.3 { e.retireHelper(id: "h0", toOrbCG: home, reduceMotion: true, nowSec: t) }
                ctrl.stepRenderClock(nowSec: t + s.2)
                return ZStack(alignment: .top) {
                    dock(helpers: [sampleHelpers[0]], task: "Researching flights")
                        .frame(width: frame.width, height: frame.height, alignment: .bottom)
                        .offset(y: -0)
                    overlay(ctrl)
                    Text(s.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.top, 8)
                }
                .frame(width: frame.width, height: frame.height)
                .clipped()
            }
        }
    }
}

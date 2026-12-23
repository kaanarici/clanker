import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

/// What Clanker draws over another app, on a stand-in app: approvals, labels, spotlights, helpers' tags, widgets.
@MainActor
extension Shots {
    private static let stage = CGSize(width: 760, height: 440)
    static let postButton = CGRect(x: 548, y: 352, width: 92, height: 32)

    /// The overlay at `after` seconds into what `build` starts.
    private static func overlay(after: Double, closeMark: String? = nil, _ build: (OverlayStageEngine, Double) -> Void) -> OverlayCanvasView {
        let c = controller(), t = LiveClock.monotonicSeconds()
        build(c.overlayEngine, t)
        c.stepRenderClock(nowSec: t + after)
        return OverlayCanvasView(snapshot: c.renderSnapshot, cursorOpacity: 0, closeMarkFor: closeMark)
    }

    static func glass(in dir: URL) async throws {
        let post = CGPoint(x: postButton.midX, y: postButton.midY)
        for look in Look.allCases {
            let dark = !look.isLight
            func confirm(_ text: String, target: Bool, after: Double, answer: Bool? = nil) -> OverlayCanvasView {
                overlay(after: after) { e, t in
                    e.presentConfirm(id: "c", anchorCG: post, text: text, durationMS: 4000, hasTarget: target, targetRectCG: target ? postButton : nil, nowSec: t)
                    if let answer { e.resolveConfirm(approved: answer, nowSec: t + after - 0.26) }
                }
            }
            func labels(_ e: OverlayStageEngine, _ t: Double) {
                e.upsertLabel(id: "a", anchorCG: post, text: "Post it when you're ready", colorHex: dark ? "#FFFFFF" : "#1C1C1E", fontSize: 15,
                              style: dark ? .dark : .light, tetherAnchorCG: post, nowSec: t)
                e.upsertLabel(id: "b", anchorCG: CGPoint(x: 120, y: 92), text: "Search lives here", fontSize: 15, style: .light,
                              tetherAnchorCG: CGPoint(x: 120, y: 92), accentColor: .teal, nowSec: t)
            }
            let scenes: [(String, OverlayCanvasView)] = [
                ("confirm", confirm("Post", target: true, after: 1.6)),
                ("confirm_long", confirm("Click Share & Send to send the report to everyone on the launch list?", target: true, after: 1.6)),
                ("confirm_allowed", confirm("Post", target: true, after: 1.2, answer: true)),
                ("confirm_strip", confirm("Send the reply with 3 attachments to all 37 recipients, including partners-emea@acme-distribution.example", target: false, after: 1.6)),
                ("label", overlay(after: 3, closeMark: "a", labels)),
                ("label_reveal", overlay(after: 0.32, labels)),
                ("spotlight", overlay(after: 1) { e, t in
                    // The main agent dims the rest; a helper's spotlight is only its rim.
                    e.upsertFrost(id: "f", targetRectCG: postButton, nowSec: t)
                    e.upsertFrost(id: "h", targetRectCG: CGRect(x: 44, y: 76, width: 220, height: 28), ownerID: "h1", accentColor: .teal, nowSec: t)
                }),
                ("helper_tag", overlay(after: 3) { e, t in
                    // Working right beside a label, its tag steps aside instead of covering it.
                    labels(e, t)
                    e.registerHelper(id: "h1", name: "Inbox", color: .amber, orbOriginCG: nil, nowSec: t)
                    e.moveHelperCursor(id: "h1", to: CGPoint(x: 430, y: 300), reduceMotion: true)
                    e.setHelperPhase(id: "h1", phase: .waitingForConfirm, nowSec: t + 2)
                }),
            ]
            var building = sampleWidget
            building.blocks = Array(sampleWidget.blocks.prefix(3))
            building.phase = .building
            let hovered = WidgetHoverState()
            hovered.hovering = true
            let widgets = [("widget", sampleWidget), ("widget_building", building), ("widget_text", textWidget)].map { name, widget in
                (name: "\(name)_\(look)", size: CGSize(width: 520, height: 480), view: AnyView(ZStack {
                    StandInApp(dark: dark)
                    GlassWidgetCardView(widget: widget, hoverState: hovered)
                }))
            }
            try await grabTogether(scenes.map { name, view in
                ("\(name)_\(look)", stage, AnyView(ZStack { StandInApp(dark: dark); view }))
            } + widgets, look, in: dir)
        }
    }

    static let sampleWidget = OverlayWidgetState(
        id: "w",
        title: "Mortgage",
        blocks: [
            .metric(label: "Monthly payment", value: "", expr: "price * 0.8 * 0.006 + pmi * 120",
                    format: "currency", badge: nil, badgeExpr: nil, badgeFormat: nil),
            .slider(id: "price", label: "Home price", min: 200_000, max: 1_200_000, step: 10_000, value: 540_000, format: "currency"),
            .picker(id: "term", label: nil, options: ["15 yr", "20 yr", "30 yr"], value: "30 yr"),
            .toggle(id: "pmi", label: "Include insurance", value: true),
            .chart(style: "area", points: [], formula: WidgetChartFormula(minX: 0, maxX: 30, steps: 30,
                   expr: "price * 0.8 * (1 - x / 30)", baselineExpr: "price * 0.8 * (1 - x / 30) * (1 - x / 75)"), height: 96),
            .actions(buttons: [WidgetActionButton(id: "save", label: "Save"), WidgetActionButton(id: "apply", label: "Apply", prominent: true)])
        ],
        anchorCG: .zero,
        size: CGSize(width: 340, height: 360),
        phase: .ready
    )

    private static let textWidget = OverlayWidgetState(
        id: "t",
        title: "Before you send the launch announcement to everyone",
        blocks: [
            .text(body: "Three things are still open. The date on slide 4 doesn't match the calendar invite.", icon: "exclamationmark.triangle"),
            .checklist(items: [WidgetChecklistItem(id: "1", text: "Fix the date on slide 4", done: true),
                               WidgetChecklistItem(id: "2", text: "Ask Dana to approve the final numbers before noon", done: false)]),
            .picker(id: "when", label: "Send", options: ["Now", "Tomorrow morning", "After Dana approves"], value: "Now"),
            .chart(style: "bar", points: [WidgetChartPoint(x: "Email", y: 420), WidgetChartPoint(x: "Slack", y: 180)], formula: nil, height: 96)
        ],
        anchorCG: .zero,
        size: CGSize(width: 340, height: 360),
        phase: .ready
    )
}

/// A plain document-style app window: a toolbar with a search field, some text, a photo and a Post button.
private struct StandInApp: View {
    let dark: Bool

    var body: some View {
        let ink = dark ? Color.white : Color.black
        let surface = dark ? Color(white: 0.12) : Color(white: 0.985)
        ZStack(alignment: .topLeading) {
            Shots.backdrop(light: !dark)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(surface)
                .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
                .padding(24)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.85)).frame(width: 12, height: 12) }
                    Spacer()
                    Text("Drafts").font(.system(size: 13, weight: .semibold)).foregroundStyle(ink.opacity(0.85))
                    Spacer()
                }
                .frame(height: 30)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12))
                    Text("Search").font(.system(size: 13))
                    Spacer()
                }
                .foregroundStyle(ink.opacity(0.45))
                .padding(.horizontal, 10)
                .frame(width: 220, height: 28)
                .background(RoundedRectangle(cornerRadius: 8).fill(ink.opacity(0.06)))
                .padding(.top, 12)
                Text("Weekend in the hills").font(.system(size: 22, weight: .bold)).foregroundStyle(ink)
                    .padding(.top, 22)
                Text("We left before sunrise and caught the first light over the ridge. The trail was quiet, the air was cold, and the valley slowly filled with fog.")
                    .font(.system(size: 13.5)).foregroundStyle(ink.opacity(0.7)).lineSpacing(3)
                    .frame(width: 420, alignment: .leading).padding(.top, 8)
                HStack(spacing: 12) {
                    LinearGradient(colors: [Color(red: 0.95, green: 0.55, blue: 0.3), Color(red: 0.35, green: 0.3, blue: 0.75)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .frame(width: 200, height: 110).clipShape(RoundedRectangle(cornerRadius: 10))
                    LinearGradient(colors: [Color(red: 0.2, green: 0.6, blue: 0.5), Color(red: 0.1, green: 0.25, blue: 0.35)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(width: 200, height: 110).clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .padding(.top, 16)
            }
            .padding(.leading, 44).padding(.top, 34)
            buttons(ink)
        }
    }

    @ViewBuilder private func buttons(_ ink: Color) -> some View {
            Text("Post").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: Shots.postButton.width, height: Shots.postButton.height)
                .background(Capsule().fill(Color(red: 0.11, green: 0.52, blue: 0.96)))
                .offset(x: Shots.postButton.minX, y: Shots.postButton.minY)
            Text("Save draft").font(.system(size: 14, weight: .medium)).foregroundStyle(ink.opacity(0.75))
                .frame(width: 104, height: 32)
                .background(Capsule().fill(ink.opacity(0.08)))
                .offset(x: Shots.postButton.minX - 116, y: Shots.postButton.minY)
    }
}

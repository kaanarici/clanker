import AppKit
import ComputahLiveCore
import SwiftUI

/// Real on-screen captures of the glass tools: an opaque stand-in app window, the live overlay (or a
/// real non-activating widget panel) on top, and a region grab of the composite so behind-window
/// blur and Liquid Glass render exactly as they do over other apps.
@MainActor
extension LiveDesignShots {
    static let glassStage = CGSize(width: 760, height: 440)
    static let postButton = CGRect(x: 548, y: 352, width: 92, height: 32)

    public static func generateGlass(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"

            let frost = LiveCompanionController(deltaIntervalMS: 0)
            let t0 = LiveClock.monotonicSeconds()
            frost.overlayEngine.upsertFrost(id: "f", targetRectCG: postButton, nowSec: t0)
            frost.stepRenderClock(nowSec: t0 + 1)
            urls.append(try await stage(overlay: overlay(frost), dark: dark, name: "frost_\(suffix)", in: dir))

            // Main and a helper at once: only the main agent fogs; the helper's spotlight is its rim.
            let together = LiveCompanionController(deltaIntervalMS: 0)
            let tt = LiveClock.monotonicSeconds()
            together.overlayEngine.upsertFrost(id: "f", targetRectCG: postButton, nowSec: tt)
            together.overlayEngine.upsertFrost(id: "h", targetRectCG: CGRect(x: 44, y: 76, width: 220, height: 28),
                                               ownerID: "h1", accentColor: .teal, nowSec: tt)
            together.stepRenderClock(nowSec: tt + 1)
            urls.append(try await stage(overlay: overlay(together), dark: dark, name: "frost_helper_\(suffix)", in: dir))

            let labels = LiveCompanionController(deltaIntervalMS: 0)
            let t1 = LiveClock.monotonicSeconds()
            let post = CGPoint(x: postButton.midX, y: postButton.midY)
            labels.overlayEngine.upsertLabel(id: "a", anchorCG: post, text: "Post it when you're ready",
                                             colorHex: dark ? "#FFFFFF" : "#1C1C1E", fontSize: 15,
                                             style: dark ? .dark : .light, tetherAnchorCG: post, nowSec: t1)
            let search = CGPoint(x: 120, y: 92)
            labels.overlayEngine.upsertLabel(id: "b", anchorCG: search, text: "Search lives here", fontSize: 15,
                                             style: .light, tetherAnchorCG: search, accentColor: .teal, nowSec: t1)
            labels.stepRenderClock(nowSec: t1 + 3)
            urls.append(try await stage(overlay: overlay(labels), dark: dark, name: "label_\(suffix)", in: dir))
            // Mid-reveal, to judge the word-by-word focus.
            labels.stepRenderClock(nowSec: t1 + 0.32)
            urls.append(try await stage(overlay: overlay(labels), dark: dark, name: "label_reveal_\(suffix)", in: dir))

            let confirm = LiveCompanionController(deltaIntervalMS: 0)
            let t2 = LiveClock.monotonicSeconds()
            confirm.overlayEngine.presentConfirm(id: "c", anchorCG: post, text: "Post", durationMS: 4000,
                                                 targetRectCG: postButton, nowSec: t2)
            confirm.stepRenderClock(nowSec: t2 + 1.6)
            urls.append(try await stage(overlay: overlay(confirm), dark: dark, name: "confirm_\(suffix)", in: dir))

            urls += try await stageWidget(dark: dark, suffix: suffix, in: dir)
        }
        return urls + (try await generateChrome(in: dir))
    }

    static func overlay(_ ctrl: LiveCompanionController) -> some View {
        OverlayCanvasView(snapshot: ctrl.renderSnapshot, cursorOpacity: 0)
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

    /// Grabs `rect` (top-left global points) of the live screen.
    private static func grab(_ rect: CGRect, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))", url.path]
        try p.run()
        p.waitUntilExit()
    }

    /// The stand-in app window, placed near the top-left of the main screen. Returns it and its rect
    /// in top-left global points.
    private static func backdropWindow(dark: Bool, size: CGSize) -> (NSWindow, CGRect) {
        let screen = NSScreen.screens[0]
        let origin = CGPoint(x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.maxY - 60 - size.height)
        let window = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .floating
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: StandInApp(dark: dark, showsButtons: size == glassStage).frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        return (window, CGRect(x: origin.x, y: screen.frame.maxY - origin.y - size.height, width: size.width, height: size.height))
    }

    static func stage<V: View>(overlay: V, dark: Bool, name: String, size: CGSize? = nil, in dir: URL) async throws -> URL {
        let size = size ?? glassStage
        let (back, rect) = backdropWindow(dark: dark, size: size)
        let top = NSWindow(contentRect: back.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        top.isOpaque = false
        top.backgroundColor = .clear
        top.hasShadow = false
        top.ignoresMouseEvents = true
        top.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        top.appearance = back.appearance
        top.sharingType = .readOnly
        top.contentView = NSHostingView(rootView: overlay.frame(width: size.width, height: size.height))
        top.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1400))
        let url = dir.appendingPathComponent("\(name).png")
        try grab(rect, to: url)
        top.orderOut(nil)
        back.orderOut(nil)
        return url
    }

    /// The card while it streams (the last blocks caught mid-focus), then settled.
    private static func stageWidget(dark: Bool, suffix: String, in dir: URL) async throws -> [URL] {
        let (back, rect) = backdropWindow(dark: dark, size: CGSize(width: 520, height: 560))
        let full = sampleWidget
        var partial = full
        partial.blocks = Array(full.blocks.prefix(3))
        partial.phase = .building
        let cardSize = CGSize(width: full.size.width, height: full.size.height + GlassWidgetCardView.headerHeight)
        let host = NSHostingView(rootView: GlassWidgetCardView(widget: partial))
        let frame = NSRect(x: back.frame.midX - cardSize.width / 2, y: back.frame.midY - cardSize.height / 2,
                           width: cardSize.width, height: cardSize.height)
        let panel = WidgetPanelManager.makeFloatingPanel(frame: frame, content: host)
        panel.appearance = back.appearance
        panel.sharingType = .readOnly
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1400))
        host.rootView = GlassWidgetCardView(widget: full)
        try await Task.sleep(for: .milliseconds(90))
        let streaming = dir.appendingPathComponent("widget_streaming_\(suffix).png")
        try grab(rect, to: streaming)
        try await Task.sleep(for: .milliseconds(1200))
        let settled = dir.appendingPathComponent("widget_\(suffix).png")
        try grab(rect, to: settled)
        panel.orderOut(nil)
        back.orderOut(nil)
        return [streaming, settled]
    }
}

/// A plain document-style app window: a toolbar with a search field, some text, a photo and a Post button.
private struct StandInApp: View {
    let dark: Bool
    let showsButtons: Bool

    var body: some View {
        let ink = dark ? Color.white : Color.black
        let surface = dark ? Color(white: 0.12) : Color(white: 0.985)
        ZStack(alignment: .topLeading) {
            if dark { LiveDesignShots.wallpaper } else { LiveDesignShots.lightWallpaper }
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
            if showsButtons { buttons(ink) }
        }
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    @ViewBuilder private func buttons(_ ink: Color) -> some View {
            Text("Post").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: LiveDesignShots.postButton.width, height: LiveDesignShots.postButton.height)
                .background(Capsule().fill(Color(red: 0.11, green: 0.52, blue: 0.96)))
                .offset(x: LiveDesignShots.postButton.minX, y: LiveDesignShots.postButton.minY)
            Text("Save draft").font(.system(size: 14, weight: .medium)).foregroundStyle(ink.opacity(0.75))
                .frame(width: 104, height: 32)
                .background(Capsule().fill(ink.opacity(0.08)))
                .offset(x: LiveDesignShots.postButton.minX - 116, y: LiveDesignShots.postButton.minY)
    }
}

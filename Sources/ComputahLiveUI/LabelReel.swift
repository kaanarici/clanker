import AppKit
import ComputahLiveCore
import SwiftUI

/// Design tool: a finished label with its × showing is dragged quickly across a plain backdrop, then
/// moved by an edit (which slides), and recorded, so the × can be checked to ride with its label.
@MainActor
public enum LabelReel {
    public static func record(to url: URL) async throws {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let size = CGSize(width: 900, height: 360)
        let screen = MotionReel.stage.visibleFrame
        let origin = CGPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
        let screenH = NSScreen.screens[0].frame.height
        let stageCG = CGPoint(x: origin.x, y: screenH - origin.y - size.height)
        let at = { (x: CGFloat, y: CGFloat) in CGPoint(x: stageCG.x + x, y: stageCG.y + y) }

        let id = "drag"
        ctrl.overlayEngine.upsertLabel(id: id, anchorCG: at(160, 180), text: "Drag me around", style: .light,
                                       nowSec: LiveClock.monotonicSeconds() - 5)
        LabelHover.shared.isDragging = true
        LabelHover.shared.hit = LabelHits.Hit(id: id, rect: .zero, isLabel: true, closeAt: .zero)
        defer { LabelHover.shared.isDragging = false; LabelHover.shared.hit = nil }

        let view = ZStack {
            Color(red: 0.16, green: 0.24, blue: 0.5)
            ReelCanvas(frame: ctrl.frame, stageOriginCG: stageCG)
        }
        .frame(width: size.width, height: size.height)
        let window = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .screenSaver
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()

        // Like the drag gesture: each frame the label is moved straight to the pointer and the stage ticked.
        var dragStart: Double?
        let ticker = FrameTicker(view: window.contentView!) { presentAt in
            let now = LiveClock.monotonicSeconds() + presentAt
            if let s = dragStart, now - s < 2.4 {
                let t = (now - s) / 2.4
                ctrl.overlayEngine.moveLabel(id: id, toCG: at(160 + 580 * CGFloat(t), 180 + 110 * CGFloat(sin(t * 4 * .pi))))
            }
            ctrl.stepRenderClock(nowSec: now)
        }
        try await Task.sleep(for: .milliseconds(800))

        let rect = "\(Int(origin.x)),\(Int(screenH - origin.y - size.height)),\(Int(size.width)),\(Int(size.height))"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let rec = Process()
        rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        rec.arguments = ["-x", "-v", "-V", "5", "-R", rect, url.path]
        try rec.run()
        try await Task.sleep(for: .milliseconds(700))
        dragStart = LiveClock.monotonicSeconds()
        try await Task.sleep(for: .milliseconds(2700))
        // An edit that moves the label: it slides to its new place.
        let current = ctrl.overlayEngine.label(id: id)?.anchorCG ?? at(740, 180)
        ctrl.overlayEngine.upsertLabel(id: id, anchorCG: current, text: "Drag me around", style: .light, moveTo: at(300, 120))
        rec.waitUntilExit()
        ticker.stop()
        window.orderOut(nil)
    }
}

private struct ReelCanvas: View {
    @ObservedObject var frame: OverlayFrame
    let stageOriginCG: CGPoint
    @ObservedObject private var hover = LabelHover.shared

    var body: some View {
        OverlayCanvasView(snapshot: frame.snapshot, stageOriginCG: stageOriginCG, cursorOpacity: 0,
                          closeMarkFor: hover.hit?.id)
    }
}

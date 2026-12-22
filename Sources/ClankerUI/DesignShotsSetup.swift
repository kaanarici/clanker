import AppKit
import ClankerCore
import SwiftUI

@MainActor
extension LiveDesignShots {
    static func generateSetupShots(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        // Orb at real sizes (menu bar, Dock flight at 64 and 128 pt tiles, composer), idle then
        // listening, and one large listening orb to judge the core inside the glass, on dark and light.
        do {
            let sizes: [CGFloat] = [22, 35, 58, 70]
            let board = VStack(spacing: 0) {
                ForEach([false, true], id: \.self) { light in
                    HStack(spacing: 26) {
                        ForEach(sizes, id: \.self) { size in
                            LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: size, animated: false)
                        }
                        ForEach(sizes, id: \.self) { size in
                            LuminousVoiceOrbView(voiceLevel: 0.6, isListening: true, phase: 0.8, size: size, animated: false)
                        }
                        LuminousVoiceOrbView(voiceLevel: 0.3, isListening: true, phase: 0.8, size: 170, animated: false)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(light ? AnyView(lightWallpaper) : AnyView(LinearGradient(colors: LiveVisualTokens.heroSky, startPoint: .top, endPoint: .bottom)))
                    .environment(\.colorScheme, light ? .light : .dark)
                }
            }
            let url = dir.appendingPathComponent("orb_board.png")
            try await capture(board, size: CGSize(width: 900, height: 440), to: url)
            urls.append(url)
        }
        // Solid shapes and heavy strokes: a grey panel, a solid red dot, thick bars, a filled square.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let e = ctrl.overlayEngine
            e.upsertStroke(id: "panel", kind: .rect, pointsCG: [CGPoint(x: 30, y: 30), CGPoint(x: 250, y: 170)],
                           style: InkStyle(colorHex: "#3A3A3C", strokeWidth: 2), isFinalized: true, fillHex: "#3A3A3CE6", reduceMotion: true)
            e.upsertLabel(id: "pl", anchorCG: CGPoint(x: 140, y: 100), text: "Score 2048", colorHex: "#FFFFFF", fontSize: 22, weight: .semibold, style: .plain, reduceMotion: true)
            e.upsertStroke(id: "dot", kind: .circle, pointsCG: [CGPoint(x: 290, y: 70), CGPoint(x: 350, y: 130)],
                           style: InkStyle(colorHex: "#FF3B30", strokeWidth: 3), isFinalized: true, fillHex: "#FF3B30", reduceMotion: true)
            for (i, h) in [CGFloat(60), 110, 85, 140].enumerated() {
                let x = 400 + CGFloat(i) * 36
                e.upsertStroke(id: "bar\(i)", kind: .polyline, pointsCG: [CGPoint(x: x, y: 175), CGPoint(x: x, y: 175 - h)],
                               style: InkStyle(colorHex: "#0A84FF", strokeWidth: 20), isFinalized: true, reduceMotion: true)
            }
            e.upsertStroke(id: "sq", kind: .fill, pointsCG: [CGPoint(x: 560, y: 60), CGPoint(x: 640, y: 60), CGPoint(x: 640, y: 140), CGPoint(x: 560, y: 140)],
                           style: InkStyle(colorHex: "#34C759", strokeWidth: 2), isFinalized: true, fillHex: "#34C759", reduceMotion: true)
            ctrl.stepRenderClock(nowSec: LiveClock.monotonicSeconds() + 0.5)
            let snap = ctrl.renderSnapshot
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack { if light { lightWallpaper } else { wallpaper }; OverlayCanvasView(snapshot: snap) }
                        .frame(width: 680, height: 200).clipped()
                }
            }
            let url = dir.appendingPathComponent("shapes_solid.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 1360, height: 200), to: url)
            urls.append(url)
        }
        // Drawing kit: highlighter, filled shapes, platter radius, label sizes, a custom font, erasing.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let e = ctrl.overlayEngine
            func line(_ a: CGPoint, _ b: CGPoint) -> [CGPoint] { (0...20).map { i in
                let t = CGFloat(i) / 20; return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) } }
            let wobble = line(CGPoint(x: 68, y: 52), CGPoint(x: 270, y: 47)).enumerated().map { i, p in
                CGPoint(x: p.x, y: p.y + CGFloat(sin(Double(i) * 1.7)) * 4) }
            e.upsertStroke(id: "hl", kind: .polyline, pointsCG: wobble,
                           style: InkStyle(colorHex: "#FFD60A", strokeWidth: 18, opacity: 0.45), isFinalized: true, highlighter: true, reduceMotion: true)
            e.upsertStroke(id: "box", kind: .rect, pointsCG: [CGPoint(x: 330, y: 24), CGPoint(x: 470, y: 84)],
                           style: InkStyle(colorHex: "#0A84FF", strokeWidth: 3), isFinalized: true, fillHex: "#0A84FF33", reduceMotion: true)
            e.upsertStroke(id: "dot", kind: .circle, pointsCG: [CGPoint(x: 510, y: 24), CGPoint(x: 570, y: 84)],
                           style: InkStyle(colorHex: "#FF453A", strokeWidth: 3), isFinalized: true, fillHex: "#FF453A55", reduceMotion: true)
            e.upsertLabel(id: "cap", anchorCG: CGPoint(x: 90, y: 140), text: "Caption", fontSize: 13, reduceMotion: true)
            e.upsertLabel(id: "title", anchorCG: CGPoint(x: 240, y: 140), text: "Title", fontSize: 22, weight: .semibold, reduceMotion: true)
            e.upsertLabel(id: "big", anchorCG: CGPoint(x: 420, y: 140), text: "Big", fontSize: 30, weight: .bold, reduceMotion: true)
            e.upsertLabel(id: "serif", anchorCG: CGPoint(x: 150, y: 220), text: "Set in Georgia", fontSize: 18, fontName: "Georgia", reduceMotion: true)
            e.upsertLabel(id: "plat", anchorCG: CGPoint(x: 420, y: 220), text: "Open the Layers panel and drag the sky layer below the branch", fontSize: 15, weight: .semibold,
                          platterRect: CGRect(x: 330, y: 196, width: 180, height: 48), cornerRadius: 8, reduceMotion: true)
            e.upsertStroke(id: "erased", kind: .polyline, pointsCG: line(CGPoint(x: 40, y: 290), CGPoint(x: 560, y: 290)),
                           style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            e.erase(alongCG: [CGPoint(x: 300, y: 290)], radius: 40)
            ctrl.stepRenderClock(nowSec: LiveClock.monotonicSeconds() + 0.5)
            // Plain app text under the overlay, for the highlighter to mark.
            let scene = ZStack(alignment: .topLeading) {
                lightWallpaper
                Text("Quarterly totals are final").font(.system(size: 17, weight: .medium)).foregroundStyle(.black.opacity(0.85))
                    .position(x: 170, y: 50)
                OverlayCanvasView(snapshot: ctrl.renderSnapshot)
            }
            let url = dir.appendingPathComponent("drawing_kit.png")
            try await capture(scene, size: CGSize(width: 600, height: 320), to: url)
            urls.append(url)
        }
        return urls
    }
}

import AppKit
import ComputahLiveCore
import SwiftUI

@MainActor
extension LiveDesignShots {
    static func generateLabelShots(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        // Annotations: pen circle, a bare label, a glass platter with text, and the acting cursor.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let engine = ctrl.overlayEngine
            let ring = (0...40).map { i -> CGPoint in
                let a = Double(i) / 40 * 2 * .pi - 0.4
                return CGPoint(x: 210 + 92 * cos(a) + 3 * sin(a * 3), y: 170 + 44 * sin(a))
            }
            let shaft = (0...24).map { i -> CGPoint in
                let t = CGFloat(i) / 24
                return CGPoint(x: 330 + 90 * t, y: 280 - 70 * t + 14 * sin(t * .pi))
            }
            engine.upsertStroke(id: "arrow", kind: .arrow, pointsCG: shaft,
                                style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            engine.upsertStroke(id: "ring", kind: .circle, pointsCG: ring,
                                style: InkStyle(colorHex: "#FFD60A", strokeWidth: 4), isFinalized: true, reduceMotion: true)
            engine.upsertLabel(id: "hint", anchorCG: CGPoint(x: 210, y: 252), text: "Save it here",
                               colorHex: "#FFD60A", fontSize: 17, reduceMotion: true)
            engine.upsertLabel(id: "note", anchorCG: CGPoint(x: 560, y: 160), text: "Then export as PDF",
                               fontSize: 15, weight: .semibold,
                               platterRect: CGRect(x: 450, y: 136, width: 220, height: 48), reduceMotion: true)
            _ = engine.cursorEngine.moveTo(CGPoint(x: 290, y: 190), preset: .fast, reduceMotion: true)
            engine.cursorEngine.emitClickRipple(at: CGPoint(x: 290, y: 190), nowSec: LiveClock.monotonicSeconds())
            ctrl.stepRenderClock()
            let scene = ZStack {
                wallpaper
                OverlayCanvasView(snapshot: ctrl.renderSnapshot)
            }
            let url = dir.appendingPathComponent("annotations.png")
            try await capture(scene, size: CGSize(width: 760, height: 330), to: url)
            urls.append(url)
            // Hovering the ring: its × at its top-left corner, as a label shows its own.
            let hovered = dir.appendingPathComponent("annotations_close.png")
            try await capture(ZStack { wallpaper; OverlayCanvasView(snapshot: ctrl.renderSnapshot, closeMarkFor: "ring") },
                              size: CGSize(width: 760, height: 330), to: hovered)
            urls.append(hovered)
        }
        // Label writing: the pill settles in, then the text appears in one soft sweep.
        do {
            let times: [Double] = [0.02, 0.06, 0.1, 0.16, 0.24, 0.32, 0.42, 0.52, 0.62, 0.8]
            var frames: [OverlayRenderSnapshot] = []
            for t in times {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                ctrl.overlayEngine.upsertLabel(id: "step", anchorCG: CGPoint(x: 230, y: 40),
                                               text: "1. Use Quick Selection (W) to select the branch", fontSize: 17, nowSec: t0)
                ctrl.stepRenderClock(nowSec: t0 + t)
                frames.append(ctrl.renderSnapshot)
            }
            let strip = VStack(spacing: 0) {
                ForEach(Array(frames.enumerated()), id: \.offset) { i, snap in
                    ZStack {
                        if i % 2 == 0 { lightWallpaper } else { wallpaper }
                        OverlayCanvasView(snapshot: snap)
                    }
                    .frame(width: 460, height: 80)
                }
            }
            let url = dir.appendingPathComponent("label_writing.png")
            try LiveSnapshotRenderer.renderPNG(strip, size: CGSize(width: 460, height: 800), to: url)
            urls.append(url)
        }
        // Label edge cases, each frozen at a telling moment.
        do {
            let long = "Open the Layers panel, then drag the sky layer below the branch so the mask only hides the background"
            struct Case { let title: String; let build: (OverlayStageEngine, Double) -> Void; let at: Double }
            let cases: [Case] = [
                Case(title: "wrapping, mid-write", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: long, nowSec: t) }, at: 1.1),
                Case(title: "wrapping, done", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: long, nowSec: t) }, at: 3),
                Case(title: "clamped at right edge", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 590, y: 30), text: "Export as PDF from here", nowSec: t) }, at: 2),
                Case(title: "overlong word", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Rename ComputahLiveOverlayStageRenderingPipelineConfigurationFile.swift", nowSec: t) }, at: 3),
                Case(title: "explicit newline", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Step 1\nClick Share, then Export", nowSec: t) }, at: 2),
                Case(title: "second label right after the first", build: { e, t in
                    let first = "1. Select the branch"
                    e.upsertLabel(id: "a", anchorCG: CGPoint(x: 200, y: 24), text: first, nowSec: t)
                    let finish = t + OverlayStageEngine.labelLeadSec + OverlayStageEngine.labelRevealSec(characters: first.count)
                    e.upsertLabel(id: "b", anchorCG: CGPoint(x: 200, y: 76), text: "2. Add a layer mask", nowSec: finish + 0.02)
                }, at: 0.08 + OverlayStageEngine.labelRevealSec(characters: 20) + 0.16),
                Case(title: "reduce motion", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Shown at once, no pen", reduceMotion: true, nowSec: t) }, at: 0.05),
                Case(title: "custom ink colour", build: { e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 30), text: "Blue text label", colorHex: "#0A64D8", weight: .semibold, nowSec: t) }, at: 2)
            ]
            var frames: [(String, OverlayRenderSnapshot)] = []
            for c in cases {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                c.build(ctrl.overlayEngine, t0)
                ctrl.stepRenderClock(nowSec: t0 + c.at)
                frames.append((c.title, ctrl.renderSnapshot))
            }
            let board = VStack(spacing: 0) {
                ForEach(Array(frames.enumerated()), id: \.offset) { i, item in
                    ZStack(alignment: .topLeading) {
                        if i % 2 == 0 { lightWallpaper } else { wallpaper }
                        OverlayCanvasView(snapshot: item.1)
                        Text(item.0).font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                            .padding(4).background(.black.opacity(0.35)).padding(4)
                    }
                    .frame(width: 600, height: i < 2 ? 150 : 110)
                    .clipped()
                }
            }
            let url = dir.appendingPathComponent("label_cases.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 600, height: 960), to: url)
            urls.append(url)
        }
        // Every issue the banner can show, on light and dark backgrounds.
        do {
            let kinds: [LiveIssue.Kind] = [.offline, .slowConnection, .reconnecting(secondsLeft: 7), .connectionFailed, .serviceUnavailable,
                                           .keyMissing, .keyRejected, .limitReached, .microphoneOff, .screenRecordingOff,
                                           .accessibilityOff, .captureFailed, .displayChanged, .requestTooLong, .driverRestarting]
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack {
                        if light { lightWallpaper } else { wallpaper }
                        VStack(spacing: 10) {
                            ForEach(Array(kinds.enumerated()), id: \.offset) { _, k in
                                IssueBanner(issue: LiveIssue(k), perform: { _ in }, dismiss: {})
                            }
                        }
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                    .frame(width: 420, height: 1060)
                }
            }
            let url = dir.appendingPathComponent("issues.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 840, height: 1060), to: url)
            urls.append(url)
        }
        // Label styles (light pill, dark pill, bare text) in a few colours, on light and dark backgrounds.
        do {
            let colors: [(String, String)] = [("#FFFFFF", "Yes, I can hear you"), ("#E5173F", "Write that in red"), ("#2F7BFF", "Score: 2048")]
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let t0 = LiveClock.monotonicSeconds()
            for (row, style) in [LabelStyle.light, .dark, .plain].enumerated() {
                for (col, c) in colors.enumerated() {
                    ctrl.overlayEngine.upsertLabel(id: "\(row)-\(col)", anchorCG: CGPoint(x: 110 + CGFloat(col) * 210, y: 40 + CGFloat(row) * 60),
                                                   text: c.1, colorHex: c.0, style: style, reduceMotion: true, nowSec: t0)
                }
            }
            ctrl.stepRenderClock(nowSec: t0 + 0.1)
            let snap = ctrl.renderSnapshot
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack { if light { lightWallpaper } else { wallpaper }; OverlayCanvasView(snapshot: snap) }
                        .frame(width: 660, height: 210).clipped()
                }
            }
            let url = dir.appendingPathComponent("label_styles.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 1320, height: 210), to: url)
            urls.append(url)
        }
        // Editing a label in place eases from the old look to the new: "write that in red", "make it
        // bigger" (and move it), a new value, then dismissing it. Each row is one change, frame by frame.
        do {
            let offsets: [Double] = [0, 0.05, 0.1, 0.15, 0.21, 0.3]
            func frames(_ change: (OverlayStageEngine, Double) -> Void) -> [OverlayRenderSnapshot] {
                offsets.map { off in
                    let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                    let t0 = LiveClock.monotonicSeconds()
                    ctrl.overlayEngine.upsertLabel(id: "a", anchorCG: CGPoint(x: 170, y: 60), text: "Yes, I can hear you", style: .dark, nowSec: t0)
                    var t = t0
                    while t < t0 + 1.2 { t += 1.0 / 60; ctrl.stepRenderClock(nowSec: t) }
                    change(ctrl.overlayEngine, t)
                    let end = t + off
                    while t < end { t += 1.0 / 60; ctrl.stepRenderClock(nowSec: t) }
                    ctrl.stepRenderClock(nowSec: end)
                    return ctrl.renderSnapshot
                }
            }
            let text = "Yes, I can hear you"
            let rows = [
                frames { e, t in e.upsertLabel(id: "a", anchorCG: .zero, text: text, colorHex: "#E5173F", nowSec: t) },
                frames { e, t in e.upsertLabel(id: "a", anchorCG: .zero, text: text, colorHex: "#E5173F", fontSize: 26, moveTo: CGPoint(x: 170, y: 72), nowSec: t) },
                frames { e, t in e.upsertLabel(id: "a", anchorCG: .zero, text: "Score: 2048", fillHex: "#FFD60A", nowSec: t) },
                frames { e, _ in e.dismissLabel(id: "a") }
            ]
            let board = VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, snap in
                            ZStack { lightWallpaper; OverlayCanvasView(snapshot: snap) }.frame(width: 340, height: 130).clipped()
                        }
                    }
                }
            }
            let url = dir.appendingPathComponent("label_restyle.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 2040, height: 520), to: url)
            urls.append(url)
        }
        // The connector line: none for a label on its own point, none when the target is right
        // beside it, and a line only to a target away from the label. The last row is it drawing in.
        do {
            func snap(_ build: (OverlayStageEngine, Double) -> Void, at: Double) -> OverlayRenderSnapshot {
                let ctrl = LiveCompanionController(deltaIntervalMS: 0)
                let t0 = LiveClock.monotonicSeconds()
                build(ctrl.overlayEngine, t0)
                ctrl.stepRenderClock(nowSec: t0 + at)
                return ctrl.renderSnapshot
            }
            let target = CGPoint(x: 420, y: 120)
            func scene(_ s: OverlayRenderSnapshot) -> some View {
                ZStack(alignment: .topLeading) {
                    lightWallpaper
                    RoundedRectangle(cornerRadius: 7).fill(.white).frame(width: 96, height: 30)
                        .overlay(Text("Export").font(.system(size: 13, weight: .medium)).foregroundStyle(.black.opacity(0.8)))
                        .position(target)
                    OverlayCanvasView(snapshot: s)
                }
                .frame(width: 560, height: 180).clipped()
            }
            let still = [
                snap({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 420, y: 80), text: "Export here", nowSec: t) }, at: 2),
                snap({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 420, y: 92), text: "Export here", tetherAnchorCG: CGPoint(x: 420, y: 108), nowSec: t) }, at: 2),
                snap({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 150, y: 40), text: "Export here", tetherAnchorCG: target, nowSec: t) }, at: 2),
                snap({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 150, y: 40), text: "Export here", style: .dark, tetherAnchorCG: target, nowSec: t) }, at: 2)
            ]
            let drawing = [0.06, 0.14, 0.2, 0.26, 0.32, 0.45].map { at in
                snap({ e, t in e.upsertLabel(id: "a", anchorCG: CGPoint(x: 150, y: 40), text: "Export here", tetherAnchorCG: target, nowSec: t) }, at: at)
            }
            let board = VStack(spacing: 0) {
                HStack(spacing: 0) { ForEach(Array(still.enumerated()), id: \.offset) { _, s in scene(s) } }
                HStack(spacing: 0) { ForEach(Array(drawing.prefix(4).enumerated()), id: \.offset) { _, s in scene(s) } }
            }
            let url = dir.appendingPathComponent("label_connector.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 2240, height: 360), to: url)
            urls.append(url)
        }
        // Everything the agent can set, side by side: label fill, text colour, font, weight, size,
        // opacity, corner radius; line colour, width, opacity, dash; highlight colour and opacity.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let e = ctrl.overlayEngine
            let t0 = LiveClock.monotonicSeconds()
            func line(_ y: CGFloat, _ x0: CGFloat, _ x1: CGFloat) -> [CGPoint] { [CGPoint(x: x0, y: y), CGPoint(x: x1, y: y)] }
            e.upsertLabel(id: "f1", anchorCG: CGPoint(x: 110, y: 40), text: "Yellow pill", colorHex: "#1C1C1E", fillHex: "#FFD60A", nowSec: t0)
            e.upsertLabel(id: "f2", anchorCG: CGPoint(x: 290, y: 40), text: "Blue glass", fillHex: "#0A84FFB0", weight: .semibold, nowSec: t0)
            e.upsertLabel(id: "f3", anchorCG: CGPoint(x: 470, y: 40), text: "Square corners", fillHex: "#FFFFFF", cornerRadius: 4, nowSec: t0)
            e.upsertLabel(id: "f4", anchorCG: CGPoint(x: 660, y: 40), text: "Half opacity", baseOpacity: 0.5, style: .dark, nowSec: t0)
            e.upsertLabel(id: "g1", anchorCG: CGPoint(x: 140, y: 110), text: "Georgia, 24", fontSize: 24, fontName: "Georgia", nowSec: t0)
            e.upsertLabel(id: "g2", anchorCG: CGPoint(x: 400, y: 110), text: "Heavy 34", fontSize: 34, weight: .heavy, style: .plain, nowSec: t0)
            e.upsertLabel(id: "g3", anchorCG: CGPoint(x: 640, y: 110), text: "Menlo", colorHex: "#34C759", fontSize: 16, fontName: "Menlo", style: .dark, nowSec: t0)
            e.upsertStroke(id: "s1", kind: .polyline, pointsCG: line(180, 40, 240), style: InkStyle(colorHex: "#FF3B30", strokeWidth: 2), isFinalized: true, reduceMotion: true)
            e.upsertStroke(id: "s2", kind: .polyline, pointsCG: line(180, 280, 480), style: InkStyle(colorHex: "#AF52DE", strokeWidth: 4, dash: .dashed), isFinalized: true, reduceMotion: true)
            e.upsertStroke(id: "s3", kind: .polyline, pointsCG: line(180, 520, 740), style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 5, dash: .dotted), isFinalized: true, reduceMotion: true)
            e.upsertStroke(id: "s4", kind: .polyline, pointsCG: line(232, 40, 360), style: InkStyle(colorHex: "#0A84FF", strokeWidth: 36, opacity: 0.35), isFinalized: true, reduceMotion: true)
            e.upsertStroke(id: "h1", kind: .polyline, pointsCG: line(232, 400, 560), style: InkStyle(colorHex: "#34C759", strokeWidth: 22, opacity: 0.45), isFinalized: true, highlighter: true, reduceMotion: true)
            e.upsertStroke(id: "h2", kind: .polyline, pointsCG: line(232, 590, 740), style: InkStyle(colorHex: "#FF2D55", strokeWidth: 30, opacity: 0.3), isFinalized: true, highlighter: true, reduceMotion: true)
            ctrl.stepRenderClock(nowSec: t0 + 2)
            let snap = ctrl.renderSnapshot
            let board = HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { light in
                    ZStack { if light { lightWallpaper } else { wallpaper }; OverlayCanvasView(snapshot: snap) }
                        .frame(width: 780, height: 270).clipped()
                }
            }
            let url = dir.appendingPathComponent("label_properties.png")
            try LiveSnapshotRenderer.renderPNG(board, size: CGSize(width: 1560, height: 270), to: url)
            urls.append(url)
        }
        // Transition: composer folds into the orb and the pill emerges.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let frames = try await captureTransition(scene(ctrl, editing: false, top: 30), size: CGSize(width: 420, height: 200),
                                                     delays: [0.0, 0.04, 0.08, 0.12, 0.16, 0.22, 0.3, 0.5], to: dir, name: "fold") {
                ctrl.isCompactVoiceMode = true
            }
            urls.append(contentsOf: frames)
            let back = LiveCompanionController(deltaIntervalMS: 0)
            back.isCompactVoiceMode = true
            let unfold = try await captureTransition(scene(back, editing: false, top: 30), size: CGSize(width: 420, height: 200),
                                                     delays: [0.0, 0.04, 0.08, 0.12, 0.16, 0.22, 0.3, 0.5], to: dir, name: "unfold") {
                back.isCompactVoiceMode = false
            }
            urls.append(contentsOf: unfold)
        }
        return urls
    }
}

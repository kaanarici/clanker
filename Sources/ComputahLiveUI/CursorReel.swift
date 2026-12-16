import AppKit
import ComputahLiveCore
import SwiftUI

/// Design tool: plays a scripted cursor moment (wave, orb) and records it as a movie, so motion can be judged
/// instead of guessed from stills.
@MainActor
public enum CursorReel {
    public static func record(_ name: String, to dir: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        switch name {
        case "wave": return try waveReels(dir)
        default: return try await orbReels(dir)
        }
    }

    // MARK: Wave (offline, frame-exact)

    /// The idle wave, 30 fps: it rests, starts waving, then moves at 7 s and rests again. Big at 4x
    /// with an actual-size copy, plus the tip's measured position in every still frame.
    static func waveReels(_ dir: URL) throws -> [URL] {
        var urls: [URL] = []
        let fps = 30.0, seconds = 9.0, zoom: CGFloat = 4
        let size = CGSize(width: 240, height: 180)
        let tipAt = CGPoint(x: 70, y: 50)
        do {
            let frames = dir.appendingPathComponent("wave_frames")
            try? FileManager.default.removeItem(at: frames)
            let idle = CursorIdle()
            var tips: [String] = ["frame,t,angle_deg,tip_x,tip_y"]
            for i in 0..<Int(seconds * fps) {
                let t = Double(i) / fps
                var s = CursorState(positionCG: .zero, visible: true)
                // A short move at 7 s: the wave must stop at once and only come back after stillness.
                if t >= 7.0, t < 7.25 {
                    s.positionCG = CGPoint(x: CGFloat((t - 7.0) * 40), y: 0)
                    s.velocityCG = CGPoint(x: 160, y: 0)
                } else if t >= 7.25 { s.positionCG = CGPoint(x: 10, y: 0) }
                let wave = idle.wave(s, now: t, reduceMotion: false)
                let shown = CGPoint(x: tipAt.x / zoom + s.positionCG.x / 4, y: tipAt.y / zoom)
                let view = ZStack(alignment: .topLeading) {
                    LiveDesignShots.wallpaper
                    Canvas { ctx, _ in
                        ctx.scaleBy(x: zoom, y: zoom)
                        // A pin at the tip, so the eye can check it never slides.
                        ctx.fill(Path(ellipseIn: CGRect(x: shown.x - 0.6, y: shown.y - 0.6, width: 1.2, height: 1.2)), with: .color(.red))
                        AgentCursorRenderer.draw(in: &ctx, at: shown, state: s, time: t, wave: wave)
                    }
                    Canvas { ctx, _ in AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: 16, y: 14), state: s, time: t, wave: wave) }
                        .frame(width: 50, height: 44).offset(x: size.width - 56, y: size.height - 48)
                    Text(String(format: "%.2fs  %+.1f°", t, Double(wave) * 180 / .pi))
                        .font(.system(size: 9, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.8)).padding(5)
                }
                try LiveSnapshotRenderer.renderPNG(view, size: size, scale: 2,
                                                   to: frames.appendingPathComponent(String(format: "f%04d.png", i)))
                if s.positionCG == .zero || t >= 7.25 {
                    let tip = measureTip(wave: wave, time: t)
                    tips.append(String(format: "%d,%.3f,%.3f,%.2f,%.2f", i, t, Double(wave) * 180 / .pi, tip.x, tip.y))
                }
            }
            let csv = dir.appendingPathComponent("wave_tip.csv")
            try tips.joined(separator: "\n").write(to: csv, atomically: true, encoding: .utf8)
            urls.append(csv)
            urls += try encode(frames: frames, fps: fps, name: "wave", in: dir,
                               strip: [0, 45, 60, 75, 90, 105, 120, 150, 180, 210, 212, 216, 222, 240, 269])
        }
        return urls
    }

    /// The visible tip, in points at 1x: the white pixel that sits furthest up-left (min x + y), found
    /// on an 8x render of the pointer alone.
    static func measureTip(wave: CGFloat, time: Double) -> CGPoint {
        let k: CGFloat = 8, pad: CGFloat = 6
        let view = Canvas { ctx, _ in
            ctx.scaleBy(x: k, y: k)
            AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: pad, y: pad), state: CursorState(positionCG: .zero, visible: true),
                                     time: time, wave: wave)
        }.frame(width: 40 * k, height: 40 * k)
        let r = ImageRenderer(content: view)
        r.scale = 1
        guard let img = r.cgImage, let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return .zero }
        let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8
        var sum = CGFloat.infinity, w: CGFloat = 0, acc = CGPoint.zero
        for y in 0..<img.height { for x in 0..<img.width {
            let o = y * bpr + x * bpp
            guard p[o + 3] > 200, p[o] > 200, p[o + 1] > 200, p[o + 2] > 200 else { continue }
            let d = CGFloat(x + y)
            if d < sum - 0.5 { sum = d; w = 1; acc = CGPoint(x: x, y: y) }
            else if d < sum + 0.5 { w += 1; acc.x += CGFloat(x); acc.y += CGFloat(y) }
        } }
        return CGPoint(x: acc.x / w / k - pad, y: acc.y / w / k - pad)
    }

    // MARK: Orb (a real window, recorded)

    /// Leaving the orb, flying home, leaving again, and a new task arriving mid-flight home. A real
    /// orb and the real overlay canvas, driven by the real cursor engine.
    static func orbReels(_ dir: URL) async throws -> [URL] {
        let url = dir.appendingPathComponent("orb.mov")
        let size = CGSize(width: 560, height: 300)
        let orb = CGPoint(x: 70, y: 70)
        let off = AgentCursorRenderer.bodyCentreOffset
        let rest = CGPoint(x: orb.x - off.width, y: orb.y - off.height)
        let engine = OverlayStageEngine(cursorEngine: CursorMotionEngine(initialPositionCG: rest))
        let home = CursorHome.shared
        home.isHome = true; home.fadeStart = -.infinity; home.homing = nil
        let view = TimelineView(.animation) { _ in
            let snap = engine.tick(reduceMotion: false)
            let now = snap.timestampSec
            ZStack(alignment: .topLeading) {
                LiveDesignShots.wallpaper
                LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: 58, animated: true, bare: true)
                    .overlay { ResidentCursorMark(orbSize: 58) }
                    .keyframeAnimator(initialValue: 1.0, trigger: home.isHome) { o, s in o.scaleEffect(s) } keyframes: { _ in
                        SpringKeyframe(1.1, duration: 0.14, spring: .snappy)
                        SpringKeyframe(1.0, duration: 0.4, spring: .bouncy)
                    }
                    .frame(width: 58, height: 58).clipShape(Circle())
                    .position(orb)
                OverlayCanvasView(snapshot: snap,
                                  cursorOpacity: CursorRetirement.opacity(fadeStart: home.fadeStart, now: now, duration: home.fadeDuration),
                                  cursorScale: home.flightScale(now: now))
            }
            .frame(width: size.width, height: size.height)
        }
        // Away from where the other design captures open, and above them: the desktop is shared.
        let vf = MotionReel.stage.visibleFrame
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.hasShadow = false
        window.level = .screenSaver
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(1200))

        func leave(to p: CGPoint) {
            let now = LiveClock.monotonicSeconds()
            home.leave(now: now)
            _ = engine.cursorEngine.moveTo(p, preset: .balanced, nowSec: now)
        }
        func goHome() {
            let now = LiveClock.monotonicSeconds()
            home.flyHome(now: now, flight: engine.cursorEngine.moveTo(rest, preset: .balanced, nowSec: now))
        }
        let script: [(Double, () -> Void)] = [
            (0.6, { leave(to: CGPoint(x: 400, y: 200)) }),
            (1.5, { _ = engine.cursorEngine.moveTo(CGPoint(x: 470, y: 90), preset: .balanced) }),
            (4.6, { goHome() }),
            (5.6, { leave(to: CGPoint(x: 300, y: 230)) }),
            (6.6, { goHome() }),
            (6.75, { leave(to: CGPoint(x: 420, y: 150)) }),   // a new task while still flying home
            (8.0, { goHome() }),
            (10.0, {}),
        ]
        let screenH = NSScreen.screens[0].frame.height
        let f = window.frame
        try? FileManager.default.removeItem(at: url)
        let rec = Process()
        rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        rec.arguments = ["-x", "-v", "-V", "11", "-R", "\(Int(f.minX)),\(Int(screenH - f.maxY)),\(Int(f.width)),\(Int(f.height))", url.path]
        try rec.run()
        try await Task.sleep(for: .milliseconds(700))
        let start = Date()
        for (at, step) in script {
            let wait = at - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
            step()
        }
        rec.waitUntilExit()
        window.orderOut(nil)
        home.isHome = true
        let mp4 = dir.appendingPathComponent("orb.mp4")
        try ffmpeg(["-y", "-i", url.path, "-pix_fmt", "yuv420p", mp4.path])
        return [url, mp4]
    }

    // MARK: Encoding

    /// An mp4 and a vertical strip of chosen frames, via ffmpeg.
    static func encode(frames: URL, fps: Double, name: String, in dir: URL, strip: [Int]) throws -> [URL] {
        let mp4 = dir.appendingPathComponent("\(name).mp4")
        try ffmpeg(["-y", "-framerate", "\(Int(fps))", "-i", frames.appendingPathComponent("f%04d.png").path,
                    "-pix_fmt", "yuv420p", "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2", mp4.path])
        let png = dir.appendingPathComponent("\(name)_strip.png")
        let picks = strip.map { frames.appendingPathComponent(String(format: "f%04d.png", $0)).path }
        try ffmpeg(["-y"] + picks.flatMap { ["-i", $0] } + ["-filter_complex", "vstack=inputs=\(picks.count)", png.path])
        return [mp4, png]
    }

    static func ffmpeg(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-loglevel", "error"] + args
        try p.run()
        p.waitUntilExit()
    }
}

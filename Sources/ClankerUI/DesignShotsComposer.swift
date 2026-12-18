import AppKit
import ClankerCore
import SwiftUI

@MainActor
extension LiveDesignShots {
    public static func generateComposerShots(in dir: URL) async throws -> [URL] {
        var urls: [URL] = []
        try await shot(into: &urls, dir, "idle.png", size: CGSize(width: 420, height: 276), top: 76) { _ in }
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.taskLabel = "Solving puzzle"
            ctrl.voiceState = .listening
            ctrl.voiceLevel = 0.6
            ctrl.voiceBands = [0.2, 0.5, 0.9, 0.7, 0.4, 0.8, 0.3, 0.1]
            let url = dir.appendingPathComponent("light_working.png")
            try await capture(scene(ctrl, editing: true, top: 40, light: true), size: CGSize(width: 420, height: 200), to: url)
            urls.append(url)
        }
        try await shot(into: &urls, dir, "typing.png", size: CGSize(width: 414, height: 273), top: 76, editing: true) { c in
            c.promptText = "Rename the Q4 deck"
        }
        try await shot(into: &urls, dir, "working.png", size: CGSize(width: 420, height: 276), top: 76, editing: true) { c in
            c.isSessionRunning = true
            c.taskLabel = "Renaming the Q4 deck"
        }
        try await shot(into: &urls, dir, "docked.png", size: CGSize(width: 600, height: 395), top: 6) { c in
            c.isSessionRunning = true
            c.taskLabel = "Opening the export sheet"
        }
        // Flight: the composer at five points between the Dock tile and fully open.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let steps: [CGFloat] = [0.12, 0.35, 0.6, 0.85, 1.0]
            let row = HStack(spacing: 0) {
                ForEach(steps, id: \.self) { p in
                    let f = ComposerFlight()
                    let _ = { f.progress = p; f.velocity = p < 1 ? 4 * (1 - p) : 0 }()
                    ZStack(alignment: .top) {
                        wallpaper
                        ComposerDockView(controller: ctrl, flight: f).padding(.top, 40).frame(width: 360)
                    }
                    .frame(width: 360, height: 180)
                    .clipped()
                }
            }
            let url = dir.appendingPathComponent("flight.png")
            try await capture(row, size: CGSize(width: 1800, height: 180), to: url)
            urls.append(url)
        }
        // Flight path: the orb lifting out of its Dock tile, onion-skinned along its bent path, landing
        // at the top with the pill sliding out from under it. The tile is left empty behind it.
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.taskLabel = "Ready"
            let canvas = CGSize(width: 900, height: 560)
            let tile: CGFloat = 64
            let start = CGPoint(x: 690, y: canvas.height - 14 - tile / 2)
            let end = CGPoint(x: canvas.width / 2, y: 40 + ComposerPanelController.orbCenterFromTop)
            let control = DockGeometry.control(from: start, to: end, edge: .bottom)
            let s0 = tile * EmptyDockIconArt.orbFraction / ComposerPanelController.orbSize
            let ghosts: [CGFloat] = [0.08, 0.2, 0.34, 0.5, 0.64, 0.76, 0.86]
            let view = ZStack(alignment: .topLeading) {
                wallpaper
                // The Dock: a glass shelf of tiles, ours empty now that the orb is out.
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.white.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .frame(width: 5 * (tile + 10) + 14, height: tile + 16)
                    .offset(x: start.x - 4 * (tile + 10) - tile / 2 - 12, y: start.y - tile / 2 - 8)
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.28 + 0.08 * Double(i % 2)))
                        .frame(width: tile, height: tile)
                        .offset(x: start.x - CGFloat(4 - i) * (tile + 10) - tile / 2, y: start.y - tile / 2)
                }
                EmptyDockIconArt().scaleEffect(tile / 512).frame(width: tile, height: tile)
                    .offset(x: start.x - tile / 2, y: start.y - tile / 2)
                ForEach(ghosts, id: \.self) { p in
                    let u = 1 - p
                    let c = CGPoint(x: u * u * start.x + 2 * u * p * control.x + p * p * end.x,
                                    y: u * u * start.y + 2 * u * p * control.y + p * p * end.y)
                    let d = ComposerPanelController.orbSize * ComposerDockView.orbScale(progress: p, startScale: s0)
                    LuminousVoiceOrbView(voiceLevel: 0.1, isListening: false, phase: 0.8, size: d, animated: false, bare: true)
                        .liveGlass(Circle())
                        .frame(width: d, height: d)
                        .opacity(0.25 + 0.6 * Double(p))
                        .offset(x: c.x - d / 2, y: c.y - d / 2)
                }
                ComposerDockView(controller: ctrl, flight: ComposerFlight())
                    .padding(.top, 40).frame(width: 452)
                    .offset(x: canvas.width / 2 - 226)
            }
            .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
            .clipped()
            let url = dir.appendingPathComponent("flight_path.png")
            try await capture(view, size: canvas, to: url)
            urls.append(url)
        }
        return urls
    }
}

import ClankerCore
import ClankerUI
import SwiftUI

/// The app icon's artwork at 1024 px with clear corners, and the layers Icon Composer takes (Resources/AppIcon.icon).
@MainActor
extension Shots {
    static func icons(in dir: URL) async throws {
        let size = CGSize(width: 512, height: 512)
        func orb(_ side: CGFloat) -> some View {
            LuminousVoiceOrbView(voiceLevel: 0.3, isListening: false, phase: 0.8, size: side, animated: false, bare: true).frame(width: 512, height: 512)
        }
        func pointer(scale k: CGFloat, up: CGFloat = 0) -> some View {
            Canvas { ctx, size in
                let off = AgentCursorRenderer.bodyCentreOffset
                ctx.translateBy(x: size.width / 2 - off.width * k, y: size.height / 2 - up - off.height * k)
                ctx.scaleBy(x: k, y: k)
                AgentCursorRenderer.draw(in: &ctx, at: .zero, state: CursorState(positionCG: .zero, visible: true), time: 0.6)
            }
            .frame(width: 512, height: 512)
        }
        // Apple's icon grid keeps a 50 pt margin: the tile is 412 pt with continuous corners.
        let whole = ZStack {
            AppIconTile()
            orb(EmptyDockIconArt.orbDiameter)
                .shadow(color: Color(red: 0.02, green: 0.18, blue: 0.55).opacity(0.40), radius: 20, y: 14)
                .offset(y: -8)
            pointer(scale: EmptyDockIconArt.orbDiameter / 58 * 0.82, up: 8)
        }
        try await capture(whole.environment(\.colorScheme, .light), "app_icon", size, .light, clear: true, in: dir)
        try await capture(EmptyDockIconArt(), "app_icon_out", size, clear: true, in: dir)
        try await capture(EmptyDockIconArt(running: true), "app_icon_stop", size, clear: true, in: dir)
        try await capture(orb(500), "icon_layer_orb", size, clear: true, in: dir)
        try await capture(pointer(scale: 13), "icon_layer_pointer", size, clear: true, in: dir)
    }
}

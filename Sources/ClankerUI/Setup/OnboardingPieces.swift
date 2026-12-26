import AppKit
import ClankerCore
import SwiftUI

// MARK: - Pieces

struct Keycap: View {
    let label: String
    let lit: Bool

    private var symbol: String? { ["⌃": "control", "⌥": "option", "⇧": "shift", "⌘": "command"][label] }

    var body: some View {
        // The symbols sit in the middle of the key; as letters, ⌃ and ⌥ ride high and low.
        Group { if let symbol { Image(systemName: symbol) } else { Text(label) } }
            .font(.system(size: label.count > 1 ? 17 : 22, weight: .medium))
            .foregroundStyle(.white)
            .frame(minWidth: 64, minHeight: 64)
            .padding(.horizontal, label.count > 1 ? 18 : 0)
            .liveGlass(RoundedRectangle(cornerRadius: 16, style: .continuous),
                       tint: lit ? LiveVisualTokens.accent.opacity(0.55) : nil)
            .scaleEffect(lit ? 0.94 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: lit)
    }
}

/// A non-interactive composer capsule for the welcome hero.
struct WelcomeComposerMock: View {
    var body: some View {
        HStack(spacing: 12) {
            Text("Find the cheapest flight to Lisbon").foregroundStyle(.primary)
            Spacer()
            Image(systemName: "mic").font(.system(size: 16, weight: .light))
        }
        .font(.system(size: 15))
        .padding(.horizontal, 20)
        .frame(width: 360, height: 48)
        .liveGlass(Capsule())
    }
}

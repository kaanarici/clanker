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

/// Small, calm practice apps the model works on during onboarding.
struct PracticeFixture: View {
    @ObservedObject var controller: LiveCompanionController
    let task: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Weekly plan").font(.system(size: 13, weight: .semibold))
                Spacer()
                fixtureButton("Save Draft")
                fixtureButton("Export")
                fixtureButton("Share")
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 8) {
                    meeting("10:00", "Design review")
                    meeting("2 PM", "Launch sync")
                }
                .frame(width: 170)
                TextEditor(text: $controller.practiceDocumentText)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
            }
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        }
        .environment(\.colorScheme, .light)
    }

    private func fixtureButton(_ title: String) -> some View {
        Button(title) { controller.practiceLastButtonClicked = title }
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func meeting(_ time: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.quiet)
            Text(name).font(.system(size: 13, weight: .medium))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.blue.opacity(0.1)))
    }
}

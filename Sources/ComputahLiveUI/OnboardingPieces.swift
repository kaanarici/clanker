import AppKit
import ComputahLiveCore
import SwiftUI

// MARK: - Pieces

/// One permission: what it's for, and Allow, waiting, or a checkmark. If it's been asked for and
/// still isn't taking, it explains the stale-entry fix.
struct PermissionRow: View {
    let kind: PermissionKind
    let granted: Bool
    let asked: Date?
    let tick: Int
    let allow: () -> Void

    /// Asked a while ago and still not granted: likely switched on for an old copy of the app.
    private var looksStuck: Bool {
        guard !granted, kind != .microphone, let asked else { return false }
        return Date().timeIntervalSince(asked) > 12
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13.5, weight: .semibold))
                Text(looksStuck ? "Already on? Remove Computah Live with −, then add it again with +." : kind.why)
                    .font(.system(size: 12))
                    .foregroundStyle(looksStuck ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.green)
                    .accessibilityLabel("Allowed")
            } else if asked != nil && !looksStuck {
                Text("Waiting…").font(.system(size: 12.5)).foregroundStyle(.secondary)
                Button("Open", action: allow).controlSize(.small)
            } else {
                Button(kind.actionTitle, action: allow).controlSize(.regular)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(kind.title). \(kind.why). \(granted ? "Allowed" : "Not allowed yet")")
    }
}

struct Keycap: View {
    let label: String
    let lit: Bool

    var body: some View {
        Text(label)
            .font(.system(size: label.count > 1 ? 17 : 24, weight: .medium))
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
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .environment(\.colorScheme, .light)
    }

    private func fixtureButton(_ title: String) -> some View {
        Button(title) { controller.practiceLastButtonClicked = title }
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func meeting(_ time: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
            Text(name).font(.system(size: 13, weight: .medium))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.blue.opacity(0.1)))
    }
}

/// Solid, high-contrast pill that inverts with appearance (white on dark, black on light).
struct OnboardingPrimaryStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            .background(Capsule().fill(scheme == .dark ? Color.white : Color.black))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Quiet glass pill for secondary choices.
struct OnboardingSecondaryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .liveGlass(Capsule(), interactive: true)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

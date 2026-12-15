import AppKit
import ComputahLiveCore
import SwiftUI

// MARK: - Onboarding & Interactive Practice Studio Window

@MainActor
public final class PracticeStudioWindowController {
    private let controller: LiveCompanionController
    private var window: NSWindow?

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    public func show() {
        if let existing = window {
            AppDisplay.place(existing)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rect = CGRect(x: 160, y: 120, width: 960, height: 640)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Practice"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = NSColor(calibratedRed: 0.01, green: 0.05, blue: 0.12, alpha: 1.0)

        let root = PracticeStudioView(controller: controller)
        win.contentView = NSHostingView(rootView: root)
        AppDisplay.place(win)
        win.sharingType = .readOnly
        win.makeKeyAndOrderFront(nil)
        PracticeSurfaces.add(win.windowNumber)
        self.window = win
    }
}

public struct PracticeStudioView: View {
    @ObservedObject public var controller: LiveCompanionController
    public var embedComposerOverlay: Bool
    public var isStaticSnapshot: Bool

    public init(controller: LiveCompanionController, embedComposerOverlay: Bool = false, isStaticSnapshot: Bool = false) {
        self.controller = controller
        self.embedComposerOverlay = embedComposerOverlay
        self.isStaticSnapshot = isStaticSnapshot
    }

    static let backdrop = LinearGradient(
        colors: [
            Color(red: 0.01, green: 0.05, blue: 0.12),
            Color(red: 0.02, green: 0.10, blue: 0.24),
            Color(red: 0.04, green: 0.18, blue: 0.36)
        ],
        startPoint: .top,
        endPoint: .bottom
    )

    public var body: some View {
        VStack(spacing: 0) {
            header
            if embedComposerOverlay {
                ComposerDockView(controller: controller, initialEditing: true, isStaticSnapshot: isStaticSnapshot)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }
            GeometryReader { geo in
                ZStack(alignment: .top) {
                    practiceSurface(size: geo.size)
                        .onAppear {
                            controller.targetWindowBoundsCG = CGRect(origin: .zero, size: geo.size)
                            _ = controller.publishFreshFixtureObservation(signature: "studio-appear")
                        }
                        .onChange(of: geo.size) { _, newSize in
                            controller.targetWindowBoundsCG = CGRect(origin: .zero, size: newSize)
                            _ = controller.publishFreshFixtureObservation(signature: "studio-resize")
                        }
                    PracticeOverlay(frame: controller.frame) { snapshot in OverlayCanvasView(
                        snapshot: snapshot,
                        stageOriginCG: .zero,
                        showHUD: controller.preferences.showLatencyHUD,
                        telemetry: controller.telemetry,
                        epoch: controller.coordinator.stateEpoch,
                        steeringRevision: controller.coordinator.steeringRevision,
                        displayGeneration: controller.coordinator.displayGeneration
                    ) }
                    .allowsHitTesting(false)
                }
            }
            rehearsalStrip
        }
        .background(Self.backdrop)
        .environment(\.liveStaticRender, isStaticSnapshot)
        .preferredColorScheme(.dark)
    }

    // MARK: Header

    private var missingPermissions: [String] {
        var missing: [String] = []
        if !controller.permissions.screenRecordingGranted { missing.append("Screen Recording") }
        if !controller.permissions.accessibilityGranted { missing.append("Accessibility") }
        if !controller.permissions.microphoneGranted { missing.append("Microphone") }
        return missing
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text("Practice")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
            Text(missingPermissions.isEmpty
                 ? "Try a rehearsal below. Move your mouse or press Esc to take over."
                 : "\(missingPermissions.joined(separator: ", ")) is off. Rehearsals still run.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
        .padding(.bottom, 12)
    }

    // MARK: Practice surface (positions match PracticeFixtureTargets)

    private func rect(_ r: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: r.minX * size.width, y: r.minY * size.height, width: r.width * size.width, height: r.height * size.height)
    }

    private func practiceSurface(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Text("Q4 Launch Brief")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .position(x: size.width * 0.04 + 60, y: rect(PracticeFixtureTargets.saveDraftButton, in: size).midY)

            practiceButton("Save Draft", rect: rect(PracticeFixtureTargets.saveDraftButton, in: size))
            practiceButton("Export PDF", rect: rect(PracticeFixtureTargets.exportButton, in: size))
            practiceButton("Share & Send", tag: "Send Report", rect: rect(PracticeFixtureTargets.shareSendButton, in: size))

            calendarCard(time: "10:30", title: "Team Standup", rect: rect(PracticeFixtureTargets.calendarStandupCard, in: size))
            calendarCard(time: "14:00", title: "Design Critique", rect: rect(PracticeFixtureTargets.calendarCritiqueCard, in: size))

            let editor = rect(PracticeFixtureTargets.noteEditorArea, in: size)
            Text(controller.practiceDocumentText)
                .font(.system(size: 14))
                .lineSpacing(4)
                .foregroundStyle(.white.opacity(0.86))
                .padding(18)
                .frame(width: editor.width, height: editor.height, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.05)))
                .position(x: editor.midX, y: editor.midY)
        }
    }

    private func practiceButton(_ title: String, tag: String? = nil, rect frame: CGRect) -> some View {
        let key = tag ?? title
        let active = controller.practiceLastButtonClicked == key
        return Button { controller.practiceLastButtonClicked = key } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? LiveVisualTokens.stopFace : .white.opacity(0.9))
                .frame(width: frame.width, height: frame.height)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(active ? AnyShapeStyle(LiveVisualTokens.accent) : AnyShapeStyle(.white.opacity(0.08)))
                )
        }
        .buttonStyle(.plain)
        .position(x: frame.midX, y: frame.midY)
    }

    private func calendarCard(time: String, title: String, rect frame: CGRect) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(time)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.5))
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(12)
        .frame(width: frame.width, height: frame.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.05)))
        .position(x: frame.midX, y: frame.midY)
    }

    // MARK: Rehearsals

    private var rehearsalStrip: some View {
        LiveGlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                chip("Steer mid-stroke") { controller.runMidStrokeSteeringDemo() }
                chip("Edit in place") {
                    controller.mutatePracticeContentInPlace(note: "Quarterly review notes (edited while the agent watched):\n- Target shifted without the window moving")
                }
                chip("Review") { controller.runActionReviewDemo() }
                chip("Type") { controller.runInterruptibleTypingDemo() }
                chip("Take over") { controller.triggerPhysicalTakeover(reason: .escapeKey) }
                chip(controller.isCompactVoiceMode ? "Composer" : "Orb") { controller.isCompactVoiceMode.toggle() }
                chip("Clear") { controller.clearOverlay() }
            }
        }
        .padding(.vertical, 16)
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 13)
                .frame(height: 28)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .liveGlass(Capsule(), interactive: true)
    }
}

/// Redraws the practice overlay every frame without making the whole studio do so.
private struct PracticeOverlay<Content: View>: View {
    @ObservedObject var frame: OverlayFrame
    @ViewBuilder let content: (OverlayRenderSnapshot) -> Content
    var body: some View { content(frame.snapshot) }
}

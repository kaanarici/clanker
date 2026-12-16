import ComputahLiveCore
import ComputahLiveUI
import SwiftUI

extension QualificationRunner {
    /// Generates the full visual qualification gallery (4 high-DPI PNG scenes).
    static func generateVisualQualificationGallery(in outputDir: URL) throws -> [URL] {
        var outputs: [URL] = []
        func record<V: View>(_ view: V, _ name: String, _ width: CGFloat, _ height: CGFloat) throws {
            let url = outputDir.appendingPathComponent(name)
            // ImageRenderer has no window to resolve the preferred color scheme.
            outputs.append(try LiveSnapshotRenderer.renderPNG(view.environment(\.colorScheme, .dark),
                                                              size: CGSize(width: width, height: height), to: url))
        }
        let backdrop = LinearGradient(
            colors: [
                Color(red: 0.02, green: 0.10, blue: 0.12),
                Color(red: 0.06, green: 0.26, blue: 0.27),
                Color(red: 0.55, green: 0.76, blue: 0.68)
            ],
            startPoint: .top,
            endPoint: .bottom
        )

        // 1. Expanded Glass Composer + Focus Ring + Task Status Sub-Pill
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.isCompactVoiceMode = false
            ctrl.promptText = "Computah Live"
            ctrl.taskLabel = "Circling Export PDF"
            let scene = ZStack {
                backdrop
                ComposerDockView(controller: ctrl, initialEditing: true, isStaticSnapshot: true)
                    .padding(.top, 56)
            }
            try record(scene, "01_composer_expanded.png", 680, 280)
        }

        // 2. Collapsed Luminous Sky Orb + Compact Task & Stop Pill
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.isSessionRunning = true
            ctrl.isCompactVoiceMode = true
            ctrl.voiceState = .listening
            ctrl.voiceLevel = 0.48
            ctrl.taskLabel = "Steering to Save Draft"
            let scene = ZStack {
                backdrop
                ComposerDockView(controller: ctrl, initialEditing: false, isStaticSnapshot: true)
                    .padding(.top, 44)
            }
            try record(scene, "02_composer_compact_orb.png", 680, 260)
        }

        // 3. Full Practice Studio — Mid-Stroke Steering Proof (Export cancelled mid-stroke, Save Draft circled cleanly)
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.promptText = "Actually, the other one"
            // Use the fixture canvas below the composer, excluding the header and rehearsal controls.
            ctrl.targetWindowBoundsCG = CGRect(x: 0, y: 0, width: 960, height: 420)
            let obs1 = ctrl.publishFreshFixtureObservation(signature: "qual-steer-1")

            // Begin partial Export PDF circle (50% of stroke)
            let exportPts = Array(PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, padding: 0.015, segments: 28).prefix(13))
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "circle-export",
                    op: .begin,
                    kind: .circle,
                    sourceFrameID: obs1.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: exportPts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#3B82F6", strokeWidth: 4.2),
                        targetLabel: "Export PDF"
                    )
                )
            )
            // Advance render clock so Export circle is visibly half-drawn
            for step in 0..<18 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }

            // Now steer mid-stroke: "Actually, the other one" -> halts Export immediately, draws Save Draft
            let steer = ctrl.coordinator.steer(instruction: "Actually, the other one")
            ctrl.overlayEngine.cancelActiveInProgress(immediateRemove: false)
            ctrl.taskLabel = "Steered → Save Draft"
            ctrl.isSessionRunning = true
            let obs2 = ctrl.publishFreshFixtureObservation(signature: "qual-steer-2")
            let savePts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.saveDraftButton, padding: 0.016, segments: 32)
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 2,
                    commandID: "circle-save-draft",
                    op: .begin,
                    kind: .circle,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: savePts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#10B981", strokeWidth: 4.5),
                        targetLabel: "Save Draft"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 3,
                    commandID: "circle-save-draft",
                    op: .ready,
                    kind: .circle,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [],
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#10B981", strokeWidth: 4.5),
                        targetLabel: "Save Draft"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 4,
                    commandID: "label-save-draft",
                    op: .ready,
                    kind: .label,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: steer.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [CGPoint(x: PracticeFixtureTargets.saveDraftButton.midX, y: PracticeFixtureTargets.saveDraftButton.maxY + 0.06)],
                        normalizedCoordinates: true,
                        inkKind: .label,
                        labelText: "Save Draft"
                    )
                )
            )
            // Advance clock so Save Draft circle + label complete while cancelled Export stroke dissolves cleanly
            for step in 18..<62 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }
            let saveCenterCG = obs2.transform.normalizedToCGDesktop(
                CGPoint(x: PracticeFixtureTargets.saveDraftButton.maxX - 0.02, y: PracticeFixtureTargets.saveDraftButton.midY)
            )
            _ = ctrl.overlayEngine.cursorEngine.moveTo(saveCenterCG, preset: .fast, nowSec: 1.0)
            ctrl.overlayEngine.cursorEngine.emitClickRipple(at: saveCenterCG, nowSec: 1.0)
            ctrl.stepRenderClock(nowSec: 1.12)

            let studio = PracticeStudioView(controller: ctrl, embedComposerOverlay: true, isStaticSnapshot: true)
            try record(studio, "03_practice_steered_ink_and_cursor.png", 960, 740)
        }

        // 4. Action Review Card + Amber Circle over Share & Send
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.promptText = "Send report externally"
            ctrl.targetWindowBoundsCG = CGRect(x: 0, y: 0, width: 960, height: 270)
            let obs = ctrl.publishFreshFixtureObservation(signature: "qual-review")
            let sendPts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.shareSendButton, padding: 0.015, segments: 28)
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "circle-send",
                    op: .ready,
                    kind: .circle,
                    sourceFrameID: obs.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: sendPts,
                        normalizedCoordinates: true,
                        inkKind: .circle,
                        inkStyle: InkStyle(colorHex: "#F59E0B", strokeWidth: 4.2),
                        targetLabel: "Share & Send"
                    )
                )
            )
            ctrl.handleIncomingUpdate(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 2,
                    commandID: "confirm-send",
                    op: .ready,
                    kind: .click,
                    sourceFrameID: obs.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(
                        points: [CGPoint(x: PracticeFixtureTargets.shareSendButton.midX, y: PracticeFixtureTargets.shareSendButton.midY)],
                        normalizedCoordinates: true,
                        elementToken: "btn-share-send",
                        targetLabel: "Send Report",
                        requiresReview: true,
                        reviewSummary: "Click \"Share & Send\" to send Q4 Launch Brief.rtf externally?"
                    )
                )
            )
            for step in 0..<50 {
                ctrl.stepRenderClock(nowSec: Double(step) * 0.016)
            }
            ctrl.isSessionRunning = true
            let studio = PracticeStudioView(controller: ctrl, embedComposerOverlay: true, isStaticSnapshot: true)
            try record(studio, "04_action_review_gate.png", 960, 740)
        }

        return outputs
    }
}

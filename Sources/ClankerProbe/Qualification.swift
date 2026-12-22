import AppKit
import ClankerCore
import ClankerUI
import Foundation

// MARK: - Qualification Report Schema

struct QualificationReport: Codable {
    let timestampISO: String
    let macOSVersion: String
    let permissionsReadOnly: PermissionSnapshot
    let displaysDetected: Int
    let scenariosPassed: [String: Bool]
    let latencyMetricsMS: [String: Double]
    let visualSnapshots: [String]
    let limitations: [String]
}

// MARK: - Automated Headless Qualification Runner

@MainActor
enum QualificationRunner {
    // ImageRenderer substitutes a yellow rectangle with a red slash for AppKit views.
    // These synthetic scenes contain no large yellow surfaces. Sample only the composer area.
    private static func validSnapshot(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), let image = NSBitmapImageRep(data: data),
              image.pixelsWide >= 1_360, image.pixelsHigh >= 520 else { return false }
        for y in stride(from: 0, to: 500, by: 12) {
            var yellow = 0
            for x in stride(from: image.pixelsWide / 2 - 320, to: image.pixelsWide / 2 + 320, by: 12) {
                guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                if c.redComponent > 0.9 && c.greenComponent > 0.65 && c.blueComponent < 0.15 { yellow += 1 }
            }
            if yellow > 16 { return false }
        }
        return true
    }

    static func run(outputDirectory: URL) async throws -> QualificationReport {
        var passed: [String: Bool] = [:]
        var metrics: [String: Double] = [:]

        // 1. Mid-stroke steering cancellation latency & zero bleed-through across 50 iterations
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            var cancelTimesMS: [Double] = []
            var zeroBleed = true

            for iter in 0..<50 {
                let obs = ctrl.publishFreshFixtureObservation(signature: "bench-steer-\(iter)")
                let revBefore = ctrl.coordinator.steeringRevision
                let seqBase = UInt64(iter * 10 + 1)

                // Start Export circle
                let halfCircle = Array(PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, segments: 24).prefix(10))
                ctrl.handleIncomingUpdate(
                    CommandUpdate(
                        connectionNamespace: ctrl.coordinator.connectionNamespace,
                        sequenceID: seqBase,
                        commandID: "export-\(iter)",
                        op: .begin,
                        kind: .circle,
                        sourceFrameID: obs.frameID,
                        steeringRevision: revBefore,
                        displayGeneration: ctrl.coordinator.displayGeneration,
                        payload: CommandPayload(points: halfCircle, inkKind: .circle)
                    )
                )
                ctrl.stepRenderClock(nowSec: Double(iter) + 0.016)

                // Steer mid-stroke
                let steer = ctrl.coordinator.steer(instruction: "Actually, the other one")
                ctrl.overlayEngine.cancelActiveInProgress(immediateRemove: true)
                cancelTimesMS.append(steer.cancelLatencyMS)

                // Late delta from the old Export stroke arrives AFTER steering -> MUST be rejected!
                let lateOutcome = ctrl.coordinator.ingest(
                    CommandUpdate(
                        connectionNamespace: ctrl.coordinator.connectionNamespace,
                        sequenceID: seqBase + 1,
                        commandID: "export-\(iter)",
                        op: .delta,
                        kind: .circle,
                        sourceFrameID: obs.frameID,
                        steeringRevision: revBefore,
                        displayGeneration: ctrl.coordinator.displayGeneration,
                        payload: CommandPayload(points: [CGPoint(x: 0.72, y: 0.12)], inkKind: .circle)
                    ),
                    liveObservation: obs
                )
                if case .rejected(_, .staleSteeringRevision) = lateOutcome {
                    // Expected
                } else {
                    zeroBleed = false
                }
            }

            metrics["steering_cancel_p50_ms"] = LiveTelemetrySnapshot.percentile(cancelTimesMS, p: 0.50)
            metrics["steering_cancel_p95_ms"] = LiveTelemetrySnapshot.percentile(cancelTimesMS, p: 0.95)
            metrics["steering_cancel_max_ms"] = cancelTimesMS.max() ?? 0
            passed["mid_stroke_steering_zero_stale_bleed"] = zeroBleed && (metrics["steering_cancel_p95_ms"] ?? 99) < 2.0
        }

        // 2. Mixed-display coordinate mapping (Retina + negative left display + rotated portrait display)
        do {
            let leftPortraitTransform = CoordinateTransform(
                displayGeneration: 1,
                displayID: 2,
                primaryDisplayHeight: 1964,
                targetBoundsCG: CGRect(x: -1440, y: 120, width: 1200, height: 1800),
                normalizedCrop: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                imagePixelSize: CGSize(width: 2400, height: 3600),
                backingScaleFactor: 2.0
            )
            let cgPt = leftPortraitTransform.normalizedToCGDesktop(CGPoint(x: 0.5, y: 0.5))
            let akPt = leftPortraitTransform.cgDesktopToAppKitDesktop(cgPt)
            let roundTrip = leftPortraitTransform.appKitDesktopToCGDesktop(akPt)
            let expectedCG = CGPoint(x: -1440 + 600, y: 120 + 900)
            let ok = abs(cgPt.x - expectedCG.x) < 0.001
                && abs(cgPt.y - expectedCG.y) < 0.001
                && abs(roundTrip.x - cgPt.x) < 0.001
                && abs(roundTrip.y - cgPt.y) < 0.001
            passed["multi_display_negative_origin_portrait_transform"] = ok
        }

        // 3. In-place content mutation without moving window -> action MUST be rejected
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            let obsBefore = ctrl.publishFreshFixtureObservation(signature: "textedit-v1")
            ctrl.mutatePracticeContentInPlace(note: "Changed underneath pointer without moving window!")
            let obsAfter = ctrl.coordinator.latestObservation!

            let outcome = ctrl.coordinator.ingest(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "stale-click",
                    op: .ready,
                    kind: .click,
                    sourceFrameID: obsBefore.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration,
                    payload: CommandPayload(points: [CGPoint(x: 0.7, y: 0.1)], targetLabel: "Export PDF")
                ),
                liveObservation: obsAfter
            )
            if case .rejected(_, .targetMovedOrContentChanged) = outcome {
                passed["in_place_mutation_rejected"] = true
            } else {
                passed["in_place_mutation_rejected"] = false
            }
        }

        // 4. Interruptible typing + post-dispatch disconnect + duplicate completion rejection
        do {
            let ctrl = LiveCompanionController(deltaIntervalMS: 0)
            ctrl.fixtureDriver.perCharDelayMS = 40
            ctrl.fixtureDriver.resetDocument("")
            let obs = ctrl.publishFreshFixtureObservation(signature: "typing-doc")
            let proposal = ValidatedActionProposal(
                commandID: "type-1",
                toolCallID: "tool-type-1",
                kind: .text,
                sourceObservation: obs,
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                payload: CommandPayload(text: "Hello from Clanker companion — should halt mid-stream!"),
                targetPointCG: nil,
                approvedByReview: nil
            )
            let task = Task {
                await ctrl.fixtureDriver.execute(proposal: proposal, liveObservation: obs, coordinator: ctrl.coordinator)
            }
            // Interrupt once typing has really started: a busy machine can take longer than any fixed wait.
            for _ in 0..<600 where ctrl.fixtureDriver.documentText.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            ctrl.triggerPhysicalTakeover(reason: .physicalKeystroke)
            let receipt = await task.value

            let haltedMidStream = !receipt.ok
                && receipt.refusalCode == "interrupted_while_typing"
                && (receipt.typedTextCommitted?.count ?? 0) > 0
                && (receipt.typedTextCommitted?.count ?? 999) < (proposal.payload.text?.count ?? 0)

            // Post-dispatch disconnect & reconnect replay guard
            let obs2 = ctrl.publishFreshFixtureObservation(signature: "disconnect-test")
            ctrl.fixtureDriver.simulateDisconnectAfterNextDispatch = true
            let clickProposal = ValidatedActionProposal(
                commandID: "click-orphan",
                toolCallID: "tool-click-orphan",
                kind: .click,
                sourceObservation: obs2,
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
                payload: CommandPayload(targetLabel: "Save Draft"),
                targetPointCG: CGPoint(x: 400, y: 80),
                approvedByReview: nil
            )
            let dropReceipt = await ctrl.fixtureDriver.execute(proposal: clickProposal, liveObservation: obs2, coordinator: ctrl.coordinator)
            let replayBlocked = ctrl.coordinator.ingest(
                CommandUpdate(
                    connectionNamespace: ctrl.coordinator.connectionNamespace,
                    sequenceID: 1,
                    commandID: "click-orphan",
                    op: .ready,
                    kind: .click,
                    sourceFrameID: obs2.frameID,
                    steeringRevision: ctrl.coordinator.steeringRevision,
                    displayGeneration: ctrl.coordinator.displayGeneration
                ),
                liveObservation: obs2
            )
            let noReplay: Bool
            if case .rejected(_, .unacknowledgedReconnectReplayBlocked) = replayBlocked {
                noReplay = dropReceipt.refusalCode == "disconnected_after_dispatch"
            } else {
                noReplay = false
            }

            passed["interruptible_typing_halts_cleanly"] = haltedMidStream
            passed["post_dispatch_disconnect_blocks_replay"] = noReplay
        }

        // 5. Render loop frame time benchmark (240 frames @ simulated 120Hz with active strokes & cursor)
        do {
            let engine = OverlayStageEngine()
            let rect = CGRect(x: 200, y: 120, width: 220, height: 70)
            let pts = InkPenPhysics.ellipseControlPoints(in: rect, segments: 48)
            engine.upsertStroke(id: "bench-stroke", kind: .circle, pointsCG: pts, style: InkStyle(), isFinalized: true)
            engine.upsertLabel(id: "bench-label", anchorCG: CGPoint(x: 310, y: 210), text: "Export PDF")
            _ = engine.cursorEngine.moveTo(CGPoint(x: 680, y: 420), preset: .balanced, nowSec: 0)

            var frameTimesMS: [Double] = []
            for f in 0..<240 {
                let t0 = LiveClock.monotonicNanoseconds()
                _ = engine.tick(nowSec: Double(f) * (1.0 / 120.0))
                frameTimesMS.append(LiveClock.elapsedMilliseconds(since: t0))
            }
            metrics["overlay_tick_p50_ms"] = LiveTelemetrySnapshot.percentile(frameTimesMS, p: 0.50)
            metrics["overlay_tick_p95_ms"] = LiveTelemetrySnapshot.percentile(frameTimesMS, p: 0.95)
            passed["render_engine_120hz_budget"] = (metrics["overlay_tick_p95_ms"] ?? 99) < 1.0
        }

        // 6. Audio VAD & independent bounded stream benchmark
        do {
            let audio = AudioVoicePipeline(audioWindowSeconds: 4.0)
            // Voiced speech (180 Hz fundamental + harmonics) with continuous phase across 20 ms chunks.
            // An 80 ms transient must stay quiet; continuing the same signal must start a turn.
            let silent = [Float](repeating: 0.001, count: 480)
            func speechChunk(_ index: Int) -> [Float] {
                var samples = [Float](repeating: 0, count: 480)
                for i in 0..<480 {
                    let t = Float(index * 480 + i) / 24_000.0
                    samples[i] = 0.14 * sin(2.0 * Float.pi * 180.0 * t)
                        + 0.11 * sin(2.0 * Float.pi * 360.0 * t)
                        + 0.08 * sin(2.0 * Float.pi * 540.0 * t)
                        + 0.05 * sin(2.0 * Float.pi * 900.0 * t)
                }
                return samples
            }
            for _ in 0..<4 { _ = audio.ingestFloatSamples(silent) }
            let wasSilent = !audio.meter.isSpeaking
            for k in 0..<4 { _ = audio.ingestFloatSamples(speechChunk(k)) }
            let rejectedTransient = !audio.meter.isSpeaking
            for k in 4..<8 { _ = audio.ingestFloatSamples(speechChunk(k)) }
            let detectedSpeech = audio.meter.isSpeaking
            // 210 chunks of 20 ms in a four-second queue must retire exactly ten chunks.
            for _ in 12..<210 { _ = audio.ingestFloatSamples(silent) }
            passed["audio_vad_and_bounded_queue"] = wasSilent && rejectedTransient && detectedSpeech
                && !audio.meter.isSpeaking && audio.queue.count() == 200 && audio.queue.droppedChunks == 10
        }

        // 7. Visual qualification gallery (renders real native @2x PNG frames via SwiftUI/AppKit)
        let snapshots = try generateVisualQualificationGallery(in: outputDirectory)
        passed["visual_snapshots_generated"] = snapshots.count == 4 && snapshots.allSatisfy(validSnapshot)

        let perms = PermissionSnapshot.currentReadOnly()
        let limitations = [
            "This run used synthetic audio, fixture observations and a simulated driver. It did not exercise a live provider, microphone, screen capture or desktop input.",
            "Overlay ticks measure state updates only. The four images check offscreen rendering. Neither measures display presentation latency."
        ]

        let report = QualificationReport(
            timestampISO: ISO8601DateFormatter().string(from: Date()),
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            permissionsReadOnly: perms,
            displaysDetected: NSScreen.screens.count,
            scenariosPassed: passed,
            latencyMetricsMS: metrics,
            visualSnapshots: snapshots.map(\.path),
            limitations: limitations
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportData = try encoder.encode(report)
        let reportURL = outputDirectory.appendingPathComponent("qualification_report.json")
        try reportData.write(to: reportURL, options: .atomic)
        return report
    }
}

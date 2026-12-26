import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class ClankerTests: XCTestCase {
    private func makeObservation(
        frameID: UInt64 = 1,
        epoch: UInt64 = 0,
        displayGeneration: UInt64 = 0,
        windowBounds: CGRect = CGRect(x: 100, y: 100, width: 960, height: 600),
        contentID: UInt64 = 0xCAFE_BABE,
        elementToken: String? = "btn-export"
    ) -> Observation {
        let transform = CoordinateTransform(
            displayGeneration: displayGeneration,
            displayID: 1,
            primaryDisplayHeight: 1080,
            targetBoundsCG: windowBounds,
            imagePixelSize: CGSize(width: 1920, height: 1200),
            backingScaleFactor: 2.0
        )
        return Observation(
            frameID: frameID,
            epoch: epoch,
            displayGeneration: displayGeneration,
            windowID: 42,
            windowTitle: "TextEdit",
            windowBoundsCG: windowBounds,
            transform: transform,
            leaseID: "lease-1",
            leaseGeneration: 1,
            snapshotID: "snap-\(frameID)",
            contentID: contentID,
            elementToken: elementToken
        )
    }

    func testMidStrokeSteeringHaltsFirstCircleAndRejectsLateDeltas() {
        let coord = LiveSessionCoordinator()
        let stage = OverlayStageEngine()
        let obs1 = makeObservation(frameID: 1, epoch: 0, displayGeneration: 0)
        coord.registerObservation(obs1)

        // Begin circling Export PDF
        let pts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, segments: 24)
        let beginOutcome = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 1,
                commandID: "circle-export",
                op: .begin,
                kind: .circle,
                sourceFrameID: 1,
                steeringRevision: 0,
                displayGeneration: 0,
                payload: CommandPayload(points: Array(pts.prefix(10)), inkKind: .circle)
            ),
            liveObservation: obs1
        )
        guard case .previewUpdated(let preview) = beginOutcome else {
            return XCTFail("Expected previewUpdated, got \(beginOutcome)")
        }
        let cgPts = preview.payload.points.map { obs1.transform.normalizedToCGDesktop($0) }
        stage.upsertStroke(id: preview.commandID, kind: .circle, pointsCG: cgPts, style: preview.inkStyle, isFinalized: false)
        let midSnap = stage.tick(nowSec: 0.05)
        XCTAssertEqual(midSnap.strokes.count, 1)
        let revealedBeforeCancel = midSnap.strokes[0].revealedCount

        // User steers halfway through: "actually, the other one"
        XCTAssertEqual(Array(coord.activePreviews.keys), ["circle-export"])
        XCTAssertEqual(coord.steer(), 1)
        stage.cancelActiveInProgress(immediateRemove: false)
        XCTAssertTrue(coord.activePreviews.isEmpty)

        // Verify cancelled stroke NEVER reveals even one extra sample
        let afterCancelSnap = stage.tick(nowSec: 0.066)
        if let cancelledStroke = afterCancelSnap.strokes.first(where: { $0.id == "circle-export" }) {
            XCTAssertTrue(cancelledStroke.isCancelled)
            XCTAssertLessThanOrEqual(cancelledStroke.samples.count, revealedBeforeCancel)
        }

        // Late delta from the old Export circle arrives after steering -> rejected
        let lateDelta = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 2,
                commandID: "circle-export",
                op: .delta,
                kind: .circle,
                sourceFrameID: 1,
                steeringRevision: 0,
                displayGeneration: 0,
                payload: CommandPayload(points: Array(pts.suffix(10)), inkKind: .circle)
            ),
            liveObservation: obs1
        )
        XCTAssertEqual(lateDelta, .rejected(commandID: "circle-export", reason: .staleSteeringRevision))

        // Fresh stroke at steeringRevision 1 succeeds cleanly
        let savePts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.saveDraftButton, segments: 24)
        let freshReady = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 3,
                commandID: "circle-save",
                op: .ready,
                kind: .circle,
                sourceFrameID: 1,
                steeringRevision: 1,
                displayGeneration: 0,
                payload: CommandPayload(points: savePts, inkKind: .circle)
            ),
            liveObservation: obs1
        )
        if case .annotationCommitted(let committed) = freshReady {
            XCTAssertEqual(committed.commandID, "circle-save")
        } else {
            XCTFail("Expected annotationCommitted, got \(freshReady)")
        }
    }

    func testMultiDisplayNegativeLeftAndPortraitCoordinateTransforms() {
        // Simulates a rotated portrait display positioned to the LEFT of a 1964pt-tall Retina main screen
        let transform = CoordinateTransform(
            displayGeneration: 3,
            displayID: 99,
            primaryDisplayHeight: 1964,
            targetBoundsCG: CGRect(x: -1440, y: 80, width: 1200, height: 2200),
            normalizedCrop: CGRect(x: 0.0, y: 0.25, width: 1.0, height: 0.5),
            imagePixelSize: CGSize(width: 2400, height: 4400),
            backingScaleFactor: 2.0
        )

        // Normalized (0.5, 0.5) within vertical crop [0.25, 0.75] maps to center of target rect
        let cg = transform.normalizedToCGDesktop(CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(cg.x, -840, accuracy: 0.001)
        XCTAssertEqual(cg.y, 1180, accuracy: 0.001)

        // Single vertical-axis flip to AppKit desktop space (y-up from primary bottom-left)
        let appKit = transform.cgDesktopToAppKitDesktop(cg)
        XCTAssertEqual(appKit.x, -840, accuracy: 0.001)
        XCTAssertEqual(appKit.y, 1964 - 1180, accuracy: 0.001)

        // Exact round-trip back to CG
        let roundTrip = transform.appKitDesktopToCGDesktop(appKit)
        XCTAssertEqual(roundTrip.x, cg.x, accuracy: 0.001)
        XCTAssertEqual(roundTrip.y, cg.y, accuracy: 0.001)
    }

    func testDisplayReconfigurationInvalidatesInFlightCommands() {
        let coord = LiveSessionCoordinator()
        let obs = makeObservation(frameID: 1, epoch: 0, displayGeneration: 0)
        coord.registerObservation(obs)

        coord.registerDisplayReconfiguration()
        XCTAssertEqual(coord.displayGeneration, 1)
        XCTAssertEqual(coord.stateEpoch, 1)

        let outcome = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 1,
                commandID: "old-display-click",
                op: .ready,
                kind: .click,
                sourceFrameID: 1,
                steeringRevision: coord.steeringRevision,
                displayGeneration: 0
            ),
            liveObservation: obs
        )
        XCTAssertEqual(outcome, .rejected(commandID: "old-display-click", reason: .staleDisplayGeneration))
    }

    func testInPlaceContentMutationWithoutWindowMoveRejectsAction() {
        let coord = LiveSessionCoordinator()
        let before = makeObservation(frameID: 1, contentID: 0x1111)
        let after = makeObservation(frameID: 2, contentID: 0x2222) // Exact same windowBounds!
        coord.registerObservation(before)
        coord.registerObservation(after)

        let outcome = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 1,
                commandID: "click-stale-crop",
                op: .ready,
                kind: .click,
                sourceFrameID: 1,
                steeringRevision: 0,
                displayGeneration: 0,
                payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)], targetLabel: "Export PDF")
            ),
            liveObservation: after
        )
        XCTAssertEqual(outcome, .rejected(commandID: "click-stale-crop", reason: .targetMovedOrContentChanged))
    }

    func testActionReviewBlocksExternalActionAndRechecksLiveTargetOnApprove() {
        let coord = LiveSessionCoordinator()
        let obs1 = makeObservation(frameID: 1, contentID: 0xAAAA)
        coord.registerObservation(obs1)

        let outcome = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 1,
                commandID: "send-email",
                op: .ready,
                kind: .click,
                sourceFrameID: 1,
                steeringRevision: 0,
                displayGeneration: 0,
                payload: CommandPayload(
                    points: [CGPoint(x: 0.85, y: 0.1)],
                    targetLabel: "Send Email",
                    requiresReview: true,
                    reviewSummary: "Send message to external recipient?"
                )
            ),
            liveObservation: obs1
        )
        guard case .reviewRequired(let review) = outcome else {
            return XCTFail("Expected reviewRequired, got \(outcome)")
        }
        XCTAssertEqual(review.commandID, "send-email")
        XCTAssertNotNil(coord.pendingReview)

        // If target mutates while review card is open, approving MUST fail safely!
        let mutated = makeObservation(frameID: 2, contentID: 0xBBBB)
        let approveMutated = coord.resolvePendingReview(decision: .approved, liveObservation: mutated)
        XCTAssertEqual(approveMutated, .failure(.targetMovedOrContentChanged))
    }

    func testInterruptibleTypingAndPostDisconnectNoReplayAndDuplicateRejection() async {
        let coord = LiveSessionCoordinator()
        let driver = FixtureComputahDriver()
        driver.perCharDelayMS = 10
        driver.resetDocument("")

        let obs = makeObservation(frameID: 1, epoch: 0)
        coord.registerObservation(obs)

        let proposal = ValidatedActionProposal(
            commandID: "type-cmd",
            toolCallID: "tool-type-1",
            kind: .text,
            sourceObservation: obs,
            payload: CommandPayload(text: "This long draft sentence should stop partway through."),
            targetPointCG: nil,
            approvedByReview: nil
        )

        let typingTask = Task {
            await driver.execute(proposal: proposal, liveObservation: obs, coordinator: coord)
        }
        _ = await waitUntil(3) { !driver.documentText.isEmpty }  // typing has started
        coord.physicalTakeover(reason: .escapeKey)
        let receipt = await typingTask.value

        XCTAssertFalse(receipt.ok)
        XCTAssertEqual(receipt.refusalCode, "interrupted_while_typing")
        XCTAssertGreaterThan(receipt.typedTextCommitted?.count ?? 0, 0)
        XCTAssertLessThan(receipt.typedTextCommitted?.count ?? 999, proposal.payload.text!.count)

        // Simulate disconnect right after dispatching a click
        let obs2 = makeObservation(frameID: 2, epoch: coord.stateEpoch)
        coord.registerObservation(obs2)
        driver.simulateDisconnectAfterNextDispatch = true
        let clickProposal = ValidatedActionProposal(
            commandID: "orphan-click",
            toolCallID: "tool-orphan-1",
            kind: .click,
            sourceObservation: obs2,
            payload: CommandPayload(targetLabel: "Save Draft"),
            targetPointCG: CGPoint(x: 400, y: 120),
            approvedByReview: nil
        )
        let disconnectReceipt = await driver.execute(proposal: clickProposal, liveObservation: obs2, coordinator: coord)
        XCTAssertEqual(disconnectReceipt.refusalCode, "disconnected_after_dispatch")

        // Attempting to replay orphan-click on the new connection namespace is permanently blocked
        let replay = coord.ingest(
            CommandUpdate(
                connectionNamespace: coord.connectionNamespace,
                sequenceID: 1,
                commandID: "orphan-click",
                op: .ready,
                kind: .click,
                sourceFrameID: 2,
                steeringRevision: coord.steeringRevision,
                displayGeneration: coord.displayGeneration
            ),
            liveObservation: obs2
        )
        XCTAssertEqual(replay, .rejected(commandID: "orphan-click", reason: .unacknowledgedReconnectReplayBlocked))

        // Duplicate tool_call_id at the driver layer is also refused
        let dupReceipt = await driver.execute(proposal: clickProposal, liveObservation: obs2, coordinator: coord)
        XCTAssertEqual(dupReceipt.refusalCode, "duplicate_tool_call")
    }

    func testReconnectStartsFreshNamespaceAndRejectsOldConnectionEvents() {
        let coord = LiveSessionCoordinator()
        let obs = makeObservation(frameID: 1, epoch: 0)
        coord.registerObservation(obs)

        let oldNS = coord.connectionNamespace
        let newNS = coord.beginNewConnectionNamespace()
        XCTAssertEqual(newNS, oldNS + 1)

        let oldEvent = coord.ingest(
            CommandUpdate(
                connectionNamespace: oldNS,
                sequenceID: 1,
                commandID: "from-old-ws",
                op: .ready,
                kind: .circle,
                sourceFrameID: 1,
                steeringRevision: 0,
                displayGeneration: 0
            ),
            liveObservation: obs
        )
        XCTAssertEqual(oldEvent, .rejected(commandID: "from-old-ws", reason: .staleConnectionNamespace))
    }

    func testCursorLogarithmicTimingAndReduceMotion() {
        let dBalanced600 = CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .balanced)
        let dDeliberate600 = CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .deliberate)
        XCTAssertGreaterThan(dDeliberate600, dBalanced600)

        let dFast = CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .fast)
        XCTAssertEqual(dFast, 0.0)

        let dExplicit = CursorMotionEngine.computeMoveDuration(distancePoints: 300, preset: .balanced, explicitSpeedPtsPerSec: 600)
        XCTAssertEqual(dExplicit, 0.5, accuracy: 0.001)

        let dReduce = CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .deliberate, reduceMotion: true)
        XCTAssertEqual(dReduce, 0.0)
    }

    func testInkResamplingAndLiftOffTapering() {
        // Verify normalized [0, 1] fixture circle generation produces full polygon (not collapsed to 1 point)
        let normPts = PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, segments: 28)
        XCTAssertGreaterThanOrEqual(normPts.count, 28)

        let pts = InkPenPhysics.ellipseControlPoints(in: CGRect(x: 100, y: 100, width: 180, height: 60), segments: 32)
        let resampled = InkPenPhysics.resampleByDistance(pts, step: 4.0)
        XCTAssertGreaterThan(resampled.count, 50)
        let smoothed = InkPenPhysics.smoothPoints(resampled, smoothing: 0.4)
        let samples = InkPenPhysics.buildRibbonSamples(from: smoothed, baseWidth: 4.0, baseOpacity: 0.95, liftOff: true)
        XCTAssertEqual(samples.count, smoothed.count)
        // Lift-off taper must make the tail narrower than the mid-stroke
        let midWidth = samples[samples.count / 2].width
        let tailWidth = samples.last!.width
        XCTAssertLessThan(tailWidth, midWidth)
    }

    func testTheNewestFrameReplacesTheLastAndAudioVADDetectsSpeech() {
        let screen = ScreenCapturePipeline()
        for i in 1...5 {
            let frame = screen.publishFixtureFrame(width: 640, height: 360, jpegData: Data([UInt8(i)]))
            XCTAssertEqual(screen.latestFrame?.frameID, frame.frameID)
            XCTAssertEqual(screen.latestFrame?.jpegData, Data([UInt8(i)]))
        }

        // Independent audio stream + speech detection
        let audio = AudioVoicePipeline()
        let quiet = [Float](repeating: 0.001, count: 480)
        var speech = [Float](repeating: 0, count: 480)
        for i in 0..<480 {
            speech[i] = 0.25 * sin(2.0 * Float.pi * 520.0 * Float(i) / 24_000.0)
        }
        for _ in 0..<3 { _ = audio.ingestFloatSamples(quiet) }
        XCTAssertFalse(audio.meter.isSpeaking)
        // A brief 40 ms transient (e.g. a keyboard click) must not trigger speech onset.
        for _ in 0..<2 { _ = audio.ingestFloatSamples(speech) }
        XCTAssertFalse(audio.meter.isSpeaking)
        _ = audio.ingestFloatSamples(quiet)
        // Sustained speech (>= 140 ms) reliably triggers speech onset.
        for _ in 0..<8 { _ = audio.ingestFloatSamples(speech) }
        XCTAssertTrue(audio.meter.isSpeaking)
    }

    func testModelAdaptersEnforceNetworkOptInAndBuildTerraFastAndSolPayloads() throws {
        // Verify gpt-realtime actor path is gone and no speech output is advertised
        XCTAssertFalse(ModelProviderKind.allCases.map(\.rawValue).contains("openAIRealtime"))

        // Default preferredTerraFast has allowNetworkTransmission == false (zero unapproved network/spend!)
        let terra = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, runtimeAPIKey: "test-key")
        XCTAssertThrowsError(try terra.validateConnectionPreconditions()) { err in
            XCTAssertEqual(err as? ModelAdapterError, .networkTransmissionDisabled)
        }

        // Missing API key guard even if network opt-in is enabled
        var netEnabled = ModelConfiguration.preferredTerraFast
        netEnabled.allowNetworkTransmission = true
        let noKeyAdapter = OpenAIResponsesWebSocketAdapter(configuration: netEnabled, runtimeAPIKey: nil)
        XCTAssertThrowsError(try noKeyAdapter.validateConnectionPreconditions()) { err in
            XCTAssertEqual(err as? ModelAdapterError, .missingRuntimeAPIKey)
        }

        // Warmup payload: generate: false, stable prefix, the 12 tools, no stream/background
        let warmup = terra.buildWarmupPayload()
        XCTAssertEqual(warmup["type"] as? String, "response.create")
        XCTAssertEqual(warmup["generate"] as? Bool, false)
        XCTAssertEqual(warmup["stream_id"] as? String, "main")
        XCTAssertEqual(warmup["model"] as? String, "gpt-6.1-terra")
        XCTAssertEqual(warmup["store"] as? Bool, false)
        XCTAssertEqual(warmup["service_tier"] as? String, "fast")
        XCTAssertEqual((warmup["reasoning"] as? [String: String])?["effort"], "none", "sent explicitly; omitting it means medium")
        XCTAssertEqual(warmup["prompt_cache_key"] as? String, "computah-live-terra-v1")
        XCTAssertNil(warmup["stream"])
        XCTAssertNil(warmup["background"])

        let tools = try XCTUnwrap(warmup["tools"] as? [[String: Any]])
        let toolNames = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(toolNames, ["act", "move", "click", "drag", "scroll", "type", "key", "ink", "clear", "confirm", "cancel_confirm", "look", "wait", "open", "show_widget", "spawn_helper", "stop_helper", "steer_helper"])
        XCTAssertEqual(warmup["parallel_tool_calls"] as? Bool, true)
        // No tool takes a frame id: the app grounds every call on the screenshot Terra was shown.
        XCTAssertFalse(String(data: try JSONSerialization.data(withJSONObject: tools), encoding: .utf8)!.contains("frame"))
        let instructionLines = (warmup["instructions"] as? String ?? "").split(separator: "\n")
        XCTAssertLessThan(instructionLines.count, 25)

        // Turn create payload keeps byte-identical prompt prefix (instructions + tools + prompt_cache_key)
        let obs = makeObservation(frameID: 7)
        let syntheticImg = try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 160, height: 100))
        let frameJPEG = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: syntheticImg))
        let frame = CapturedFrame(
            frameID: 7,
            width: 160,
            height: 100,
            jpegData: frameJPEG
        )
        let turn1 = terra.buildTurnPayload(
            input: [OpenAIResponsesWebSocketAdapter.buildUserMessageItem(instruction: "Circle export", observation: obs, frame: frame, deicticCrop: nil)],
            previousResponseID: "resp_warmup"
        )
        XCTAssertEqual(turn1["previous_response_id"] as? String, "resp_warmup")
        XCTAssertEqual(turn1["instructions"] as? String, warmup["instructions"] as? String)
        XCTAssertEqual(turn1["prompt_cache_key"] as? String, warmup["prompt_cache_key"] as? String)
        let warmupToolsJSON = try JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys])
        let turn1ToolsJSON = try JSONSerialization.data(withJSONObject: try XCTUnwrap(turn1["tools"]), options: [.sortedKeys])
        XCTAssertEqual(warmupToolsJSON, turn1ToolsJSON)

        // Initial task-start frame image is attached as input_image
        let inputItems = try XCTUnwrap(turn1["input"] as? [[String: Any]])
        let contentParts = try XCTUnwrap(inputItems.first?["content"] as? [[String: Any]])
        XCTAssertTrue(contentParts.contains { ($0["type"] as? String) == "input_image" })

        // Post-action screenshot in function_call_output
        let fnOut = OpenAIResponsesWebSocketAdapter.buildFunctionCallOutputItem(
            callID: "call_click_1", outputJSON: "{\"ok\":true}", postActionFrame: frame
        )
        XCTAssertEqual(fnOut["type"] as? String, "function_call_output")
        XCTAssertEqual(fnOut["call_id"] as? String, "call_click_1")
        let fnOutParts = try XCTUnwrap(fnOut["output"] as? [[String: Any]])
        XCTAssertTrue(fnOutParts.contains { ($0["type"] as? String) == "input_image" })

        // Steer payload contains ONLY type, previous_response_id, and input (never stream_id)
        let steerPayload = OpenAIResponsesWebSocketAdapter.buildSteerPayload(
            previousResponseID: "resp_turn_1",
            input: [OpenAIResponsesWebSocketAdapter.buildUserMessageItem(instruction: "Actually, the other one", observation: obs, frame: frame, deicticCrop: nil)]
        )
        XCTAssertEqual(Set(steerPayload.keys), Set(["type", "previous_response_id", "input"]))
        XCTAssertEqual(steerPayload["type"] as? String, "response.steer")
        XCTAssertEqual(steerPayload["previous_response_id"] as? String, "resp_turn_1")
        XCTAssertNil(steerPayload["stream_id"])
    }

    func testStreamingToolCallArgumentsMapToBeginDeltaReadyAndFeedCoordinator() throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let coord = LiveSessionCoordinator()
        let obs = makeObservation(frameID: 11)
        coord.registerObservation(obs)

        final class UpdateCollector: @unchecked Sendable {
            private let lock = NSLock()
            var items: [CommandUpdate] = []
            func append(_ u: CommandUpdate) { lock.lock(); items.append(u); lock.unlock() }
            func clear() { lock.lock(); items.removeAll(); lock.unlock() }
            func snapshot() -> [CommandUpdate] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let collector = UpdateCollector()
        adapter.setUpdateHandler { collector.append($0) }

        // Calls are stamped with the screenshot of the turn; Terra never sends a frame id.
        Task { await adapter.submitInstruction("Draw", observation: obs, frame: nil, deicticCrop: nil, steeringRevision: 0, displayGeneration: 0, connectionNamespace: 1) }
        Thread.sleep(forTimeInterval: 0.05)
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}")

        // 1. An ink call with two strokes: each stroke is emitted the moment its object closes.
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","output_index":0,"item":{"id":"item_ink","type":"function_call","call_id":"call_ink_1","name":"ink","arguments":""}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_ink","delta":"{\\"strokes\\":[{\\"shape\\":\\"circle\\",\\"color\\":\\"#10B981\\",\\"points\\":[[0.50,0.10],[0.60,0.12]"}
        """)
        XCTAssertTrue(collector.snapshot().isEmpty, "an unfinished stroke is not drawn yet")
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_ink","delta":",[0.65,0.18],[0.55,0.20]]},{\\"shape\\":\\"label\\",\\"points\\":[[0.5,0.3]],\\"text\\":\\"Save"}
        """)
        XCTAssertEqual(collector.snapshot().count, 1)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_ink","arguments":"{\\"strokes\\":[{\\"shape\\":\\"circle\\",\\"color\\":\\"#10B981\\",\\"points\\":[[0.50,0.10],[0.60,0.12],[0.65,0.18],[0.55,0.20]]},{\\"shape\\":\\"label\\",\\"points\\":[[0.5,0.3]],\\"text\\":\\"Save Draft\\"}]}"}
        """)
        let ink = collector.snapshot()
        XCTAssertEqual(ink.map(\.op), [.ready, .ready, .ready])
        XCTAssertEqual(ink.map(\.kind), [.circle, .label, .ink])
        XCTAssertEqual(ink[0].payload.points.count, 4)
        XCTAssertEqual(ink[0].payload.inkStyle?.colorHex, "#10B981")
        XCTAssertNil(ink[0].payload.toolCallID, "strokes don't answer the call")
        XCTAssertEqual(ink[1].payload.labelText, "Save Draft")
        XCTAssertEqual(ink[2].payload.toolCallID, "call_ink_1", "the call is acknowledged once its arguments are in")
        XCTAssertTrue(ink.allSatisfy { $0.sourceFrameID == 11 })
        for u in ink {
            if case .rejected = coord.ingest(u, liveObservation: obs) { XCTFail("stroke rejected") }
        }

        // 2. move, type (streams text), click (double) and key
        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_mv","type":"function_call","call_id":"call_mv","name":"move"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_mv","delta":"{\\"x\\":0.72,\\"y\\":0.13}"}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_mv","arguments":"{\\"x\\":0.72,\\"y\\":0.13}"}
        """)
        XCTAssertEqual(collector.snapshot().map(\.op), [.begin, .delta, .ready])
        XCTAssertEqual(collector.snapshot().last?.kind, .move)
        XCTAssertEqual(collector.snapshot().last?.payload.points.count, 0, "the streamed point is not repeated")

        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_type","type":"function_call","call_id":"call_type","name":"type"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_type","delta":"{\\"text\\":\\"Hello "}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_type","delta":"Terra\\"}"}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_type","arguments":"{\\"text\\":\\"Hello Terra\\"}"}
        """)
        let typeUpdates = collector.snapshot()
        XCTAssertEqual(typeUpdates.map(\.op), [.begin, .delta, .delta, .ready])
        XCTAssertEqual(typeUpdates[1].payload.text, "Hello ")
        XCTAssertEqual(typeUpdates[2].payload.text, "Terra")
        XCTAssertEqual(typeUpdates[3].payload.text, "Hello Terra")

        // 0,0 (the menu bar corner) and -1,-1 (off the screenshot) mean "no point": type where the focus is.
        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_type0","type":"function_call","call_id":"call_type0","name":"type"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_type0","arguments":"{\\"text\\":\\"Goodbye\\",\\"x\\":0,\\"y\\":0}"}
        """)
        XCTAssertEqual(collector.snapshot().last?.payload.points, [], "no click at the screen corner")
        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_typeneg","type":"function_call","call_id":"call_typeneg","name":"type"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_typeneg","arguments":"{\\"text\\":\\"Hi\\",\\"x\\":-1,\\"y\\":-1}"}
        """)
        XCTAssertEqual(collector.snapshot().last?.payload.points, [], "no click off the screenshot")
        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_type1","type":"function_call","call_id":"call_type1","name":"type"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_type1","arguments":"{\\"text\\":\\"Hi\\",\\"x\\":0.4,\\"y\\":0.2}"}
        """)
        XCTAssertEqual(collector.snapshot().last?.payload.points, [CGPoint(x: 0.4, y: 0.2)])

        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_click","type":"function_call","call_id":"call_click","name":"click"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_click","arguments":"{\\"x\\":0.9,\\"y\\":0.1,\\"count\\":2}"}
        """)
        XCTAssertEqual(collector.snapshot().last?.kind, .doubleClick)
        XCTAssertEqual(collector.snapshot().last?.payload.points, [CGPoint(x: 0.9, y: 0.1)])

        collector.clear()
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_key","type":"function_call","call_id":"call_key","name":"key"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"item_key","arguments":"{\\"keys\\":\\"cmd+c\\"}"}
        """)
        XCTAssertEqual(collector.snapshot().map(\.kind), [.hotkey])
        XCTAssertEqual(collector.snapshot().last?.payload.hotkeyChord, "cmd+c")
    }

    func testPersistentWebSocketWarmupChainingSteeringAndPendingToolOutputs() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let coord = LiveSessionCoordinator()
        let obs = makeObservation(frameID: 20)
        coord.registerObservation(obs)

        // 1. Warm up persistent socket once
        await adapter.warmUp()
        XCTAssertEqual(mockWS.connectCount, 1)
        XCTAssertEqual(mockWS.sentJSONObjects().first?["generate"] as? Bool, false)

        // Server completes warmup with resp_warm_0
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_warm_0\"}}")
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_warm_0\"}}")
        XCTAssertEqual(adapter.previousResponseID, "resp_warm_0")

        // 2. First turn chains previous_response_id = resp_warm_0 on the SAME socket
        await adapter.submitInstruction(
            "Circle export",
            observation: obs,
            frame: nil,
            deicticCrop: nil,
            steeringRevision: 0,
            displayGeneration: 0,
            connectionNamespace: 1
        )
        XCTAssertEqual(mockWS.connectCount, 1) // Still one persistent socket!
        let sentCreate = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(sentCreate["type"] as? String, "response.create")
        XCTAssertEqual(sentCreate["previous_response_id"] as? String, "resp_warm_0")

        // Server begins resp_1 and streams partial ink
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}")
        let beginUpdates = adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_1","type":"function_call","call_id":"call_old","name":"move"}}
        """)
        XCTAssertEqual(beginUpdates.first?.steeringRevision, 0)
        _ = coord.ingest(beginUpdates[0], liveObservation: obs)

        // 3. User steers mid-turn -> coordinator bumps steeringRevision to 1, adapter sends response.steer
        let revision = coord.steer()
        await adapter.submitInstruction(
            "Actually, the other one",
            observation: obs,
            frame: nil,
            deicticCrop: nil,
            steeringRevision: revision,
            displayGeneration: 0,
            connectionNamespace: 1
        )
        let sentSteer = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(sentSteer["type"] as? String, "response.steer")
        XCTAssertEqual(sentSteer["previous_response_id"] as? String, "resp_1")
        XCTAssertNil(sentSteer["stream_id"])

        // Server acknowledges steer
        let sentBefore = mockWS.sentMessages.count
        XCTAssertTrue(adapter.handleServerEventJSON("""
        {"type":"response.steer.accepted","steer":{"id":"steer_abc","previous_response_id":"resp_1"}}
        """).isEmpty)
        XCTAssertEqual(mockWS.sentMessages.count, sentBefore, "accepted words need nothing more")

        // Late delta from resp_1 arrives -> tagged steeringRevision 0 -> REJECTED by coordinator!
        let lateDeltas = adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.delta","item_id":"item_1","delta":"{\\"x\\":0.7,\\"y\\":0.1}"}
        """)
        let lateOutcome = coord.ingest(try XCTUnwrap(lateDeltas.first), liveObservation: obs)
        XCTAssertEqual(lateOutcome, .rejected(commandID: "call_old", reason: .staleSteeringRevision))

        // resp_1 ends incomplete (reason: steered) -> emits .cancelled for open tool call
        let cancels = adapter.handleServerEventJSON("""
        {"type":"response.incomplete","response":{"id":"resp_1","incomplete_details":{"reason":"steered"}}}
        """)
        XCTAssertEqual(cancels.first?.op, .cancelled)
        XCTAssertEqual(cancels.first?.commandID, "call_old")

        // Automatic successor resp_2 starts -> adopts steeringRevision 1!
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}")
        let newBegin = adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"item_2","type":"function_call","call_id":"call_new","name":"move"}}
        """)
        XCTAssertEqual(newBegin.first?.steeringRevision, 1)
        let newOutcome = coord.ingest(try XCTUnwrap(newBegin.first), liveObservation: obs)
        if case .previewUpdated(let p) = newOutcome {
            XCTAssertEqual(p.commandID, "call_new")
        } else {
            XCTFail("Expected previewUpdated for steered successor, got \(newOutcome)")
        }

        // 4. Every call of a reply is answered together in ONE response.create, after the reply ends.
        for id in ["c1", "c2"] {
            adapter.handleServerEventJSON("""
            {"type":"response.output_item.added","item":{"id":"it_\(id)","type":"function_call","call_id":"\(id)","name":"clear"}}
            """)
            adapter.handleServerEventJSON("""
            {"type":"response.function_call_arguments.done","item_id":"it_\(id)","arguments":"{}"}
            """)
        }
        let countBefore = mockWS.sentMessages.count
        await adapter.submitToolOutput(callID: "c1", outputJSON: "{\"ok\":true}", postActionFrame: nil, observation: obs, steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        adapter.handleServerEventJSON("""
        {"type":"response.steer.pending","steer":{"id":"steer_xyz","previous_response_id":"resp_2"},"reason":"waiting_for_required_input","required_input":[{"type":"function_call_output","call_id":"c1"},{"type":"function_call_output","call_id":"c2"}]}
        """)
        XCTAssertEqual(mockWS.sentMessages.count, countBefore) // Buffered until c2 arrives!
        await adapter.submitToolOutput(callID: "c2", outputJSON: "{\"ok\":true}", postActionFrame: nil, observation: obs, steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        XCTAssertEqual(mockWS.sentMessages.count, countBefore + 1) // Flushed in ONE response.create!
        let batched = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(batched["previous_response_id"] as? String, "resp_2")
        let batchedInputs = try XCTUnwrap(batched["input"] as? [[String: Any]])
        XCTAssertEqual(batchedInputs.compactMap { $0["call_id"] as? String }, ["c1", "c2"])

        // 5. Test response.steer.failed & previous_response_not_found recovery
        adapter.handleServerEventJSON("""
        {"type":"response.steer.failed","steer":{"id":"steer_bad","previous_response_id":"resp_2","input":[{"type":"message","role":"user","content":[]}]},"error":{"code":"invalid_input","message":"images rejected"}}
        """)
        XCTAssertTrue(adapter.queuedUserItems.isEmpty, "words the server calls unusable are not said again")

        let reset = TestBox<String?>(nil)
        adapter.onConnectionReset = { reset.set($0) }
        adapter.handleServerEventJSON("""
        {"type":"error","status":400,"error":{"code":"previous_response_not_found","message":"evicted"}}
        """)
        XCTAssertNil(adapter.previousResponseID)
        XCTAssertEqual(reset.get(), "previous_response_not_found")

        await adapter.disconnect()
    }

    func testStoppedReplyCannotReceiveCorrectionsOrEmitClicksAfterReplacement() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let obs = makeObservation(frameID: 1)
        func submit(_ text: String, _ revision: UInt64) async {
            await adapter.submitInstruction(text, observation: obs, frame: nil, deicticCrop: nil,
                                            steeringRevision: revision, displayGeneration: 0, connectionNamespace: 0)
        }
        await submit("Click the button", 1)
        adapter.playReply("old", [], complete: false)
        await adapter.cancelInFlight(steeringRevision: 2)
        await submit("Explain the screen", 3)
        let sent = socket.sentJSONObjects().count
        await submit("In French", 3)
        XCTAssertEqual(socket.sentJSONObjects().count, sent, "Queue the correction for the new response")
        func lateClick(_ item: String) -> [CommandUpdate] {
            adapter.handleServerEventJSON(#"{"type":"response.output_item.added","response_id":"old","item":{"type":"function_call","id":"\#(item)","call_id":"\#(item)","name":"click"}}"#)
            return adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","response_id":"old","item_id":"\#(item)","arguments":"{\"x\":0.5,\"y\":0.2}"}"#)
        }
        XCTAssertTrue(lateClick("early").isEmpty)
        adapter.playReply("new", [], complete: false)
        XCTAssertTrue(lateClick("late").isEmpty)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"unowned","call_id":"unowned","name":"click"}}"#)
        let ambiguous = adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","item_id":"unowned","arguments":"{\"x\":0.5,\"y\":0.2}"}"#)
        XCTAssertTrue(ambiguous.isEmpty, "Two replies overlap and neither claimed this click")
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","response_id":"new","item":{"type":"function_call","id":"valid","call_id":"valid","name":"click"}}"#)
        let current = adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","response_id":"new","item_id":"valid","arguments":"{\"x\":0.5,\"y\":0.2}"}"#)
        XCTAssertFalse(current.isEmpty, "A clearly attributed replacement call must still run")
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","response_id":"new","item":{"type":"function_call","id":"partial","call_id":"partial","name":"click"}}"#)
        let owned = adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","item_id":"partial","arguments":"{\"x\":0.25,\"y\":0.75}"}"#)
        XCTAssertTrue(owned.contains { $0.op == .ready && $0.payload.toolCallID == "partial" },
                      "An argument update may carry only the item ID after an attributed start")
        let steered = await waitUntil(1) { socket.sentJSONObjects().count > sent }
        XCTAssertTrue(steered)
        XCTAssertEqual(socket.sentJSONObjects().last?["previous_response_id"] as? String, "new")
        await adapter.disconnect()
    }

    /// A packet that was already in transit can finish its read after close.
    /// Each connection has its own inbox, like a URLSessionWebSocketTask.
    private final class DelayedSocket: LiveWebSocketTransport, @unchecked Sendable {
        let first = MockLiveWebSocketTransport()
        let next = MockLiveWebSocketTransport()
        let readStarted = TestBox(false)
        let holdReconnect = TestBox(false)
        let connecting = TestBox(false)
        let delivered = TestBox(false)
        private let count = TestBox(0)
        var current: MockLiveWebSocketTransport { count.get() == 1 ? first : next }
        func connect(url: URL, headers: [String:String]) async throws {
            count.mutate { $0 += 1 }
            if current === next, holdReconnect.get() {
                connecting.set(true)
                guard await waitUntil(3, { !self.holdReconnect.get() }) else { throw LiveWebSocketTransportError.closed }
            }
            try await current.connect(url: url, headers: headers)
        }
        func send(text: String) async throws { try await current.send(text: text) }
        func receiveText() async throws -> String {
            let source = current
            if source === first { readStarted.set(true) }
            let text = try await source.receiveText()
            if source === first { delivered.set(true) }
            return text
        }
        func close() { if current === next { next.close() } }
    }

    func testNativeStopPreservesNewSpeechDuringReconnectAndRejectsOldAudioReply() async throws {
        let ws = DelayedSocket()
        defer { ws.first.close(); ws.next.close() }
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .realtimeNative, transport: ws)
        try await adapter.ensureConnected()
        let reading = await waitUntil { ws.readStarted.get() }
        XCTAssertTrue(reading)
        func speak(_ n: UInt8, onset: Bool) {
            adapter.streamAudio(AudioChunk(sequence: UInt64(n), captureMonotonicNS: UInt64(n),
                                           sampleRate: 24_000, pcm16Data: Data([n, 0]), isSpeech: true), speechOnset: onset)
        }
        func commit(_ rev: UInt64) async {
            await adapter.submitAudioTurn(observation: makeObservation(frameID: rev), steeringRevision: rev,
                                          displayGeneration: 0, connectionNamespace: 0)
        }
        speak(1, onset: true)
        await commit(1)
        adapter.silenceImmediately()
        ws.holdReconnect.set(true)
        speak(2, onset: true)
        let connecting = await waitUntil { ws.connecting.get() }
        XCTAssertTrue(connecting)
        speak(3, onset: false)
        ws.holdReconnect.set(false)
        await commit(2)
        let sent = ws.next.sentJSONObjects()
        XCTAssertEqual(sent.compactMap { $0["type"] as? String }, [
            "session.update", "input_audio_buffer.append", "input_audio_buffer.append",
            "input_audio_buffer.commit", "response.create"
        ])
        XCTAssertEqual(sent.compactMap { $0["audio"] as? String }, [Data([2, 0]), Data([3, 0])].map { $0.base64EncodedString() })
        let ids = TestBox([String]())
        adapter.onRawEvent = { type, event in
            if type == "response.created", let id = (event["response"] as? [String: Any])?["id"] as? String {
                ids.mutate { $0.append(id) }
            }
        }
        ws.first.pushIncoming(#"{"type":"response.created","response":{"id":"old"}}"#)
        let delivered = await waitUntil { ws.delivered.get() }
        XCTAssertTrue(delivered)
        ws.next.pushIncoming(#"{"type":"response.created","response":{"id":"new"}}"#)
        let started = await waitUntil { ids.get().contains("new") }
        XCTAssertTrue(started)
        XCTAssertEqual(ids.get(), ["new"])
        await adapter.disconnect()
    }

    func testStopBeforeFirstReplyCannotGiveItsClickToTheNextRequest() async throws {
        let ws = DelayedSocket()
        defer { ws.first.close(); ws.next.close() }
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let tools = TestBox([String]())
        adapter.onToolCallReady = { name in tools.mutate { $0.append(name) } }
        let finishes = TestBox(0)
        adapter.onTaskFinished = { finishes.mutate { $0 += 1 } }
        func ask(_ text: String, _ id: UInt64) async {
            await adapter.submitInstruction(text, observation: makeObservation(frameID: id),
                                            frame: nil, deicticCrop: nil, steeringRevision: id,
                                            displayGeneration: 0, connectionNamespace: 0)
        }
        await ask("Click Export", 1)
        let reading = await waitUntil { ws.readStarted.get() }
        XCTAssertTrue(reading)
        adapter.silenceImmediately()
        await adapter.cancelInFlight(steeringRevision: 2)
        await ask("Just describe the screen", 3)
        ws.first.pushIncoming(#"{"type":"response.created","response":{"id":"cancelled"}}"#)
        ws.first.pushIncoming(#"{"type":"response.output_item.added","response_id":"cancelled","item":{"type":"function_call","id":"old","call_id":"old","name":"click"}}"#)
        ws.first.pushIncoming(#"{"type":"response.function_call_arguments.done","response_id":"cancelled","item_id":"old","arguments":"{\"x\":0.3,\"y\":0.4}"}"#)
        ws.first.pushIncoming(#"{"type":"response.completed","response":{"id":"cancelled"}}"#)
        let received = await waitUntil { ws.delivered.get() }
        XCTAssertTrue(received)
        XCTAssertEqual(ws.next.sentJSONObjects().count, 1)
        XCTAssertNil(adapter.activeResponseID)
        XCTAssertTrue(tools.get().isEmpty, "A late click must never be grounded on the replacement screen")
        XCTAssertTrue(adapter.isBusy)
        XCTAssertNil(adapter.previousResponseID)
        XCTAssertEqual(finishes.get(), 0)
        ws.current.pushIncoming(#"{"type":"response.created","response":{"id":"current"}}"#)
        ws.current.pushIncoming(#"{"type":"response.completed","response":{"id":"current"}}"#)
        let finished = await waitUntil { finishes.get() == 1 }
        XCTAssertTrue(finished)
        XCTAssertEqual(adapter.previousResponseID, "current")
        XCTAssertEqual(finishes.get(), 1)
        await adapter.disconnect()
    }

    func testARefusedCancelledStartDoesNotConsumeTheReplacementFailure() async throws {
        let ws = DelayedSocket()
        defer { ws.first.close(); ws.next.close() }
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let errors = TestBox([String]())
        adapter.onServerError = { code, _ in errors.mutate { $0.append(code) } }
        for rev in 1...2 {
            await adapter.submitInstruction("Describe the window", observation: makeObservation(frameID: UInt64(rev)),
                                            frame: nil, deicticCrop: nil, steeringRevision: UInt64(rev),
                                            displayGeneration: 0, connectionNamespace: 0)
            if rev == 1 {
                let reading = await waitUntil { ws.readStarted.get() }
                XCTAssertTrue(reading)
                adapter.silenceImmediately()
            }
        }
        ws.first.pushIncoming(#"{"type":"response.failed","response":{"id":"early","error":{"code":"cancelled_error"}}}"#)
        let received = await waitUntil { ws.delivered.get() }
        XCTAssertTrue(received)
        XCTAssertTrue(adapter.isBusy)
        XCTAssertEqual(errors.get(), [])
        ws.current.pushIncoming(#"{"type":"response.failed","response":{"id":"current","error":{"code":"current_error"}}}"#)
        let finished = await waitUntil { !adapter.isBusy }
        XCTAssertTrue(finished)
        XCTAssertFalse(adapter.isBusy)
        XCTAssertEqual(errors.get(), ["current_error"])
        await adapter.disconnect()
    }

    func testFailedStoppedReplyCannotCancelItsReplacement() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let errors = TestBox([String]())
        adapter.onServerError = { code, _ in errors.mutate { $0.append(code) } }
        adapter.playReply("old", [], complete: false)
        await adapter.cancelInFlight(steeringRevision: 2)
        await adapter.submitInstruction("Show the caption", observation: makeObservation(frameID: 1),
                                        frame: nil, deicticCrop: nil, steeringRevision: 3,
                                        displayGeneration: 0, connectionNamespace: 0)
        adapter.handleServerEventJSON(#"{"type":"response.failed","response":{"id":"old","error":{"code":"old_failure"}}}"#)
        XCTAssertTrue(adapter.isBusy)
        XCTAssertEqual(errors.get(), [])
        adapter.playReply("current", [], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.failed","response":{"id":"current","error":{"code":"new_failure"}}}"#)
        XCTAssertFalse(adapter.isBusy)
        XCTAssertEqual(errors.get(), ["new_failure"])
        // A request can also fail before response.created. Do not swallow a fresh failure.
        await adapter.submitInstruction("Retry", observation: makeObservation(frameID: 2),
                                        frame: nil, deicticCrop: nil, steeringRevision: 4,
                                        displayGeneration: 0, connectionNamespace: 0)
        adapter.handleServerEventJSON(#"{"type":"response.failed","response":{"id":"early","error":{"code":"early_failure"}}}"#)
        XCTAssertFalse(adapter.isBusy)
        XCTAssertEqual(errors.get(), ["new_failure", "early_failure"])
        await adapter.disconnect()
    }

    func testLateCompletionCannotEndOrReparentAReplacementTurn() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let finishes = TestBox(0)
        adapter.onTaskFinished = { finishes.mutate { $0 += 1 } }
        let obs = makeObservation(frameID: 1)
        func submit(_ text: String, _ revision: UInt64) async {
            await adapter.submitInstruction(text, observation: obs, frame: nil, deicticCrop: nil,
                                            steeringRevision: revision, displayGeneration: 0, connectionNamespace: 0)
        }
        await submit("Read the heading", 1)
        adapter.playReply("first", [], complete: false)
        await adapter.cancelInFlight(steeringRevision: 2)
        await submit("Read the caption instead", 3)
        let late = #"{"type":"response.completed","response":{"id":"first","output":[]}}"#
        adapter.handleServerEventJSON(late)
        XCTAssertEqual(finishes.get(), 0, "The replacement is waiting for its first event")
        adapter.playReply("replacement", [])
        XCTAssertEqual(finishes.get(), 1)
        adapter.handleServerEventJSON(late)
        XCTAssertEqual(finishes.get(), 1)
        await submit("Translate it", 4)
        XCTAssertEqual(socket.sentJSONObjects().last?["previous_response_id"] as? String, "replacement")
        await adapter.disconnect()
    }

    @MainActor
    func testStopSilencesTerraAndAnswersDanglingCallOnNextTask() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        let obs = ctrl.publishFreshFixtureObservation(signature: "stop")
        try await adapter.ensureConnected()
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_run\"}}")
        adapter.handleServerEventJSON("{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"click\"}}")

        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        try? await Task.sleep(nanoseconds: 20_000_000)
        let sentBefore = mockWS.sentJSONObjects().count

        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_run\"}}")
        await adapter.submitToolOutput(callID: "call_1", outputJSON: "{\"ok\":true}", postActionFrame: nil, observation: obs,
                                       steeringRevision: 0, displayGeneration: 0, connectionNamespace: 0)
        XCTAssertEqual(mockWS.sentJSONObjects().count, sentBefore, "nothing goes back to Terra after Stop")

        await adapter.submitInstruction("Circle Save Draft", observation: obs, frame: nil, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 0, connectionNamespace: 0)
        let next = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(next["type"] as? String, "response.create")
        XCTAssertEqual(next["previous_response_id"] as? String, "resp_run")
        let first = try XCTUnwrap((next["input"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["type"] as? String, "function_call_output")
        XCTAssertEqual(first["call_id"] as? String, "call_1")
    }

    @MainActor
    func testStaleToolResultRejectionSendsRejectionOutputToTerra() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        let obs1 = ctrl.publishFreshFixtureObservation(signature: "before-mutation")
        await adapter.submitInstruction("Export", observation: obs1, frame: nil, deicticCrop: nil,
                                        steeringRevision: ctrl.coordinator.steeringRevision,
                                        displayGeneration: ctrl.coordinator.displayGeneration,
                                        connectionNamespace: ctrl.coordinator.connectionNamespace)

        // The document changes in place before Terra's click (grounded on obs1) arrives.
        ctrl.mutatePracticeContentInPlace(note: "Content changed under pointer!")
        adapter.playReply("resp_stale", [("call_stale_click", "click", ["x": 0.72, "y": 0.13])])
        _ = await waitUntil(3) { answered(mockWS, "call_stale_click") }

        XCTAssertTrue(ctrl.fixtureDriver.executedToolCallIDs.isEmpty)
        let toolOutMsg = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(toolOutMsg["type"] as? String, "response.create")
        XCTAssertEqual(toolOutMsg["previous_response_id"] as? String, "resp_stale")
        let inputs = try XCTUnwrap(toolOutMsg["input"] as? [[String: Any]])
        XCTAssertEqual(inputs.first?["call_id"] as? String, "call_stale_click")
        XCTAssertTrue((inputs.first?["output"] as? String ?? "").contains("target_moved_or_content_changed"))
    }

    func testGPTLiveTranscribePayloadsWordTimingAndAppleSegmentMapping() async throws {
        // Guardrail: blocks live network when allowNetworkTransmission == false
        let guarded = GPTLiveTranscribeClient(allowNetworkTransmission: false, runtimeAPIKey: "test-key")
        do {
            try await guarded.start()
            XCTFail("Expected networkTransmissionDisabled")
        } catch let err as ModelAdapterError {
            XCTAssertEqual(err, .networkTransmissionDisabled)
        }

        // Mock WebSocket session verifies exact URL (omits model) and session.update schema
        let mockWS = MockLiveWebSocketTransport()
        let client = GPTLiveTranscribeClient(
            allowNetworkTransmission: false,
            runtimeAPIKey: nil,
            estimatedStreamingLatencyMS: 100.0,
            transport: mockWS
        )
        try await client.start()
        XCTAssertEqual(mockWS.connectedURL?.absoluteString, "wss://api.openai.com/v1/realtime?intent=transcription")
        XCTAssertFalse(mockWS.connectedURL?.absoluteString.contains("model=") ?? true)

        let sessionUpdate = try XCTUnwrap(mockWS.sentJSONObjects().first)
        XCTAssertEqual(sessionUpdate["type"] as? String, "session.update")
        let session = try XCTUnwrap(sessionUpdate["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "transcription")
        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])
        XCTAssertTrue(input["turn_detection"] is NSNull)
        let transcription = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(transcription["model"] as? String, "gpt-live-transcribe")

        // Stream audio chunk + client VAD commit
        let onsetNS: UInt64 = 1_000_000_000
        let chunk = AudioChunk(
            sequence: 1,
            captureMonotonicNS: onsetNS,
            sampleRate: 24_000,
            pcm16Data: Data([0, 1, 2, 3]),
            isSpeech: true
        )
        await client.appendAudioChunk(chunk, speechOnset: true)
        await client.commitTurn(endedAtMonotonicNS: 2_000_000_000)

        let sentTypes = mockWS.sentJSONObjects().compactMap { $0["type"] as? String }
        XCTAssertEqual(sentTypes, ["session.update", "input_audio_buffer.append", "input_audio_buffer.commit"])

        // Parse delta + completed events with deterministic arrival clocks
        client.handleServerEventJSON("{\"type\":\"input_audio_buffer.committed\",\"item_id\":\"item_t1\"}", receivedAtMonotonicNS: 2_010_000_000)
        client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.delta\",\"item_id\":\"item_t1\",\"delta\":\"Circle \"}", receivedAtMonotonicNS: 1_300_000_000)
        client.handleServerEventJSON("{\"type\":\"conversation.item.input_audio_transcription.delta\",\"item_id\":\"item_t1\",\"delta\":\"this one \"}", receivedAtMonotonicNS: 1_700_000_000)
        let finalUtterance = try XCTUnwrap(
            client.handleServerEventJSON(
                "{\"type\":\"conversation.item.input_audio_transcription.completed\",\"item_id\":\"item_t1\",\"transcript\":\"Circle this one please\"}",
                receivedAtMonotonicNS: 2_100_000_000
            )
        )
        XCTAssertTrue(finalUtterance.isFinal)
        XCTAssertEqual(finalUtterance.words.map(\.word), ["Circle", "this", "one", "please"])
        // "this" and "one" carry the delta arrival timing minus 100ms streaming latency (~1.6s)
        XCTAssertEqual(finalUtterance.words[1].startMonotonicNS, 1_600_000_000)
        XCTAssertEqual(finalUtterance.words[2].endMonotonicNS, 1_600_000_000)

        // Apple on-device segment timing helper
        let appleWords = AppleOnDeviceTranscriber.wordsFromSegments(
            [
                (substring: "Click", timestamp: 0.1, duration: 0.2),
                (substring: "this", timestamp: 0.4, duration: 0.15),
                (substring: "one", timestamp: 0.55, duration: 0.2)
            ],
            anchorMonotonicNS: 5_000_000_000
        )
        XCTAssertEqual(appleWords.count, 3)
        XCTAssertEqual(appleWords[1].startMonotonicNS, 5_400_000_000)
        XCTAssertEqual(appleWords[2].endMonotonicNS, 5_750_000_000)

        await client.stop()
    }

    @MainActor
    func testWordAndCursorAlignmentSendsPointedCropForThisOne() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.targetWindowBoundsCG = CGRect(x: 100, y: 100, width: 1000, height: 600)
        ctrl.latestFrameCGImage = FrameChangeDetector.makeSyntheticCGImage(width: 400, height: 240, seed: 7)
        let obs = ctrl.publishFreshFixtureObservation(signature: "deictic-test")

        // Export button center in CG desktop space: x = 100 + 0.74 * 1000 = 840, y = 100 + 0.13 * 600 = 178
        // Save Draft center in CG desktop space:    x = 100 + 0.58 * 1000 = 680, y = 100 + 0.13 * 600 = 178
        // User points at Export at t=1.0s..1.4s while saying "this one", then moves cursor away to Save Draft at t=2.0s!
        let t0: UInt64 = 10_000_000_000
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 840, y: 178), atMonotonicNS: t0 + 900_000_000)
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 840, y: 178), atMonotonicNS: t0 + 1_200_000_000)
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 840, y: 178), atMonotonicNS: t0 + 1_400_000_000)
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 680, y: 178), atMonotonicNS: t0 + 2_000_000_000)

        let utterance = TranscriptUtterance(
            itemID: "utt-1",
            text: "Circle this one please",
            words: [
                TimedWord(word: "Circle", startMonotonicNS: t0 + 600_000_000, endMonotonicNS: t0 + 900_000_000),
                TimedWord(word: "this", startMonotonicNS: t0 + 1_000_000_000, endMonotonicNS: t0 + 1_200_000_000),
                TimedWord(word: "one", startMonotonicNS: t0 + 1_200_000_000, endMonotonicNS: t0 + 1_400_000_000),
                TimedWord(word: "please", startMonotonicNS: t0 + 1_700_000_000, endMonotonicNS: t0 + 2_000_000_000)
            ],
            isFinal: true,
            speechOnsetNS: t0 + 600_000_000,
            completedNS: t0 + 2_000_000_000
        )

        // Verify direct resolver picks Export (0.74, 0.13) NOT Save Draft (0.58, 0.13)
        let resolved = try XCTUnwrap(
            ctrl.deicticResolver.resolve(
                utterance: utterance,
                cursorLog: ctrl.cursorLog,
                observation: obs,
                frameImage: ctrl.latestFrameCGImage
            )
        )
        XCTAssertEqual(resolved.phrase, "this one")
        XCTAssertEqual(resolved.normalizedPoint.x, 0.74, accuracy: 0.005)
        XCTAssertEqual(resolved.normalizedPoint.y, 0.13, accuracy: 0.005)
        XCTAssertNotNil(resolved.cropJPEGData)
        XCTAssertGreaterThan(resolved.cropJPEGData?.count ?? 0, 100)

        // Feed utterance through controller -> verifies Terra receives the crop image + deictic coordinates
        let turnsBefore = modelTurnCount(mockWS)
        ctrl.handleFinalTranscript(utterance)
        _ = await waitUntil(3) { modelTurnCount(mockWS) > turnsBefore }

        let sent = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(sent["type"] as? String, "response.create")
        let inputs = try XCTUnwrap(sent["input"] as? [[String: Any]])
        let content = try XCTUnwrap(inputs.first?["content"] as? [[String: Any]])
        let textPart = try XCTUnwrap(content.first?["text"] as? String)
        // Pointed at in the pixels of the screenshot the model has, like every other position it is told.
        let size = try XCTUnwrap(ctrl.coordinator.latestObservation).transform.imagePixelSize
        let spot = String(format: "x=%.0f y=%.0f", resolved.normalizedPoint.x * size.width, resolved.normalizedPoint.y * size.height)
        XCTAssertTrue(textPart.contains("\"this one\" points at \(spot)"), textPart)
        XCTAssertTrue(content.contains { ($0["type"] as? String) == "input_image" })
    }

    @MainActor
    func testPostActionScreenshotFeedsBackToTerra() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.latestFrameCGImage = try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 240, height: 160, seed: 19))
        let obs = ctrl.publishFreshFixtureObservation(signature: "action-start")
        await adapter.submitInstruction("Save", observation: obs, frame: nil, deicticCrop: nil,
                                        steeringRevision: ctrl.coordinator.steeringRevision,
                                        displayGeneration: ctrl.coordinator.displayGeneration,
                                        connectionNamespace: ctrl.coordinator.connectionNamespace)

        adapter.playReply("resp_act_1", [("call_click_ok", "click", ["x": 0.58, "y": 0.13])])
        _ = await waitUntil(3) { answered(mockWS, "call_click_ok") }

        XCTAssertEqual(ctrl.fixtureDriver.executedToolCallIDs, ["call_click_ok"])
        let sent = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(sent["type"] as? String, "response.create")
        XCTAssertEqual(sent["previous_response_id"] as? String, "resp_act_1")
        let inputs = try XCTUnwrap(sent["input"] as? [[String: Any]])
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs[0]["call_id"] as? String, "call_click_ok")
        let fnParts = try XCTUnwrap(inputs[0]["output"] as? [[String: Any]])
        XCTAssertTrue(fnParts.contains { ($0["type"] as? String) == "input_image" })
    }

    func testComputahNDJSONWireSchemaMatchesRustProtocol() throws {
        let obs = makeObservation(frameID: 12, elementToken: "tok-export")
        let proposal = ValidatedActionProposal(
            commandID: "c-click",
            toolCallID: "live-1-1-c-click",
            kind: .click,
            sourceObservation: obs,
            payload: CommandPayload(points: [CGPoint(x: 0.7, y: 0.1)], elementToken: "tok-export", targetLabel: "Export"),
            targetPointCG: CGPoint(x: 772, y: 160),
            approvedByReview: nil
        )
        let wireData = try ComputahNDJSONWire.encodeActEnvelope(requestID: "req-99", proposal: proposal)
        XCTAssertEqual(wireData.last, 0x0A)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wireData) as? [String: Any])
        XCTAssertEqual(json["request_id"] as? String, "req-99")
        XCTAssertEqual(json["method"] as? String, "act")
        let params = try XCTUnwrap(json["params"] as? [String: Any])
        XCTAssertEqual(params["lease_id"] as? String, "lease-1")
        XCTAssertEqual(params["snapshot_id"] as? String, "snap-12")
        XCTAssertEqual(params["delivery_mode"] as? String, "background")
        let kind = try XCTUnwrap(params["kind"] as? [String: Any])
        XCTAssertEqual(kind["action"] as? String, "click")
    }

    func testPeriodSubstitutionGuard() {
        var guardObj = PeriodSubstitutionGuard()
        XCTAssertEqual(guardObj.sanitizeChunk("Hello  world"), "Hello world")
        XCTAssertEqual(guardObj.sanitizeChunk(" "), " ")
        XCTAssertEqual(guardObj.sanitizeChunk(" next"), "next")
    }
}

extension ClankerTests {
    func testReplacementWaitsForOwnershipOfUntaggedCalls() async throws {
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport())
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        func ask(_ question: String, _ rev: UInt64) async {
            await adapter.submitInstruction(question, observation: makeObservation(frameID: rev), frame: nil,
                                            deicticCrop: nil, steeringRevision: rev, displayGeneration: 0, connectionNamespace: 0)
        }
        await ask("Close this tab", 1)
        adapter.playReply("old", [], complete: false)
        await adapter.cancelInFlight(steeringRevision: 2)
        await ask("Show the header", 3)
        adapter.playReply("current", [], complete: false)
        for name in ["stale", "valid"] {
            adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"\#(name)","call_id":"\#(name)","name":"click"}}"#)
            let pending = adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","item_id":"\#(name)","arguments":"{\"x\":0.7,\"y\":0.2}"}"#)
            XCTAssertTrue(pending.isEmpty)
        }
        let completed = #"{"type":"response.completed","response":{"id":"current","output":[{"id":"valid","call_id":"valid","name":"click","type":"function_call","arguments":"{\"x\":0.7,\"y\":0.2}"}]}}"#
        let updates = adapter.handleServerEventJSON(completed)
        XCTAssertEqual(updates.filter { $0.op == .ready }.compactMap { $0.payload.toolCallID }, ["valid"])
        XCTAssertTrue(adapter.handleServerEventJSON(completed).isEmpty)
        XCTAssertTrue(adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"old","output":[{"id":"stale","call_id":"stale","name":"click","type":"function_call","arguments":"{\"x\":0.7,\"y\":0.2}"}]}}"#).isEmpty)
        await adapter.disconnect()
    }

    func testReplacementAfterUnknownStartDisclosesLostContextOnlyOnce() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        func submit(_ text: String, _ rev: UInt64) async {
            await adapter.submitInstruction(text, observation: makeObservation(frameID: rev), frame: nil,
                                            deicticCrop: nil, steeringRevision: rev, displayGeneration: 0, connectionNamespace: 0)
        }
        await submit("Describe the spreadsheet", 1)
        adapter.playReply("first", [])
        await submit("Click the delete button", 2)
        await adapter.cancelInFlight(steeringRevision: 3)
        await submit("Explain that instead", 4)
        let request = try XCTUnwrap(socket.sentJSONObjects().last)
        XCTAssertNil(request["previous_response_id"])
        XCTAssertTrue(String(describing: request["input"]).contains("earlier context is gone"))
        XCTAssertFalse(String(describing: request["input"]).contains("delete button"))
        adapter.playReply("next", [])
        await submit("Zoom in", 5)
        XCTAssertFalse(String(describing: socket.sentJSONObjects().last?["input"]).contains("earlier context is gone"))
        await adapter.disconnect()
    }

    // MARK: - Migrated from Qualification.swift

    private func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))]
    }

    @MainActor
    func testMidStrokeSteeringCancellationLatencyAndZeroStaleBleed() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        var cancelTimesMS: [Double] = []
        for iter in 0..<50 {
            let obs = ctrl.publishFreshFixtureObservation(signature: "bench-steer-\(iter)")
            let revBefore = ctrl.coordinator.steeringRevision
            let seqBase = UInt64(iter * 10 + 1)
            let halfCircle = Array(PracticeFixtureTargets.circlePoints(around: PracticeFixtureTargets.exportButton, segments: 24).prefix(10))
            ctrl.handleIncomingUpdate(CommandUpdate(
                connectionNamespace: ctrl.coordinator.connectionNamespace,
                sequenceID: seqBase,
                commandID: "export-\(iter)",
                op: .begin,
                kind: .circle,
                sourceFrameID: obs.frameID,
                steeringRevision: revBefore,
                displayGeneration: ctrl.coordinator.displayGeneration,
                payload: CommandPayload(points: halfCircle, inkKind: .circle)
            ))
            ctrl.stepRenderClock(nowSec: Double(iter) + 0.016)
            let steered = LiveClock.monotonicNanoseconds()
            ctrl.coordinator.steer()
            cancelTimesMS.append(LiveClock.elapsedMilliseconds(since: steered))
            ctrl.overlayEngine.cancelActiveInProgress(immediateRemove: true)
            let lateOutcome = ctrl.coordinator.ingest(CommandUpdate(
                connectionNamespace: ctrl.coordinator.connectionNamespace,
                sequenceID: seqBase + 1,
                commandID: "export-\(iter)",
                op: .delta,
                kind: .circle,
                sourceFrameID: obs.frameID,
                steeringRevision: revBefore,
                displayGeneration: ctrl.coordinator.displayGeneration,
                payload: CommandPayload(points: [CGPoint(x: 0.72, y: 0.12)], inkKind: .circle)
            ), liveObservation: obs)
            guard case .rejected(_, .staleSteeringRevision) = lateOutcome else {
                return XCTFail("Expected staleSteeringRevision on iter \(iter), got \(lateOutcome)")
            }
        }
        XCTAssertLessThan(percentile(cancelTimesMS, p: 0.95), 2.0)
    }

    @MainActor
    func testOverlayStageEngine120HzTickBudget() {
        let engine = OverlayStageEngine()
        let pts = InkPenPhysics.ellipseControlPoints(in: CGRect(x: 200, y: 120, width: 220, height: 70), segments: 48)
        engine.upsertStroke(id: "bench-stroke", kind: .circle, pointsCG: pts, style: InkStyle(), isFinalized: true)
        engine.upsertLabel(id: "bench-label", anchorCG: CGPoint(x: 310, y: 210), text: "Export PDF")
        _ = engine.cursorEngine.moveTo(CGPoint(x: 680, y: 420), preset: .balanced, nowSec: 0)
        var frameTimesMS: [Double] = []
        for f in 0..<240 {
            let t0 = LiveClock.monotonicNanoseconds()
            _ = engine.tick(nowSec: Double(f) * (1.0 / 120.0))
            frameTimesMS.append(LiveClock.elapsedMilliseconds(since: t0))
        }
        XCTAssertLessThan(percentile(frameTimesMS, p: 0.95), 1.0)
    }

    func testAudioVoicePipelineRejects80msTransientAndDetectsSustainedSpeech() {
        let audio = AudioVoicePipeline()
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
        XCTAssertFalse(audio.meter.isSpeaking)
        for k in 0..<4 { _ = audio.ingestFloatSamples(speechChunk(k)) }
        XCTAssertFalse(audio.meter.isSpeaking, "80 ms transient must stay quiet")
        for k in 4..<8 { _ = audio.ingestFloatSamples(speechChunk(k)) }
        XCTAssertTrue(audio.meter.isSpeaking, "sustained voiced speech must start a turn")
        for _ in 0..<200 { _ = audio.ingestFloatSamples(silent) }
        XCTAssertFalse(audio.meter.isSpeaking, "silence must release speech detection")
    }
}

import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore

// MARK: - Offline Protocol, Stale-Snapshot, Multi-Monitor & Live-Session Tests

final class ComputahDriverTests: XCTestCase {
    func testWindowIDDecodesAndEncodesAsJSONIntegerWithOffSpaceDefault() throws {
        let smallJSON = """
        {"window_id":41,"pid":42,"title":"Doc","bounds":{"x":0,"y":0,"width":400,"height":300},"focused":true,"selectable":true,"minimized":false,"on_screen":true,"layer":0}
        """
        let small = try JSONDecoder().decode(ComputahWindowInfo.self, from: Data(smallJSON.utf8))
        XCTAssertEqual(small.windowID, 41)
        XCTAssertFalse(small.offSpace)

        let offSpaceJSON = """
        {"window_id":4294967295,"pid":42,"title":"OtherSpace","bounds":{"x":-1200,"y":100,"width":800,"height":600},"focused":false,"selectable":true,"minimized":false,"off_space":true,"on_screen":true,"layer":0}
        """
        let offSpace = try JSONDecoder().decode(ComputahWindowInfo.self, from: Data(offSpaceJSON.utf8))
        XCTAssertEqual(offSpace.windowID, UInt64(UInt32.max))
        XCTAssertTrue(offSpace.offSpace)

        let start = try ComputahNDJSONWire.encodeStartEnvelope(
            requestID: "s-1",
            request: ComputahStartRequest(pid: 42, windowID: 41)
        )
        let startObj = try XCTUnwrap(JSONSerialization.jsonObject(with: start) as? [String: Any])
        XCTAssertEqual(((startObj["params"] as? [String: Any])?["window_id"] as? NSNumber)?.uint64Value, 41)
    }

    func testActEnvelopeEncodesElementTokensAndMultiMonitorScreenshotPoints() throws {
        // Window on a secondary monitor to the LEFT of the primary display: x = -1200, y = 150, size 800x600
        // Captured screenshot is 1440x1080 -> scale_x = 800/1440, scale_y = 600/1080
        let winBounds = CGRect(x: -1200, y: 150, width: 800, height: 600)
        let boldEl = ComputahElementSummary(
            elementID: 14,
            elementToken: "el-14-a1b2c3d4e5f6",
            role: "AXButton",
            label: "Bold",
            bounds: ComputahRect(x: -1000, y: 200, width: 60, height: 24),
            verbs: ["press"]
        )
        let editorEl = ComputahElementSummary(
            elementID: 22,
            elementToken: "el-22-9f8e7d6c5b4a",
            role: "AXTextArea",
            label: "Document",
            bounds: ComputahRect(x: -1150, y: 260, width: 700, height: 420),
            flags: ["settable"],
            verbs: ["type", "set_value"]
        )
        let transform = CoordinateTransform(
            displayGeneration: 0,
            displayID: 2,
            primaryDisplayHeight: 1117,
            targetBoundsCG: winBounds,
            imagePixelSize: CGSize(width: 1440, height: 1080),
            backingScaleFactor: 2.0
        )
        let obs = Observation(
            frameID: 101,
            epoch: 0,
            displayGeneration: 0,
            windowID: 555,
            windowTitle: "Untitled.rtf",
            windowBoundsCG: winBounds,
            transform: transform,
            leaseID: "lease-textedit",
            leaseGeneration: 3,
            snapshotID: "snap-lease-textedit-g3-1",
            contentID: 0x1234,
            computahElements: [boldEl, editorEl],
            computahScaleX: 800.0 / 1440.0,
            computahScaleY: 600.0 / 1080.0,
            computahImageWidth: 1440,
            computahImageHeight: 1080
        )

        // 1. Click by element_token resolves exact element_id=14
        let clickElProp = ValidatedActionProposal(
            commandID: "cmd-el",
            toolCallID: "call-el",
            kind: .click,
            sourceObservation: obs,
            payload: CommandPayload(elementToken: "el-14-a1b2c3d4e5f6", targetLabel: "Bold"),
            targetPointCG: CGPoint(x: -970, y: 212),
            approvedByReview: nil
        )
        let clickElWire = try ComputahNDJSONWire.encodeActEnvelope(requestID: "req-1", proposal: clickElProp)
        let clickElObj = try XCTUnwrap(JSONSerialization.jsonObject(with: clickElWire) as? [String: Any])
        let clickElParams = try XCTUnwrap(clickElObj["params"] as? [String: Any])
        XCTAssertEqual(clickElParams["lease_id"] as? String, "lease-textedit")
        XCTAssertEqual(clickElParams["snapshot_id"] as? String, "snap-lease-textedit-g3-1")
        XCTAssertEqual(clickElParams["delivery_mode"] as? String, "background")
        XCTAssertEqual((clickElParams["generation"] as? NSNumber)?.uint64Value, 3)
        let clickElKind = try XCTUnwrap(clickElParams["kind"] as? [String: Any])
        let clickElTarget = try XCTUnwrap(clickElKind["target"] as? [String: Any])
        XCTAssertEqual(clickElTarget["kind"] as? String, "element")
        XCTAssertEqual((clickElTarget["element_id"] as? NSNumber)?.uint32Value, 14)
        XCTAssertEqual(clickElTarget["element_token"] as? String, "el-14-a1b2c3d4e5f6")

        // 2. Click by point on negative-X monitor converts CG desktop -> screenshot pixels [0..1440, 0..1080]
        // Normalized (0.5, 0.25) -> CG (-800, 300) -> screenshot pixels (720, 270)
        let cgPt = transform.normalizedToCGDesktop(CGPoint(x: 0.5, y: 0.25))
        XCTAssertEqual(cgPt.x, -800, accuracy: 0.001)
        XCTAssertEqual(cgPt.y, 300, accuracy: 0.001)
        let clickPtProp = ValidatedActionProposal(
            commandID: "cmd-pt",
            toolCallID: "call-pt",
            kind: .doubleClick,
            sourceObservation: obs,
            payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.25)]),
            targetPointCG: cgPt,
            approvedByReview: nil
        )
        let clickPtWire = try ComputahNDJSONWire.encodeActEnvelope(requestID: "req-2", proposal: clickPtProp)
        let clickPtObj = try XCTUnwrap(JSONSerialization.jsonObject(with: clickPtWire) as? [String: Any])
        let clickPtKind = try XCTUnwrap((clickPtObj["params"] as? [String: Any])?["kind"] as? [String: Any])
        XCTAssertEqual((clickPtKind["click_count"] as? NSNumber)?.intValue, 2)
        let clickPtTarget = try XCTUnwrap(clickPtKind["target"] as? [String: Any])
        XCTAssertEqual(clickPtTarget["kind"] as? String, "point")
        XCTAssertEqual(try XCTUnwrap((clickPtTarget["x"] as? NSNumber)?.doubleValue), 720.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap((clickPtTarget["y"] as? NSNumber)?.doubleValue), 270.0, accuracy: 0.01)

        // 3. TypeText names the field only when the action does (no `kind` wrapper!); a point inside one is only a point
        let typeProp = ValidatedActionProposal(
            commandID: "cmd-type",
            toolCallID: "call-type",
            kind: .text,
            sourceObservation: obs,
            payload: CommandPayload(text: "Hello computah", elementToken: "el-22-9f8e7d6c5b4a"),
            targetPointCG: CGPoint(x: -800, y: 400),
            approvedByReview: nil
        )
        let typeWire = try ComputahNDJSONWire.encodeActEnvelope(requestID: "req-3", proposal: typeProp)
        let typeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: typeWire) as? [String: Any])
        let typeKind = try XCTUnwrap((typeObj["params"] as? [String: Any])?["kind"] as? [String: Any])
        XCTAssertEqual(typeKind["action"] as? String, "type_text")
        XCTAssertEqual(typeKind["text"] as? String, "Hello computah")
        let typeTarget = try XCTUnwrap(typeKind["target"] as? [String: Any])
        XCTAssertNil(typeTarget["kind"]) // ElementTarget has no `kind` tag per protocol.rs
        XCTAssertEqual((typeTarget["element_id"] as? NSNumber)?.uint32Value, 22)
        XCTAssertEqual(typeTarget["element_token"] as? String, "el-22-9f8e7d6c5b4a")
        for token in [nil, "", "el-99-gone"] {
            let byPoint = ValidatedActionProposal(
                commandID: "cmd-type-pt", toolCallID: "call-type-pt", kind: .text, sourceObservation: obs,
                payload: CommandPayload(text: "Hello", elementToken: token),
                targetPointCG: CGPoint(x: -800, y: 400), approvedByReview: nil)
            XCTAssertNil(ComputahNDJSONWire.resolveElementTarget(proposal: byPoint), "\(token ?? "no token")")
        }
    }

    func testServerMessageAndActionEffectDecodingCoversConfirmedEventsAndRefusals() throws {
        // 1. Confirmed ActionReceipt with ValueReadback evidence
        let confirmedLine = """
        {"type":"result","request_id":"act-1","ok":true,"result":{"snapshot_id":"snap-1","lease_id":"lease-1","generation":2,"delivery_mode":"background","effect":"confirmed","evidence":[{"kind":"value_readback","element_id":14,"observed_value":"1"}],"non_replayable_id":"nr-lease-1-g2-9","elapsed_ms":18}}
        """
        let confirmedMsg = try ComputahNDJSONWire.decodeServerMessage(lineData: Data(confirmedLine.utf8))
        guard case .result(let reqID, let ok, let lineData, let err) = confirmedMsg else {
            return XCTFail("Expected result message")
        }
        XCTAssertEqual(reqID, "act-1")
        XCTAssertTrue(ok)
        XCTAssertNil(err)
        let receipt = try ComputahNDJSONWire.decodeResult(ComputahDriverActionReceipt.self, from: lineData)
        XCTAssertEqual(receipt.effect, .confirmed(evidenceCount: 1))
        XCTAssertNil(receipt.effect.refusalCode)

        // 2. Refused ActionReceipt (stale_snapshot) — note outer ok=true while effect="refused"!
        let refusedLine = """
        {"type":"result","request_id":"act-2","ok":true,"result":{"snapshot_id":"snap-old","lease_id":"lease-1","generation":2,"delivery_mode":"background","effect":"refused","code":"stale_snapshot","reason":"snapshot snap-old is stale; latest snapshot is snap-new","elapsed_ms":1}}
        """
        let refusedMsg = try ComputahNDJSONWire.decodeServerMessage(lineData: Data(refusedLine.utf8))
        guard case .result(_, true, let refusedData, nil) = refusedMsg else {
            return XCTFail("Expected refused act result")
        }
        let refusedReceipt = try ComputahNDJSONWire.decodeResult(ComputahDriverActionReceipt.self, from: refusedData)
        XCTAssertEqual(refusedReceipt.effect, .refused(code: "stale_snapshot", reason: "snapshot snap-old is stale; latest snapshot is snap-new"))
        XCTAssertEqual(refusedReceipt.effect.refusalCode, "stale_snapshot")

        // 3. Partial, Unverifiable (certain vs uncertain), and SuspectedNoop
        let partialJSON = """
        {"snapshot_id":"s","lease_id":"l","generation":1,"delivery_mode":"background","effect":"partial","delivered_count":3,"reason":"truncated","elapsed_ms":4}
        """
        let partial = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(partialJSON.utf8))
        XCTAssertEqual(partial.effect, .partial(deliveredCount: 3, reason: "truncated"))
        XCTAssertEqual(partial.effect.refusalCode, "partial_delivery")

        let unvUncertainJSON = """
        {"snapshot_id":"s","lease_id":"l","generation":1,"delivery_mode":"background","effect":"unverifiable","reason":"readback lost","delivery_uncertain":true,"elapsed_ms":4}
        """
        let unvUncertain = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(unvUncertainJSON.utf8))
        XCTAssertEqual(unvUncertain.effect.refusalCode, "delivery_uncertain")

        // 4. Async events and protocol_error
        let ev1 = try ComputahNDJSONWire.decodeServerMessage(
            lineData: Data("{\"type\":\"event\",\"event\":\"lease_stopped\",\"lease_id\":\"l-1\",\"reason\":\"user_escape\"}".utf8)
        )
        XCTAssertEqual(ev1, .event(.leaseStopped(leaseID: "l-1", reason: "user_escape")))

        let ev2 = try ComputahNDJSONWire.decodeServerMessage(
            lineData: Data("{\"type\":\"event\",\"event\":\"shutdown_ack\"}".utf8)
        )
        XCTAssertEqual(ev2, .event(.shutdownAck))

        let protoErr = try ComputahNDJSONWire.decodeServerMessage(
            lineData: Data("{\"type\":\"protocol_error\",\"message\":\"invalid json\"}".utf8)
        )
        XCTAssertEqual(protoErr, .protocolError(message: "invalid json"))
    }

    func testStaleSnapshotRefusalBothPreDispatchAndDriverSideAndInterleavedEvent() async throws {
        let transport = MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "unknown"
            let method = (req["method"] as? String) ?? ""
            if method == "act" {
                let params = req["params"] as? [String: Any]
                let snapID = (params?["snapshot_id"] as? String) ?? ""
                // Interleave an unrelated async event right before the result to test demuxing!
                let asyncEv: [String: Any] = [
                    "type": "event",
                    "event": "foreground_ended",
                    "lease_id": "other-lease",
                    "foreground_id": "fg-1",
                    "reason": "timeout"
                ]
                let result: [String: Any] = [
                    "type": "result",
                    "request_id": reqID,
                    "ok": true,
                    "result": [
                        "snapshot_id": snapID,
                        "lease_id": "lease-1",
                        "generation": 1,
                        "delivery_mode": "background",
                        "effect": "refused",
                        "code": "stale_snapshot",
                        "reason": "snapshot \(snapID) is stale; latest snapshot is snap-99",
                        "elapsed_ms": 1
                    ]
                ]
                return [asyncEv, result]
            }
            return [["type": "result", "request_id": reqID, "ok": true, "result": ["ok": true]]]
        }

        let client = ComputahProcessClient(transport: transport)
        let coord = LiveSessionCoordinator()
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let staleObs = Observation.fixture(frameID: 1, windowID: 50, title: "TextEdit", bounds: bounds,
                                           imageSize: bounds.size, primaryHeight: 1080, leaseID: "lease-1",
                                           snapshotID: "snap-1", contentID: 0xAA)
        let newerObs = Observation.fixture(frameID: 2, windowID: 50, title: "TextEdit", bounds: bounds,
                                           imageSize: bounds.size, primaryHeight: 1080, leaseID: "lease-1",
                                           snapshotID: "snap-2", contentID: 0xBB)
        coord.registerObservation(staleObs)
        coord.registerObservation(newerObs)

        let proposal = ValidatedActionProposal(
            commandID: "cmd-stale",
            toolCallID: "tool-stale",
            kind: .click,
            sourceObservation: staleObs,
            payload: CommandPayload(elementToken: "el-5-deadbeef0001", targetLabel: "Bold"),
            targetPointCG: CGPoint(x: 200, y: 200),
            approvedByReview: nil
        )

        // A. Pre-dispatch refusal when liveObservation has a newer snapshot_id -> never even touches transport!
        let preRefusal = await client.execute(proposal: proposal, liveObservation: newerObs, coordinator: coord)
        XCTAssertFalse(preRefusal.ok)
        XCTAssertEqual(preRefusal.refusalCode, "stale_snapshot")
        XCTAssertEqual(transport.sentRequests.count, 0)

        // B. Driver-side stale_snapshot refusal (e.g., snapshot evicted in Rust driver ring) + interleaved async event
        let receivedEvent = TestBox<ComputahAsyncEvent?>(nil)
        let evExp = expectation(description: "async event delivered")
        client.onAsyncEvent = { ev in
            receivedEvent.set(ev)
            evExp.fulfill()
        }

        let driverRefusal = await client.execute(proposal: proposal, liveObservation: staleObs, coordinator: coord)
        await fulfillment(of: [evExp], timeout: 2.0)

        XCTAssertEqual(receivedEvent.get(), .foregroundEnded(leaseID: "other-lease", foregroundID: "fg-1", reason: "timeout"))
        XCTAssertFalse(driverRefusal.ok)
        XCTAssertEqual(driverRefusal.refusalCode, "stale_snapshot")
        XCTAssertEqual(driverRefusal.effectKind, "refused")
        XCTAssertTrue(driverRefusal.message?.contains("snap-1 is stale") ?? false)
        // It never counted as done, so nothing may play it again on a new connection.
        coord.beginNewConnectionNamespace()
        XCTAssertEqual(coord.ingest(CommandUpdate(connectionNamespace: coord.connectionNamespace, sequenceID: 1, commandID: "cmd-stale",
                                                  op: .ready, kind: .click, sourceFrameID: 2)),
                       .rejected(commandID: "cmd-stale", reason: .unacknowledgedReconnectReplayBlocked))
        client.terminate()
    }

    func testBackgroundUnavailableEscalatesToBriefForegroundAndRestoresFocus() async throws {
        let transport = MockComputahNDJSONTransport { req in
            switch (req["method"] as? String) ?? "" {
            case "act":
                let mode = ((req["params"] as? [String: Any])?["delivery_mode"] as? String) ?? "background"
                if mode == "background" {
                    return FakeComputahRPC.ok(req, [
                        "snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                        "delivery_mode": "background", "effect": "refused",
                        "code": "background_unavailable", "reason": "window requires foreground", "elapsed_ms": 1
                    ])
                }
                return FakeComputahRPC.ok(req, [
                    "snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                    "delivery_mode": "foreground", "effect": "confirmed",
                    "evidence": [["kind": "focus_changed"]], "non_replayable_id": "nr-fg-1", "elapsed_ms": 5
                ])
            case "foreground": return FakeComputahRPC.ok(req, ["foreground_id": "fg-42", "lease_id": "lease-1", "active": true])
            case "end_foreground": return FakeComputahRPC.ok(req, ["ended": true, "lease_id": "lease-1"])
            default: return FakeComputahRPC.ok(req, ["ok": true])
            }
        }

        let client = ComputahProcessClient(transport: transport)
        let coord = LiveSessionCoordinator()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let obs = Observation.fixture(windowID: 99, title: "CanvasApp", bounds: bounds,
                                      imageSize: bounds.size, primaryHeight: 1080, leaseID: "lease-1", snapshotID: "snap-1")
        coord.registerObservation(obs)
        let prop = ValidatedActionProposal(
            commandID: "c-fg", toolCallID: "t-fg", kind: .click, sourceObservation: obs,
            payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)]),
            targetPointCG: CGPoint(x: 400, y: 300), approvedByReview: nil
        )

        let receipt = await client.execute(proposal: prop, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(receipt.ok)

        let methods = transport.sentRequests.compactMap { $0["method"] as? String }
        XCTAssertEqual(methods, ["act", "foreground", "act", "end_foreground"])
        let endParams = try XCTUnwrap(transport.sentRequests.last?["params"] as? [String: Any])
        XCTAssertEqual(endParams["foreground_id"] as? String, "fg-42")
        client.terminate()
    }

    func testRequestTimeoutFailsCleanlyWithoutHanging() async {
        let silentTransport = MockComputahNDJSONTransport { _ in [] }
        let client = ComputahProcessClient(transport: silentTransport)
        client.defaultTimeoutSeconds = 0.08
        do {
            let wire = try ComputahNDJSONWire.encodeEnvelope(requestID: "hang-1", method: "health")
            _ = try await client.sendRawRequest(requestID: "hang-1", wireData: wire, timeoutSeconds: 0.08)
            XCTFail("Expected timeout error")
        } catch let err as ComputahClientError {
            XCTAssertEqual(err, .timeout("hang-1"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        client.terminate()
    }

    /// Crashing the driver process must never respawn a zombie child via `emergencyStop`, and cancelling
    /// a foreground action must still send `end_foreground` while dropping cancelled pending writes.
    @MainActor
    func testDriverCrashNeverRespawnsAndCancelledForegroundStillReleasesLock() async throws {
        // 1. emergencyStop on a closed/crashed client must never call transport.start again.
        let crashTransport = MockComputahNDJSONTransport { req in
            switch (req["method"] as? String) ?? "" {
            case "health": return FakeComputahRPC.ok(req, FakeComputahRPC.health())
            case "displays": return FakeComputahRPC.ok(req, [FakeComputahRPC.display(1, CGRect(x: 0, y: 0, width: 1440, height: 900), main: true)])
            case "windows": return FakeComputahRPC.ok(req, [FakeComputahRPC.window(id: 10, pid: 101, title: "Notes", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), focused: true)])
            case "start": return FakeComputahRPC.ok(req, ["lease_id": "lease-10", "generation": 1, "window_id": 10, "delivery_mode": "background", "app": FakeComputahRPC.app(101)])
            default: return FakeComputahRPC.ok(req, [:])
            }
        }
        let client = ComputahProcessClient(transport: crashTransport)
        _ = try await client.healthReport()
        XCTAssertEqual(crashTransport.startCount, 1)
        crashTransport.simulateClose("exit 137")
        await client.emergencyStop(leaseID: "lease-10", reason: "paused")
        XCTAssertEqual(crashTransport.startCount, 1, "emergencyStop on a crashed client must never respawn a second child process")

        // 2. Cancelling a task inside runInForeground must still transmit end_foreground.
        let fgEntered = TestBox(false)
        let fgTransport = MockComputahNDJSONTransport { req in
            switch (req["method"] as? String) ?? "" {
            case "foreground":
                fgEntered.set(true)
                return FakeComputahRPC.ok(req, ["foreground_id": "fg-cancel-1", "lease_id": "lease-1", "active": true])
            case "act":
                // Hold the foreground act open so cancelling the outer Task cancels mid-action.
                return []
            case "end_foreground":
                return FakeComputahRPC.ok(req, ["lease_id": "lease-1", "ended": true])
            default:
                return FakeComputahRPC.ok(req, [:])
            }
        }
        let fgClient = ComputahProcessClient(transport: fgTransport)
        fgClient.foregroundPerAction = true
        let coord = LiveSessionCoordinator()
        let obs = Observation.fixture(windowID: 10, title: "Notes", bounds: CGRect(x: 0, y: 0, width: 800, height: 600), leaseID: "lease-1", snapshotID: "snap-1")
        coord.registerObservation(obs)
        var fgPayload = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])
        fgPayload.activateTarget = true
        let prop = ValidatedActionProposal(
            commandID: "c-fg", toolCallID: "t-fg", kind: .click, sourceObservation: obs,
            payload: fgPayload,
            targetPointCG: CGPoint(x: 400, y: 300), approvedByReview: nil
        )
        let task = Task { await fgClient.execute(proposal: prop, liveObservation: obs, coordinator: coord) }
        let entered = await waitUntil(2) { fgEntered.get() && fgTransport.sentRequests.contains { ($0["method"] as? String) == "act" } }
        XCTAssertTrue(entered)
        task.cancel()
        _ = await task.value
        let released = await waitUntil(2) { fgTransport.sentRequests.contains { ($0["method"] as? String) == "end_foreground" } }
        XCTAssertTrue(released, "cancelling a foreground action must still send end_foreground instead of leaking the HID lock")
        fgClient.terminate()

        // 2b. Crash mid-foreground action must NOT respawn a zombie driver for end_foreground or stopLease.
        let fgCrashTransport = MockComputahNDJSONTransport { req in
            switch req["method"] as? String {
            case "foreground":
                return FakeComputahRPC.ok(req, ["lease_id": "lease-1", "foreground_id": "fg-crash", "active": true, "max_duration_ms": 5000])
            case "act":
                return [] // hold until simulated crash
            default:
                return FakeComputahRPC.ok(req, [:])
            }
        }
        let fgCrashClient = ComputahProcessClient(transport: fgCrashTransport)
        fgCrashClient.foregroundPerAction = true
        let fgCrashTask = Task { await fgCrashClient.execute(proposal: prop, liveObservation: obs, coordinator: coord) }
        let actInFlight = await waitUntil(2) { fgCrashTransport.sentRequests.contains { ($0["method"] as? String) == "act" } }
        XCTAssertTrue(actInFlight)
        fgCrashTransport.simulateClose("crashed mid-foreground")
        _ = await fgCrashTask.value
        _ = try? await fgCrashClient.stopLease(leaseID: "lease-1")
        XCTAssertEqual(fgCrashTransport.startCount, 1, "end_foreground and stopLease after crash must never respawn the driver")
        fgCrashClient.terminate()

        // 3. Key run stops on delivery_uncertain and submitAfterTyping propagates uncertain Return.
        let actStep = TestBox(0)
        let chainTransport = MockComputahNDJSONTransport { req in
            guard (req["method"] as? String) == "act" else { return FakeComputahRPC.ok(req, [:]) }
            let n = actStep.mutate { $0 += 1; return $0 }
            let effect: [String: Any] = n == 2
                ? ["snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1, "delivery_mode": "background",
                   "effect": "unverifiable", "delivery_uncertain": true, "reason": "interrupted mid-key", "evidence": [], "elapsed_ms": 1]
                : ["snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1, "delivery_mode": "background",
                   "effect": "confirmed", "evidence": [], "elapsed_ms": 1]
            return FakeComputahRPC.ok(req, effect)
        }
        let chainClient = ComputahProcessClient(transport: chainTransport)
        chainClient.keyRunGapNS = 0
        let runProp = ValidatedActionProposal(
            commandID: "c-run", toolCallID: "t-run", kind: .hotkey, sourceObservation: obs,
            payload: CommandPayload(hotkeyChord: "left,down,right"), targetPointCG: nil, approvedByReview: nil
        )
        let runReceipt = await chainClient.execute(proposal: runProp, liveObservation: obs, coordinator: coord)
        XCTAssertFalse(runReceipt.ok)
        XCTAssertEqual(runReceipt.refusalCode, "delivery_uncertain")
        XCTAssertTrue(runReceipt.partialDelivery)
        XCTAssertEqual(actStep.get(), 2, "delivery_uncertain on key #2 must stop key #3 from firing")

        actStep.set(0)
        var subPayload = CommandPayload(text: "hello")
        subPayload.submitAfterTyping = true
        let submitProp = ValidatedActionProposal(
            commandID: "c-sub", toolCallID: "t-sub", kind: .text, sourceObservation: obs,
            payload: subPayload, targetPointCG: nil, approvedByReview: nil
        )
        let subReceipt = await chainClient.execute(proposal: submitProp, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(subReceipt.ok)
        XCTAssertTrue(subReceipt.deliveryUncertain, "uncertain Return after typing must not be masked as confirmed")
        XCTAssertEqual(subReceipt.typedTextCommitted, "hello")
        chainClient.terminate()
    }

    // MARK: - Multi-Monitor Desk Map, Rotated/Negative/Mixed-Scale Layouts & Reconfiguration Tests

    func testMultiMonitorDeskMapCollapsesMirrorsShowsNamesRotationScaleAndRelativePositions() {
        let laptop = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2.0, isMain: true),
            name: "Laptop", rotationDegrees: 0
        )
        let leftPortrait = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(x: -1440, y: -200, width: 1440, height: 2560), scale: 2.0, isMain: false),
            name: "Dell U2723QE", rotationDegrees: 90
        )
        let aboveExternal = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 3, bounds: ComputahRect(x: 0, y: -1080, width: 1920, height: 1080), scale: 1.0, isMain: false),
            name: "Studio Display", rotationDegrees: 0
        )
        let mirroredClone = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 4, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2.0, isMain: false),
            name: "Mirrored Projector", rotationDegrees: 0, mirrorsDisplayID: 1
        )

        let apps = [
            ComputahAppInfo(appID: "com.apple.TextEdit", name: "TextEdit", pid: 101),
            ComputahAppInfo(appID: "com.apple.Safari", name: "Safari", pid: 102),
            ComputahAppInfo(appID: "com.apple.Terminal", name: "Terminal", pid: 103)
        ]
        let windows = [
            ComputahWindowInfo(windowID: 501, pid: 101, title: "Draft.rtf", bounds: ComputahRect(x: 100, y: 120, width: 600, height: 500)),
            ComputahWindowInfo(windowID: 502, pid: 102, title: "Docs", bounds: ComputahRect(x: -1300, y: 100, width: 1200, height: 1600)),
            ComputahWindowInfo(windowID: 503, pid: 103, title: "OffSpaceShell", bounds: ComputahRect(x: 200, y: -900, width: 900, height: 600), offSpace: true),
            ComputahWindowInfo(windowID: 504, pid: 103, title: "Logs", bounds: ComputahRect(x: 200, y: -900, width: 900, height: 600))
        ]

        let map = ComputahDesktopContext.format(
            displays: [laptop.info, leftPortrait.info, aboveExternal.info, mirroredClone.info],
            descriptors: [laptop, leftPortrait, aboveExternal, mirroredClone],
            windows: windows,
            apps: apps,
            focusedWindowID: 501,
            shownDisplayID: 2,
            composerDisplayID: 1,
            cursorDisplayID: 2
        )

        XCTAssertTrue(map.contains("Display \"Laptop\""))
        XCTAssertTrue(map.contains("Display \"Dell U2723QE\""))
        XCTAssertTrue(map.contains("Display \"Studio Display\""))
        XCTAssertFalse(map.contains("Mirrored Projector"), "Mirrored display must be collapsed")
        XCTAssertTrue(map.contains("left of Laptop"))
        XCTAssertTrue(map.contains("above Laptop"))
        XCTAssertTrue(map.contains("rot=90°"))
        XCTAssertTrue(map.contains("1x"))
        XCTAssertTrue(map.contains("composer"))
        XCTAssertTrue(map.contains("cursor"))
        XCTAssertTrue(map.contains("Display \"Dell U2723QE\" [id=2, left of Laptop, rot=90°, 2x, cursor, shown]"), map)
        XCTAssertTrue(map.contains("TextEdit — \"Draft.rtf\" (focused)"))
        XCTAssertTrue(map.contains("Safari — \"Docs\""))
        XCTAssertTrue(map.contains("Terminal — \"Logs\""))
        XCTAssertFalse(map.contains("wid="), "Terra gets no window ids; it acts by pointing")
        XCTAssertFalse(map.contains("OffSpaceShell"), "Off-Space windows must be excluded")
        XCTAssertFalse(map.contains("-1440"), "Desk map must not expose raw global coordinates to Terra")

        // Verify mixed-scale cursor display lookup
        XCTAssertEqual(ComputahDesktopContext.displayID(containingCGPoint: CGPoint(x: -500, y: 400), displays: [laptop.info, leftPortrait.info, aboveExternal.info]), 2)
        XCTAssertEqual(ComputahDesktopContext.displayID(containingCGPoint: CGPoint(x: 400, y: -500), displays: [laptop.info, leftPortrait.info, aboveExternal.info]), 3)
    }

    // MARK: - Real Driver

    func testRealComputahBinaryHealthAndDisplaysOverStdioNDJSON() async throws {
        guard let bin = ComputahProcessClient.locateBinary() else {
            throw XCTSkip("the driver isn't built; scripts/check.py builds it")
        }
        let client = ComputahProcessClient(binaryURL: bin)
        defer { client.terminate() }

        let report = try await client.healthReport()
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.protocolVersion, 1)
        XCTAssertGreaterThan(report.pid, 0)

        let displays = try await client.listDisplays()
        XCTAssertFalse(displays.isEmpty)
        XCTAssertTrue(displays.contains(where: \.isMain))

        await client.shutdown()
    }

    /// When windows overlap, the driver sends the structured covering window ID on the refusal receipt;
    /// diagnostic strings are never regex-parsed for window IDs.
    func testCoveringWindowIsDecodedFromStructuredDriverReceipts() throws {
        let withID = #"{"snapshot_id":"s1","lease_id":"l1","generation":1,"delivery_mode":"background","effect":"refused","code":"covered_target","reason":"arbitrary human text","covering_window_id":10788}"#
        XCTAssertEqual(try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(withID.utf8)).effect.coveringWindowID, 10788)
        let withoutID = #"{"snapshot_id":"s1","lease_id":"l1","generation":1,"delivery_mode":"background","effect":"refused","code":"covered_target","reason":"covered by window Some((1, 8888))"}"#
        XCTAssertNil(try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(withoutID.utf8)).effect.coveringWindowID)
    }

    func testShutdownDeliversShutdownRPCBeforeTerminate() async throws {
        let transport = MockComputahNDJSONTransport { req in
            switch (req["method"] as? String) ?? "" {
            case "displays": return FakeComputahRPC.ok(req, [])
            case "shutdown": return FakeComputahRPC.ok(req, ["ok": true])
            default: return FakeComputahRPC.ok(req, ["ok": true])
            }
        }
        let client = ComputahProcessClient(transport: transport)
        _ = try await client.listDisplays()
        await client.shutdown()
        let methods = transport.sentRequests.compactMap { $0["method"] as? String }
        XCTAssertTrue(methods.contains("shutdown"), "shutdown() must transmit the shutdown RPC before terminating: \(methods)")
    }
}

/// The real pipe to a real process.
final class DriverConnectionTests: XCTestCase {
    /// Closing the connection while the driver is still talking, as at launch without a key, once ended the app.
    func testClosingAConnectionThatIsStillTalkingIsSafe() throws {
        for _ in 0..<20 {
            let transport = ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/usr/bin/yes")), heard = expectation(description: "heard")
            heard.assertForOverFulfill = false
            try transport.start(onLine: { _ in heard.fulfill() }, onClosed: { _ in XCTFail("closed on purpose") })
            wait(for: [heard], timeout: 5)
            transport.terminate()
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

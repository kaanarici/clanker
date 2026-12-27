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
        let transform = CoordinateTransform(
            displayGeneration: 0,
            displayID: 1,
            primaryDisplayHeight: 1080,
            targetBoundsCG: bounds,
            imagePixelSize: CGSize(width: 800, height: 600)
        )
        let staleObs = Observation(
            frameID: 1,
            epoch: 0,
            displayGeneration: 0,
            windowID: 50,
            windowTitle: "TextEdit",
            windowBoundsCG: bounds,
            transform: transform,
            leaseID: "lease-1",
            leaseGeneration: 1,
            snapshotID: "snap-1",
            contentID: 0xAA
        )
        let newerObs = Observation(
            frameID: 2,
            epoch: 0,
            displayGeneration: 0,
            windowID: 50,
            windowTitle: "TextEdit",
            windowBoundsCG: bounds,
            transform: transform,
            leaseID: "lease-1",
            leaseGeneration: 1,
            snapshotID: "snap-2",
            contentID: 0xBB
        )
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

    // MARK: - Screen-First Live Loop

    /// A scripted `computah` driver with fixed displays and windows. Each window gets its own lease;
    /// observe reports the window's bounds at `scale` screenshot pixels per point.
    private func scriptedDriver(displays: [[String: Any]], windows: [[String: Any]], scale: Double = 1.0) -> MockComputahNDJSONTransport {
        nonisolated(unsafe) let displays = displays, windows = windows
        return FakeComputahRPC.scriptedDriver(displays: { displays }, windows: { windows }, scale: scale)
    }

    private func display(_ id: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double, main: Bool = false) -> [String: Any] {
        ["display_id": id, "bounds": ["x": x, "y": y, "width": w, "height": h],
         "visible_bounds": ["x": x, "y": y, "width": w, "height": h], "scale": 2.0, "is_main": main]
    }

    private func window(_ id: Int, pid: Int, _ title: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, layer: Int = 0) -> [String: Any] {
        ["window_id": id, "pid": pid, "title": title, "bounds": ["x": x, "y": y, "width": w, "height": h],
         "focused": false, "selectable": true, "minimized": false, "on_screen": true, "layer": layer]
    }

    /// Waits until the prompt's turn (with its screenshot and desk map) has gone out to the model socket.
    private func waitForTurn(_ ws: MockLiveWebSocketTransport) async {
        let sent = await waitUntil(3) {
            ws.sentJSONObjects().contains { (($0["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]) != nil }
        }
        XCTAssertTrue(sent, "the turn never reached the model socket")
    }

    private func actRequests(_ t: MockComputahNDJSONTransport) -> [[String: Any]] {
        t.sentRequests.filter { ($0["method"] as? String) == "act" }.compactMap { $0["params"] as? [String: Any] }
    }

    /// Starts a live controller on the scripted driver; screenshots come from each display's bounds.
    @MainActor
    private func liveController(_ driver: MockComputahNDJSONTransport, composer: UInt32) async throws -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))))
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.displayForNewTask = { composer }
        ctrl.displayScreenshotProvider = { id in (jpeg, 1440, 900, CGRect(x: Int(id) * 10_000, y: 0, width: 1, height: 1)) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: driver))
        XCTAssertTrue(ctrl.isLiveCapture)
        try await adapter.ensureConnected()
        return (ctrl, adapter, mockWS)
    }

    @MainActor
    func testLiveTaskSeesTheComposerDisplayAndClicksTheWindowUnderThePoint() async throws {
        let driver = scriptedDriver(
            displays: [display(1, 0, 0, 1728, 1117, main: true), display(2, -1440, 0, 1440, 900)],
            windows: [window(777, pid: 888, "Untitled.rtf", -1200, 120, 720, 540)],
            scale: 0.5
        )
        let (ctrl, adapter, mockWS) = try await liveController(driver, composer: 2)
        // Fixed names: the real machine's displays (which may mirror these ids) must not leak in.
        ctrl.displayDescriptorsOverride = [
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2, isMain: true), name: "Laptop"),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(x: -1440, y: 0, width: 1440, height: 900), scale: 2, isMain: false), name: "Left")
        ]

        ctrl.submitOrSteerPrompt("Click Bold")
        await waitForTurn(mockWS)

        // Terra gets the composer's display, a desk map, and no frame ids.
        let turn = try XCTUnwrap(mockWS.sentJSONObjects().last)
        let content = try XCTUnwrap((turn["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains("id=2") && text.contains("shown"), text)
        XCTAssertTrue(text.contains("App888 — \"Untitled.rtf\""), text)
        XCTAssertFalse(text.contains("frame"), text)
        XCTAssertTrue(content.contains { ($0["type"] as? String) == "input_image" })
        XCTAssertEqual(ctrl.shownDisplayID, 2)

        // A click at (0.25, 0.2022) of display 2 is (-1080, 182): inside window 777.
        let receipt = expectation(description: "receipt")
        ctrl.onActionReceipt = { if $0.ok { receipt.fulfill() } }
        adapter.playReply("resp_click", [("call_bold", "click", ["x": 0.25, "y": 182.0 / 900.0])])
        await fulfillment(of: [receipt], timeout: 3.0)
        let boldAnswered = await waitUntil(3) { answered(mockWS, "call_bold") }
        XCTAssertTrue(boldAnswered)

        let snap = ctrl.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds() + 2.0, reduceMotion: true)
        XCTAssertEqual(snap.cursor.positionCG.x, -1080, accuracy: 1.0)
        XCTAssertEqual(snap.cursor.positionCG.y, 182, accuracy: 1.0)

        let act = try XCTUnwrap(actRequests(driver).first)
        XCTAssertEqual(act["lease_id"] as? String, "lease-777")
        let target = try XCTUnwrap((act["kind"] as? [String: Any])?["target"] as? [String: Any])
        XCTAssertEqual(target["kind"] as? String, "point")
        XCTAssertEqual(target["x"] as? Double ?? 0, 240, accuracy: 0.5) // (-1080 - -1200) / 0.5
        XCTAssertEqual(target["y"] as? Double ?? 0, 124, accuracy: 0.5) // (182 - 120) / 0.5

        // The foreground lock is taken for this action only and released.
        let methods = driver.sentRequests.compactMap { $0["method"] as? String }
        XCTAssertEqual(methods.filter { $0 == "foreground" }.count, methods.filter { $0 == "end_foreground" }.count)

        // The result goes back with a fresh screenshot.
        let out = try XCTUnwrap((mockWS.sentJSONObjects().last?["input"] as? [[String: Any]])?.first)
        XCTAssertEqual(out["call_id"] as? String, "call_bold")
        XCTAssertTrue(((out["output"] as? [[String: Any]]) ?? []).contains { ($0["type"] as? String) == "input_image" })

        // Stop releases the cached lease.
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let stopped = await waitUntil(3) { driver.sentRequests.contains { ($0["method"] as? String) == "stop" } }
        XCTAssertTrue(stopped)
        let stop = try XCTUnwrap(driver.sentRequests.first { ($0["method"] as? String) == "stop" })
        XCTAssertEqual((stop["params"] as? [String: Any])?["lease_id"] as? String, "lease-777")
        await ctrl.stopLiveSession()
        await adapter.disconnect()
    }

    @MainActor
    func testWindowUnderPointPrefersFloatingWindowsAndKeysGoToTheFocusedApp() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        // The driver lists standard windows front to back, then floating ones.
        let windows = [
            ComputahWindowInfo(windowID: 1, pid: 300, title: "Doc", bounds: ComputahRect(x: 0, y: 0, width: 800, height: 600), focused: true),
            ComputahWindowInfo(windowID: 2, pid: 301, title: "Behind", bounds: ComputahRect(x: 0, y: 0, width: 900, height: 700)),
            ComputahWindowInfo(windowID: 3, pid: 302, title: "Palette", bounds: ComputahRect(x: 100, y: 100, width: 200, height: 200), layer: 3),
            ComputahWindowInfo(windowID: 4, pid: 303, title: "Minimized", bounds: ComputahRect(x: 0, y: 0, width: 900, height: 700), minimized: true)
        ]
        XCTAssertEqual(ctrl.topmostWindow(at: CGPoint(x: 150, y: 150), in: windows)?.windowID, 3)
        XCTAssertEqual(ctrl.topmostWindow(at: CGPoint(x: 500, y: 500), in: windows)?.windowID, 1)
        XCTAssertEqual(ctrl.topmostWindow(at: CGPoint(x: 850, y: 650), in: windows)?.windowID, 2)
        XCTAssertNil(ctrl.topmostWindow(at: CGPoint(x: 2000, y: 2000), in: windows))
        XCTAssertEqual(ctrl.focusedWindow(in: windows)?.windowID, 1)
    }

    /// Our composer and overlays stay hidden from Terra; practice windows the app marks stay visible and clickable.
    @MainActor
    func testOwnWindowsAreHiddenExceptPracticeSurfaces() async throws {
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        let driver = scriptedDriver(
            displays: [display(1, 0, 0, 1728, 1117, main: true)],
            windows: [
                window(901, pid: me, "Composer", 400, 20, 600, 80, layer: 3),
                window(902, pid: me, "Practice", 100, 100, 900, 600),
                window(903, pid: 444, "Notes", 0, 0, 1700, 1000)
            ]
        )
        let (ctrl, adapter, mockWS) = try await liveController(driver, composer: 1)
        ctrl.agentVisibleOwnWindowNumbers = { [902] }
        ctrl.submitOrSteerPrompt("Try the practice window")
        await waitForTurn(mockWS)

        let text = try XCTUnwrap(((mockWS.sentJSONObjects().last?["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertTrue(text.contains("\"Practice\""), text)
        XCTAssertFalse(text.contains("Composer"), text)

        // A click on the composer passes through to the window below it; a click on practice lands on practice.
        func click(_ id: String, _ x: Double, _ y: Double) async {
            let done = expectation(description: id)
            ctrl.onActionReceipt = { if $0.toolCallID == id { done.fulfill() } }
            adapter.playReply("resp_\(id)", [(id, "click", ["x": x, "y": y])])
            await fulfillment(of: [done], timeout: 3.0)
            // The receipt comes before the click's screenshot goes back; the model's next reply only exists after it.
            let doneAns = await waitUntil(3) { answered(mockWS, id) }
            XCTAssertTrue(doneAns)
        }
        await click("on_composer", 700.0 / 1728, 50.0 / 1117)
        XCTAssertEqual(actRequests(driver).last?["lease_id"] as? String, "lease-903")
        await click("on_practice", 500.0 / 1728, 400.0 / 1117)
        XCTAssertEqual(actRequests(driver).last?["lease_id"] as? String, "lease-902", "\(actRequests(driver).map { "\($0["lease_id"] ?? "") \(($0["kind"] as? [String: Any])?["action"] ?? "")" })")
        await ctrl.stopLiveSession()
        await adapter.disconnect()
    }

    /// An app action Terra issues in the same reply as a confirm waits for it, and is refused if it isn't approved.
    @MainActor
    func testActionsQueuedBehindADeclinedConfirmAreRefused() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.defaultConfirmDurationMS = 200
        try await adapter.ensureConnected()
        await startTask(ctrl, "Send it", on: mockWS)

        adapter.playReply("resp_send", [
            ("c_confirm", "confirm", ["label": "Send email", "x": 0.5, "y": 0.5]),
            ("c_send", "click", ["x": 0.9, "y": 0.1])
        ])
        let waiting1 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting1)
        XCTAssertTrue(ctrl.fixtureDriver.executedToolCallIDs.isEmpty, "the click waits for the confirm")
        let send1Done = await waitUntil(3) { answered(mockWS, "c_send") }
        XCTAssertTrue(send1Done)

        XCTAssertTrue(ctrl.fixtureDriver.executedToolCallIDs.isEmpty, "timeout cancels; the queued click never runs")
        let outputs = try XCTUnwrap(mockWS.sentJSONObjects().last?["input"] as? [[String: Any]])
        XCTAssertEqual(outputs.compactMap { $0["call_id"] as? String }, ["c_confirm", "c_send"])
        XCTAssertTrue((outputs[0]["output"] as? String ?? "").contains("\"outcome\":\"timeout\""))
        XCTAssertTrue((outputs[1]["output"] as? String ?? "").contains("not_confirmed"))

        // Approved with Tab: the queued click runs.
        ctrl.defaultConfirmDurationMS = 2_000
        adapter.playReply("resp_send2", [
            ("c_confirm2", "confirm", ["label": "Send email"]),
            ("c_send2", "click", ["x": 0.9, "y": 0.1])
        ])
        let waiting2 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting2)
        XCTAssertTrue(ctrl.handleConfirmTabKey())
        let send2Done = await waitUntil(3) { answered(mockWS, "c_send2") }
        XCTAssertTrue(send2Done)
        XCTAssertEqual(ctrl.fixtureDriver.executedToolCallIDs, ["c_send2"])
        let approved = try XCTUnwrap(mockWS.sentJSONObjects().last?["input"] as? [[String: Any]])
        XCTAssertTrue((approved[0]["output"] as? String ?? "").contains("\"approved\":true"))
        await adapter.disconnect()
    }

    func testBackgroundUnavailableEscalatesToBriefForegroundAndRestoresFocus() async throws {
        let transport = MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let method = (req["method"] as? String) ?? ""
            switch method {
            case "act":
                let params = req["params"] as? [String: Any]
                let mode = (params?["delivery_mode"] as? String) ?? "background"
                if mode == "background" {
                    return [[
                        "type": "result", "request_id": reqID, "ok": true,
                        "result": [
                            "snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                            "delivery_mode": "background", "effect": "refused",
                            "code": "background_unavailable", "reason": "window requires foreground", "elapsed_ms": 1
                        ]
                    ]]
                }
                return [[
                    "type": "result", "request_id": reqID, "ok": true,
                    "result": [
                        "snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                        "delivery_mode": "foreground", "effect": "confirmed",
                        "evidence": [["kind": "focus_changed"]], "non_replayable_id": "nr-fg-1", "elapsed_ms": 5
                    ]
                ]]
            case "foreground":
                return [[
                    "type": "result", "request_id": reqID, "ok": true,
                    "result": ["foreground_id": "fg-42", "lease_id": "lease-1", "active": true]
                ]]
            case "end_foreground":
                return [[
                    "type": "result", "request_id": reqID, "ok": true,
                    "result": ["ended": true, "lease_id": "lease-1"]
                ]]
            default:
                return [["type": "result", "request_id": reqID, "ok": true, "result": ["ok": true]]]
            }
        }

        let client = ComputahProcessClient(transport: transport)
        let coord = LiveSessionCoordinator()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 99, windowTitle: "CanvasApp",
            windowBoundsCG: bounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 1080, targetBoundsCG: bounds, imagePixelSize: CGSize(width: 800, height: 600)),
            leaseID: "lease-1", leaseGeneration: 1, snapshotID: "snap-1", contentID: 1
        )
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

    @MainActor
    func testSetAPIKeyRebuildsLiveAdapterWithBudgetAndDisconnectsPrevious() async {
        let budgetFile = FileManager.default.temporaryDirectory.appendingPathComponent("computah-setkey-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: budgetFile) }
        let budget = LiveBudget(capUSD: 5.0, fileURL: budgetFile)
        let initialAdapter = RehearsalScriptAdapter()
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: initialAdapter, budget: budget)

        // Setting a blank key clears network mode without crashing
        ctrl.setAPIKey("   ")
        XCTAssertFalse(ctrl.preferences.model.allowNetworkTransmission)
        guard let rebuilt = ctrl.modelAdapter as? OpenAIResponsesWebSocketAdapter else {
            return XCTFail("Expected OpenAIResponsesWebSocketAdapter after setAPIKey")
        }
        XCTAssertTrue(rebuilt.budget === budget, "Existing LiveBudget must be preserved across setAPIKey")

        // Setting a non-empty key enables network transmission on a fresh live adapter
        ctrl.setAPIKey("sk-test-placeholder")
        XCTAssertTrue(ctrl.preferences.model.allowNetworkTransmission)
        guard let liveAdapter = ctrl.modelAdapter as? OpenAIResponsesWebSocketAdapter else {
            return XCTFail("Expected live OpenAIResponsesWebSocketAdapter")
        }
        XCTAssertFalse(liveAdapter === rebuilt, "setAPIKey must rebuild a new adapter instance")
        XCTAssertTrue(liveAdapter.budget === budget)
        await ctrl.stopLiveSession()
    }

    // MARK: - Confirm (Timeout Cancels; Click, Tab or Voice Approve; Esc, Stop or Tool Cancel)

    @MainActor
    func testConfirmTimeoutCancelsApproveViaClickTabVoiceAndCancelViaEscStopAndTool() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.defaultConfirmDurationMS = 220
        try await adapter.ensureConnected()

        func latestToolOutput(forCallID callID: String) -> String? {
            for msg in mockWS.sentJSONObjects().reversed() {
                for item in (msg["input"] as? [[String: Any]]) ?? [] where (item["call_id"] as? String) == callID {
                    return item["output"] as? String
                }
            }
            return nil
        }

        // 1. Timeout cancels and tells Terra.
        await startTask(ctrl, "Confirm before sending", on: mockWS)
        adapter.playReply("r1", [("c_timeout", "confirm", ["label": "Send email", "x": 0.5, "y": 0.5])])
        let timedOut = await waitUntil(3) { latestToolOutput(forCallID: "c_timeout") != nil }
        XCTAssertTrue(timedOut)
        let outTimeout = try XCTUnwrap(latestToolOutput(forCallID: "c_timeout"))
        XCTAssertTrue(outTimeout.contains("\"outcome\":\"timeout\"") && outTimeout.contains("\"approved\":false"), outTimeout)

        // 2. A click near the target approves; a far one doesn't.
        ctrl.defaultConfirmDurationMS = 2_000
        adapter.playReply("r2", [("c_click_ok", "confirm", ["label": "Click to confirm", "x": 0.5, "y": 0.5])])
        let active2 = await waitUntil(3) { ctrl.activeConfirm != nil }
        XCTAssertTrue(active2)
        let targetCG = try XCTUnwrap(ctrl.activeConfirm?.anchorCG)
        XCTAssertFalse(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 300, y: targetCG.y + 300)))
        XCTAssertTrue(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 20, y: targetCG.y - 15)))
        let clickAnswered = await waitUntil(3) { latestToolOutput(forCallID: "c_click_ok") != nil }
        XCTAssertTrue(clickAnswered)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_click_ok")).contains("\"approved\":true"))

        // 3. A spoken "yes" approves.
        adapter.playReply("r3", [("c_voice_ok", "confirm", ["label": "Post message"])])
        let waiting3 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting3)
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "utt-yes", text: "yes", words: [], isFinal: true,
                                                       speechOnsetNS: LiveClock.monotonicNanoseconds(), completedNS: LiveClock.monotonicNanoseconds()))
        let voiceAnswered = await waitUntil(3) { latestToolOutput(forCallID: "c_voice_ok") != nil }
        XCTAssertTrue(voiceAnswered)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_voice_ok")).contains("\"approved\":true"))

        // 4. cancel_confirm withdraws a waiting confirm.
        adapter.playReply("r4", [("c_tool_cancel", "confirm", ["label": "Purchase"])])
        let waiting4 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting4)
        adapter.playReply("r5", [("c_do_cancel", "cancel_confirm", [:])])
        let cancelAnswered = await waitUntil(3) { latestToolOutput(forCallID: "c_tool_cancel") != nil }
        XCTAssertTrue(cancelAnswered)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_tool_cancel")).contains("\"outcome\":\"cancelled\""))

        // 5. Esc cancels and pauses.
        adapter.playReply("r6", [("c_esc", "confirm", ["label": "Purchase now"])])
        let waiting5 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting5)
        ctrl.triggerPhysicalTakeover(reason: .escapeKey)
        let paused = await waitUntil(3) { !ctrl.hasWaitingConfirm && ctrl.haltState == .pausedByTakeover }
        XCTAssertTrue(paused)
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)

        // 6. Stop cancels and silences everything.
        await startTask(ctrl, "Confirm purchase", on: mockWS)
        adapter.playReply("r7", [("c_stop", "confirm", ["label": "Wire funds"])])
        let waiting6 = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(waiting6)
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let sentAtStop = mockWS.sentJSONObjects().count
        let stopped6 = await waitUntil(3) { !ctrl.hasWaitingConfirm && ctrl.haltState == .stopped }
        XCTAssertTrue(stopped6)
        try await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertFalse(ctrl.hasWaitingConfirm)
        XCTAssertEqual(ctrl.haltState, .stopped)
        XCTAssertEqual(mockWS.sentJSONObjects().count, sentAtStop, "Stop must silence all further WebSocket sends")
        await adapter.disconnect()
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

import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore

// MARK: - Deterministic In-Memory NDJSON Transport for Offline Computah Protocol Tests

final class MockComputahNDJSONTransport: ComputahNDJSONTransport, @unchecked Sendable {
    private let lock = NSLock()
    public var isAvailable: Bool = true
    public var description: String = "mock-computah-ndjson"

    private var onLine: (@Sendable (Data) -> Void)?
    private var onClosed: (@Sendable (String) -> Void)?
    private var handler: (@Sendable ([String: Any]) -> [[String: Any]])?
    public private(set) var sentRequests: [[String: Any]] = []
    public private(set) var terminated: Bool = false

    public init(handler: @escaping @Sendable ([String: Any]) -> [[String: Any]]) {
        self.handler = handler
    }

    public func start(
        onLine: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (String) -> Void
    ) throws {
        lock.lock()
        self.onLine = onLine
        self.onClosed = onClosed
        lock.unlock()
    }

    public func writeLine(_ data: Data) throws {
        guard data.last == 0x0A else {
            throw ComputahClientError.protocolError("Outgoing NDJSON line missing trailing newline")
        }
        let lineData = data.dropLast()
        guard let obj = try JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] else {
            throw ComputahClientError.protocolError("Outgoing NDJSON line is not a JSON object")
        }
        let (cb, respHandler) = lock.withLock { () -> ((@Sendable (Data) -> Void)?, (@Sendable ([String: Any]) -> [[String: Any]])?) in
            sentRequests.append(obj)
            return (onLine, handler)
        }
        guard let cb, let respHandler else { return }
        let replies = respHandler(obj)
        DispatchQueue.global(qos: .userInitiated).async {
            for reply in replies {
                if let encoded = try? JSONSerialization.data(withJSONObject: reply) {
                    cb(encoded)
                }
            }
        }
    }

    public func terminate() {
        let closed = lock.withLock { () -> (@Sendable (String) -> Void)? in
            terminated = true
            return onClosed
        }
        closed?("mock terminated")
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

extension OpenAIResponsesWebSocketAdapter {
    /// Plays one Terra reply: the response starts, each call streams its arguments, then the response ends.
    func playReply(_ responseID: String, _ calls: [(id: String, name: String, args: [String: Any])], complete: Bool = true) {
        func send(_ obj: [String: Any]) {
            handleServerEventJSON(String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!)
        }
        send(["type": "response.created", "response": ["id": responseID]])
        for call in calls {
            send(["type": "response.output_item.added", "item": ["id": "item_\(call.id)", "type": "function_call", "call_id": call.id, "name": call.name]])
            let args = String(data: try! JSONSerialization.data(withJSONObject: inScreenshotPixels(call.args)), encoding: .utf8)!
            send(["type": "response.function_call_arguments.done", "item_id": "item_\(call.id)", "arguments": args])
        }
        if complete { send(["type": "response.completed", "response": ["id": responseID]]) }
    }

    /// Tests give positions as fractions of the screen; the model gives pixels of the screenshot it was sent.
    func inScreenshotPixels(_ args: [String: Any]) -> [String: Any] {
        guard stream.pixels, let size = active.obs?.transform.imagePixelSize else { return args }
        func scale(_ v: Any, _ by: CGFloat) -> Any { (v as? NSNumber).map { $0.doubleValue * Double(by) } ?? v }
        var out = args
        for (key, by) in [("x", size.width), ("to_x", size.width), ("y", size.height), ("to_y", size.height)] where out[key] != nil {
            out[key] = scale(out[key]!, by)
        }
        if let strokes = args["strokes"] as? [[String: Any]] {
            out["strokes"] = strokes.map { stroke in
                var stroke = stroke
                if let points = stroke["points"] as? [[Double]] { stroke["points"] = points.map { [$0[0] * size.width, $0[1] * size.height] } }
                return stroke
            }
        }
        return out
    }
}

final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func mutate<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

// MARK: - Offline Protocol, Stale-Snapshot, Multi-Monitor & Live-Session Tests

final class ComputahDriverTests: XCTestCase {
    private func makeTestJPEGDataURL(width: Int = 120, height: Int = 80, seed: UInt8 = 7) throws -> String {
        let img = try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: width, height: height, seed: seed))
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: img, maxSide: 256, quality: 0.75))
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    func testWindowIDWireDecodesIntegerAndLargeDecimalStringAndEncodesRoundTrip() throws {
        let smallJSON = """
        {"window_id":41,"pid":42,"title":"Doc","bounds":{"x":0,"y":0,"width":400,"height":300},"focused":true,"selectable":true,"minimized":false,"on_screen":true,"layer":0}
        """
        let small = try JSONDecoder().decode(ComputahWindowInfo.self, from: Data(smallJSON.utf8))
        XCTAssertEqual(small.windowID, 41)
        XCTAssertFalse(small.offSpace)

        let hugeJSON = """
        {"window_id":"18446744073709551615","pid":42,"title":"Huge","bounds":{"x":-1200,"y":100,"width":800,"height":600},"focused":false,"selectable":true,"minimized":false,"off_space":true,"on_screen":true,"layer":0}
        """
        let huge = try JSONDecoder().decode(ComputahWindowInfo.self, from: Data(hugeJSON.utf8))
        XCTAssertEqual(huge.windowID, UInt64.max)
        XCTAssertTrue(huge.offSpace)

        // Verify start request encodes large window_id as decimal string and small as number
        let smallStart = try ComputahNDJSONWire.encodeStartEnvelope(
            requestID: "s-1",
            request: ComputahStartRequest(pid: 42, windowID: 41)
        )
        let smallObj = try XCTUnwrap(JSONSerialization.jsonObject(with: smallStart) as? [String: Any])
        XCTAssertEqual(((smallObj["params"] as? [String: Any])?["window_id"] as? NSNumber)?.uint64Value, 41)

        let hugeStart = try ComputahNDJSONWire.encodeStartEnvelope(
            requestID: "s-2",
            request: ComputahStartRequest(pid: 42, windowID: UInt64.max)
        )
        let hugeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: hugeStart) as? [String: Any])
        XCTAssertEqual((hugeObj["params"] as? [String: Any])?["window_id"] as? String, "18446744073709551615")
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
            regionRevision: 1,
            targetRegionHash: 0x1234,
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
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
            payload: CommandPayload(elementToken: "el-14-a1b2c3d4e5f6", targetLabel: "Bold"),
            targetPointCG: CGPoint(x: -970, y: 212),
            approvedByReview: nil
        )
        let clickElWire = try ComputahNDJSONWire.encodeActEnvelope(requestID: "req-1", proposal: clickElProp)
        let clickElObj = try XCTUnwrap(JSONSerialization.jsonObject(with: clickElWire) as? [String: Any])
        let clickElParams = try XCTUnwrap(clickElObj["params"] as? [String: Any])
        XCTAssertEqual(clickElParams["lease_id"] as? String, "lease-textedit")
        XCTAssertEqual(clickElParams["snapshot_id"] as? String, "snap-lease-textedit-g3-1")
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
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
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
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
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
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(), payload: CommandPayload(text: "Hello", elementToken: token),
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
        guard case .result(let reqID, let ok, let resultData, let err) = confirmedMsg else {
            return XCTFail("Expected result message")
        }
        XCTAssertEqual(reqID, "act-1")
        XCTAssertTrue(ok)
        XCTAssertNil(err)
        let receipt = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: try XCTUnwrap(resultData))
        XCTAssertEqual(receipt.effect, .confirmed(evidenceCount: 1))
        XCTAssertTrue(receipt.effect.isAccepted)
        XCTAssertEqual(receipt.nonReplayableID, "nr-lease-1-g2-9")

        // 2. Refused ActionReceipt (stale_snapshot) — note outer ok=true while effect="refused"!
        let refusedLine = """
        {"type":"result","request_id":"act-2","ok":true,"result":{"snapshot_id":"snap-old","lease_id":"lease-1","generation":2,"delivery_mode":"background","effect":"refused","code":"stale_snapshot","reason":"snapshot snap-old is stale; latest snapshot is snap-new","elapsed_ms":1}}
        """
        let refusedMsg = try ComputahNDJSONWire.decodeServerMessage(lineData: Data(refusedLine.utf8))
        guard case .result(_, true, let refusedData, nil) = refusedMsg else {
            return XCTFail("Expected refused act result")
        }
        let refusedReceipt = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: try XCTUnwrap(refusedData))
        XCTAssertEqual(refusedReceipt.effect, .refused(code: "stale_snapshot", reason: "snapshot snap-old is stale; latest snapshot is snap-new"))
        XCTAssertFalse(refusedReceipt.effect.isAccepted)
        XCTAssertEqual(refusedReceipt.effect.refusalCode, "stale_snapshot")

        // 3. Partial, Unverifiable (certain vs uncertain), and SuspectedNoop
        let partialJSON = """
        {"snapshot_id":"s","lease_id":"l","generation":1,"delivery_mode":"background","effect":"partial","delivered_count":3,"reason":"truncated","elapsed_ms":4}
        """
        let partial = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(partialJSON.utf8))
        XCTAssertEqual(partial.effect, .partial(deliveredCount: 3, reason: "truncated"))
        XCTAssertFalse(partial.effect.isAccepted)

        let unvUncertainJSON = """
        {"snapshot_id":"s","lease_id":"l","generation":1,"delivery_mode":"background","effect":"unverifiable","reason":"readback lost","delivery_uncertain":true,"elapsed_ms":4}
        """
        let unvUncertain = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(unvUncertainJSON.utf8))
        XCTAssertFalse(unvUncertain.effect.isAccepted)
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
            regionRevision: 1,
            targetRegionHash: 0xAA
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
            regionRevision: 2,
            targetRegionHash: 0xBB
        )
        coord.registerObservation(staleObs)
        coord.registerObservation(newerObs)

        let proposal = ValidatedActionProposal(
            commandID: "cmd-stale",
            toolCallID: "tool-stale",
            kind: .click,
            sourceObservation: staleObs,
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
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
        XCTAssertEqual(coord.telemetry.executedActions, 0)
        client.terminate()
    }

    // MARK: - Screen-First Live Loop

    /// A scripted `computah` driver with fixed displays and windows. Each window gets its own lease;
    /// observe reports the window's bounds at `scale` screenshot pixels per point.
    private func scriptedDriver(displays: [[String: Any]], windows: [[String: Any]], scale: Double = 1.0) -> MockComputahNDJSONTransport {
        let observeCount = TestBox<Int>(0)
        return MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let params = (req["params"] as? [String: Any]) ?? [:]
            func ok(_ result: Any) -> [[String: Any]] { [["type": "result", "request_id": reqID, "ok": true, "result": result]] }
            let wid = (params["window_id"] as? NSNumber)?.uint64Value ?? 0
            let window = windows.first { ($0["window_id"] as? NSNumber)?.uint64Value == wid }
            let leaseID = (params["lease_id"] as? String) ?? "lease-\(wid)"
            switch (req["method"] as? String) ?? "" {
            case "health":
                return ok(["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                           "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                           "screen_locked": false, "secure_input_active": false, "responsible_self": false]])
            case "displays":
                return ok(displays)
            case "apps":
                let pids = Set(windows.compactMap { ($0["pid"] as? NSNumber)?.uint32Value })
                return ok(pids.map { ["app_id": "app.\($0)", "name": "App\($0)", "pid": $0, "active": true, "hidden": false] })
            case "windows":
                return ok(windows)
            case "start":
                let pid = (params["pid"] as? NSNumber)?.uint32Value ?? 0
                return ok(["lease_id": "lease-\(wid)", "generation": 1, "window_id": wid, "delivery_mode": "background",
                           "app": ["app_id": "app.\(pid)", "name": "App\(pid)", "pid": pid, "active": true, "hidden": false]])
            case "observe":
                let n = observeCount.mutate { n -> Int in n += 1; return n }
                let bounds = window?["bounds"] ?? ["x": 0.0, "y": 0.0, "width": 10.0, "height": 10.0]
                return ok(["snapshot_id": "snap-\(wid)-\(n)", "lease_id": leaseID, "generation": 1, "window_id": wid,
                           "title": window?["title"] ?? "", "bounds": bounds, "scale_x": scale, "scale_y": scale,
                           "root_kind": "window", "elements": [], "elapsed_ms": 1])
            case "act":
                return ok(["snapshot_id": params["snapshot_id"] ?? "", "lease_id": leaseID, "generation": 1,
                           "delivery_mode": "foreground", "effect": "confirmed", "evidence": [], "elapsed_ms": 1])
            case "foreground":
                return ok(["foreground_id": "fg-\(leaseID)", "lease_id": leaseID, "active": true])
            case "end_foreground":
                return ok(["ended": true, "lease_id": leaseID])
            case "stop":
                return ok(["stopped": true, "lease_id": leaseID, "stop_generation": 2])
            default:
                return ok(["ok": true, "shutdown": true])
            }
        }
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
        _ = await waitUntil(3) { answered(mockWS, "call_bold") }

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
        _ = await waitUntil(3) { driver.sentRequests.contains { ($0["method"] as? String) == "stop" } }
        let stop = try XCTUnwrap(driver.sentRequests.first { ($0["method"] as? String) == "stop" })
        XCTAssertEqual((stop["params"] as? [String: Any])?["lease_id"] as? String, "lease-777")
        await ctrl.stopLiveSession()
    }

    /// With the composer on one display and the target on another, every action must map
    /// through the screenshot Terra was looking at, never the composer's display.
    @MainActor
    func testLookSwitchesDisplayAndClicksMapThroughThatScreenshot() async throws {
        let driver = scriptedDriver(
            displays: [
                display(1, 0, 0, 1728, 1117, main: true),
                display(2, -1440, -200, 1440, 2560),     // rotated portrait, left of and above the main origin
                display(3, 0, -1080, 1920, 1080)         // above, negative y
            ],
            windows: [
                window(10, pid: 101, "Composer side", 100, 100, 900, 700),
                window(20, pid: 102, "Onboarding", -1300, 100, 1200, 1600),
                window(30, pid: 103, "Above", 200, -900, 900, 600)
            ]
        )
        let (ctrl, adapter, mockWS) = try await liveController(driver, composer: 1)
        ctrl.displayDescriptorsOverride = [
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2, isMain: true), name: "ASUS"),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(x: -1440, y: -200, width: 1440, height: 2560), scale: 2, isMain: false), name: "Dell", rotationDegrees: 90),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 3, bounds: ComputahRect(x: 0, y: -1080, width: 1920, height: 1080), scale: 2, isMain: false), name: "Top")
        ]
        ctrl.submitOrSteerPrompt("Click Continue in the onboarding window")
        await waitForTurn(mockWS)
        XCTAssertEqual(ctrl.shownDisplayID, 1)

        func step(_ id: String, _ name: String, _ args: [String: Any]) async {
            let done = expectation(description: id)
            ctrl.onActionReceipt = { if $0.toolCallID == id { done.fulfill() } }
            adapter.playReply("resp_\(id)", [(id, name, args)])
            await fulfillment(of: [done], timeout: 3.0)
            // The next call is grounded on the screenshot this one sends back, so wait until it went out.
            _ = await waitUntil(3) { answered(mockWS, id) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        await step("look_dell", "look", ["display": 2])
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        let lookOut = try XCTUnwrap((mockWS.sentJSONObjects().last?["input"] as? [[String: Any]])?.first?["output"] as? [[String: Any]])
        XCTAssertTrue((lookOut.first?["text"] as? String ?? "").contains("Display \"Dell\" [id=2"))

        // The center of the Dell screenshot is (-720, 1080): inside the onboarding window on display 2.
        await step("click_dell", "click", ["x": 0.5, "y": 0.5])
        var act = try XCTUnwrap(actRequests(driver).last)
        XCTAssertEqual(act["lease_id"] as? String, "lease-20")
        var target = try XCTUnwrap((act["kind"] as? [String: Any])?["target"] as? [String: Any])
        XCTAssertEqual(target["x"] as? Double ?? 0, 580, accuracy: 0.5)  // -720 - -1300
        XCTAssertEqual(target["y"] as? Double ?? 0, 980, accuracy: 0.5)  // 1080 - 100

        // Follow-up screenshots stay on the display Terra looked at.
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        XCTAssertEqual(ctrl.coordinator.latestObservation?.windowID, 2)

        await step("look_top", "look", ["display": 3])
        await step("click_top", "click", ["x": 0.25, "y": 0.5]) // (480, -540)
        act = try XCTUnwrap(actRequests(driver).last)
        XCTAssertEqual(act["lease_id"] as? String, "lease-30")
        target = try XCTUnwrap((act["kind"] as? [String: Any])?["target"] as? [String: Any])
        XCTAssertEqual(target["x"] as? Double ?? 0, 280, accuracy: 0.5)
        XCTAssertEqual(target["y"] as? Double ?? 0, 360, accuracy: 0.5)

        XCTAssertFalse(actRequests(driver).contains { ($0["lease_id"] as? String) == "lease-10" }, "nothing lands on the composer's display")
        await ctrl.stopLiveSession()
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
            _ = await waitUntil(3) { answered(mockWS, id) }
        }
        await click("on_composer", 700.0 / 1728, 50.0 / 1117)
        XCTAssertEqual(actRequests(driver).last?["lease_id"] as? String, "lease-903")
        await click("on_practice", 500.0 / 1728, 400.0 / 1117)
        XCTAssertEqual(actRequests(driver).last?["lease_id"] as? String, "lease-902", "\(actRequests(driver).map { "\($0["lease_id"] ?? "") \(($0["kind"] as? [String: Any])?["action"] ?? "")" })")
        await ctrl.stopLiveSession()
    }

    /// Kaan's continuity bug: steering while Terra draws must not stop anything. The steers go out as
    /// `response.steer` on the running reply, the ink call is acknowledged at once, and queued strokes finish.
    @MainActor
    func testSteeringMidDrawIsAdditiveAndQueuedStrokesFinish() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        try await adapter.ensureConnected()
        await startTask(ctrl, "Draw flowers", on: mockWS)

        let flower: [String: Any] = ["shape": "circle", "points": [[0.2, 0.2], [0.3, 0.3]]]
        let stem: [String: Any] = ["shape": "line", "points": [[0.25, 0.3], [0.25, 0.6]]]
        let leaf: [String: Any] = ["shape": "arrow", "points": [[0.25, 0.45], [0.35, 0.4]]]
        adapter.playReply("resp_draw", [("call_ink", "ink", ["strokes": [flower, stem, leaf]])], complete: false)
        _ = await waitUntil(3) { !ctrl.renderSnapshot.strokes.isEmpty }

        // The pen plays one stroke at a time; the rest wait in order.
        XCTAssertEqual(ctrl.renderSnapshot.strokes.map(\.id), ["call_ink/0"])

        ctrl.submitOrSteerPrompt("also draw a sun and clouds")
        ctrl.submitOrSteerPrompt("make them all more detailed")
        _ = await waitUntil(3) { mockWS.sentJSONObjects().filter { ($0["type"] as? String) == "response.steer" }.count == 2 }

        let steers = mockWS.sentJSONObjects().filter { ($0["type"] as? String) == "response.steer" }
        XCTAssertEqual(steers.count, 2)
        XCTAssertTrue(steers.allSatisfy { ($0["previous_response_id"] as? String) == "resp_draw" })

        var now = LiveClock.monotonicSeconds()
        for _ in 0..<400 {
            now += 1.0 / 60
            ctrl.stepRenderClock(nowSec: now)
        }
        let strokes = ctrl.renderSnapshot.strokes
        XCTAssertEqual(strokes.map(\.id), ["call_ink/0", "call_ink/1", "call_ink/2"])
        XCTAssertTrue(strokes.allSatisfy { !$0.isCancelled && $0.revealedCount == $0.samples.count })

        // The reply ends: its ink call was already acknowledged, so the output leaves at once in one create.
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_draw\"}}")
        _ = await waitUntil(3) { answered(mockWS, "call_ink") }
        let last = try XCTUnwrap(mockWS.sentJSONObjects().last)
        XCTAssertEqual(last["previous_response_id"] as? String, "resp_draw")
        XCTAssertEqual((last["input"] as? [[String: Any]])?.compactMap { $0["call_id"] as? String }, ["call_ink"])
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
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.hasWaitingConfirm)
        XCTAssertEqual(ctrl.fixtureDriver.clickedButtons.count, 0, "the click waits for the confirm")
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .timeout && answered(mockWS, "c_send") }

        XCTAssertEqual(ctrl.lastConfirmOutcome, .timeout)
        XCTAssertEqual(ctrl.fixtureDriver.clickedButtons.count, 0, "timeout cancels; the queued click never runs")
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
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.handleConfirmTabKey())
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .approved && ctrl.fixtureDriver.clickedButtons.count == 1 }
        XCTAssertEqual(ctrl.lastConfirmOutcome, .approved)
        XCTAssertEqual(ctrl.fixtureDriver.clickedButtons.count, 1)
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
            leaseID: "lease-1", leaseGeneration: 1, snapshotID: "snap-1", regionRevision: 1, targetRegionHash: 1
        )
        coord.registerObservation(obs)
        let prop = ValidatedActionProposal(
            commandID: "c-fg", toolCallID: "t-fg", kind: .click, sourceObservation: obs,
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
            payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)]),
            targetPointCG: CGPoint(x: 400, y: 300), approvedByReview: nil
        )

        let receipt = await client.execute(proposal: prop, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(receipt.ok)
        XCTAssertEqual(receipt.nonReplayableID, "nr-fg-1")

        let methods = transport.sentRequests.compactMap { $0["method"] as? String }
        XCTAssertEqual(methods, ["act", "foreground", "act", "end_foreground"])
        let endParams = try XCTUnwrap(transport.sentRequests.last?["params"] as? [String: Any])
        XCTAssertEqual(endParams["foreground_id"] as? String, "fg-42")
        client.terminate()
    }

    func testTypingAtPointWithoutEditableElementClicksPointFirstThroughComputah() async throws {
        let transport = MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            return [[
                "type": "result", "request_id": reqID, "ok": true,
                "result": [
                    "snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                    "delivery_mode": "background", "effect": "confirmed",
                    "evidence": [["kind": "focus_changed"]], "non_replayable_id": "nr-1", "elapsed_ms": 2
                ]
            ]]
        }

        let client = ComputahProcessClient(transport: transport)
        let coord = LiveSessionCoordinator()
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 77, windowTitle: "Canvas",
            windowBoundsCG: bounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 1080, targetBoundsCG: bounds, imagePixelSize: CGSize(width: 800, height: 600)),
            leaseID: "lease-1", leaseGeneration: 1, snapshotID: "snap-1", regionRevision: 1, targetRegionHash: 1,
            computahElements: []
        )
        coord.registerObservation(obs)
        let prop = ValidatedActionProposal(
            commandID: "c-type-pt", toolCallID: "t-type-pt", kind: .text, sourceObservation: obs,
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
            payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)], text: "hi"),
            targetPointCG: CGPoint(x: 500, y: 400), approvedByReview: nil
        )

        let receipt = await client.execute(proposal: prop, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(receipt.ok)
        let actions = transport.sentRequests.compactMap { (($0["params"] as? [String: Any])?["kind"] as? [String: Any])?["action"] as? String }
        XCTAssertEqual(actions, ["click", "type_text"])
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

    // MARK: - Absolute Stop vs Physical Takeover Pause Tests

    @MainActor
    func testStopButtonAndPointerTakeoverHaltAbsolutelyAndResumeCleanly() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.fixtureDriver.perCharDelayMS = 10

        try await adapter.ensureConnected()
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_warm\"}}")
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_warm\"}}")

        // --- Part 1: Stop button ends task, stops voice, clears overlays, expands composer, sends NOTHING ---
        ctrl.voiceState = .listening
        ctrl.isCompactVoiceMode = true
        ctrl.promptText = "draft"
        await startTask(ctrl, "Click Export PDF", on: mockWS)
        ctrl.overlayEngine.upsertStroke(
            id: "s1", kind: .circle,
            pointsCG: [CGPoint(x: 100, y: 100), CGPoint(x: 140, y: 120)],
            style: InkStyle(), isFinalized: true
        )
        _ = ctrl.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds() + 5, reduceMotion: true)

        let obs1 = try XCTUnwrap(ctrl.coordinator.latestObservation)
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}")
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"it_stop","type":"function_call","call_id":"call_stop","name":"click"}}
        """)

        // User presses Stop BEFORE Terra's click completes
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let sentAtStop = mockWS.sentJSONObjects().count
        let actsAtStop = ctrl.fixtureDriver.totalActionsDispatched

        XCTAssertEqual(ctrl.haltState, .stopped)
        XCTAssertEqual(ctrl.voiceState, .off)
        XCTAssertFalse(ctrl.isCompactVoiceMode)
        XCTAssertEqual(ctrl.promptText, "")
        XCTAssertFalse(ctrl.isSessionRunning)
        // Stop halts drawing in progress but keeps finished drawings on screen.
        XCTAssertEqual(ctrl.overlayEngine.tick(reduceMotion: true).strokes.map(\.id), ["s1"])

        // Late click arguments + completion arrive after Stop -> ZERO driver acts and ZERO WebSocket sends!
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"it_stop","arguments":"{\\"x\\":0.74,\\"y\\":0.13,\\"target\\":\\"Export PDF\\",\\"source_frame_id\\":\(obs1.frameID)}"}
        """)
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\"}}")
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(ctrl.fixtureDriver.totalActionsDispatched, actsAtStop, "No driver act may run after Stop")
        XCTAssertEqual(mockWS.sentJSONObjects().count, sentAtStop, "No WebSocket send may leave after Stop")

        // Next user prompt resumes cleanly
        await startTask(ctrl, "Click Save Draft", on: mockWS)
        XCTAssertEqual(ctrl.haltState, .active)
        XCTAssertTrue(ctrl.isSessionRunning)
        XCTAssertGreaterThan(mockWS.sentJSONObjects().count, sentAtStop)

        let obs2 = try XCTUnwrap(ctrl.coordinator.latestObservation)
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}")
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"it_save","type":"function_call","call_id":"call_save","name":"click"}}
        """)
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"it_save","arguments":"{\\"x\\":0.58,\\"y\\":0.13,\\"target\\":\\"Save Draft\\",\\"source_frame_id\\":\(obs2.frameID)}"}
        """)
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\"}}")
        _ = await waitUntil(3) { ctrl.fixtureDriver.clickedButtons == ["point"] && answered(mockWS, "call_save") }
        XCTAssertEqual(ctrl.fixtureDriver.clickedButtons, ["point"])
        // Terra answers the click's result with an empty reply: the task is done.
        adapter.playReply("resp_2_done", [])

        // --- Part 2: Physical takeover by pointer move PAUSES (mic stays listening!), zero acts/sends until next prompt ---
        ctrl.voiceState = .listening
        ctrl.isCompactVoiceMode = true
        await startTask(ctrl, "Click Export again", on: mockWS)

        let obs3 = try XCTUnwrap(ctrl.coordinator.latestObservation)
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_3\"}}")
        adapter.handleServerEventJSON("""
        {"type":"response.output_item.added","item":{"id":"it_ptr","type":"function_call","call_id":"call_ptr","name":"click"}}
        """)

        ctrl.triggerPhysicalTakeover(reason: .physicalPointerMoved)
        let sentAtTakeover = mockWS.sentJSONObjects().count
        let actsAtTakeover = ctrl.fixtureDriver.totalActionsDispatched

        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)
        XCTAssertEqual(ctrl.voiceState, .listening, "Physical takeover must leave mic/voice state unchanged")
        XCTAssertTrue(ctrl.isCompactVoiceMode)
        XCTAssertFalse(ctrl.isSessionRunning)

        // Late click + staleEpoch arrival MUST NOT trigger driver act OR staleEpoch WebSocket reply!
        adapter.handleServerEventJSON("""
        {"type":"response.function_call_arguments.done","item_id":"it_ptr","arguments":"{\\"x\\":0.74,\\"y\\":0.13,\\"target\\":\\"Export PDF\\",\\"source_frame_id\\":\(obs3.frameID)}"}
        """)
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_3\"}}")
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertEqual(ctrl.fixtureDriver.totalActionsDispatched, actsAtTakeover, "No driver act may run after pointer takeover")
        XCTAssertEqual(mockWS.sentJSONObjects().count, sentAtTakeover, "No staleEpoch rejection or tool output may send after pointer takeover")

        // Next user prompt resumes cleanly again
        await startTask(ctrl, "Click Export PDF now", on: mockWS)
        XCTAssertEqual(ctrl.haltState, .active)
        XCTAssertGreaterThan(mockWS.sentJSONObjects().count, sentAtTakeover)
    }

    // MARK: - Multi-Monitor Desk Map, Rotated/Negative/Mixed-Scale Layouts & Reconfiguration Tests

    func testMultiMonitorDeskMapCollapsesMirrorsShowsNamesRotationScaleAndRelativePositions() {
        let laptop = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), visibleBounds: ComputahRect(x: 0, y: 25, width: 1728, height: 1092), scale: 2.0, isMain: true),
            name: "Laptop", rotationDegrees: 0, isBuiltIn: true
        )
        let leftPortrait = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(x: -1440, y: -200, width: 1440, height: 2560), visibleBounds: ComputahRect(x: -1440, y: -175, width: 1440, height: 2535), scale: 2.0, isMain: false),
            name: "Dell U2723QE", rotationDegrees: 90, isBuiltIn: false
        )
        let aboveExternal = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 3, bounds: ComputahRect(x: 0, y: -1080, width: 1920, height: 1080), visibleBounds: ComputahRect(x: 0, y: -1055, width: 1920, height: 1055), scale: 1.0, isMain: false),
            name: "Studio Display", rotationDegrees: 0, isBuiltIn: false
        )
        let mirroredClone = ComputahDisplayDescriptor(
            info: ComputahDisplayInfo(displayID: 4, bounds: ComputahRect(x: 0, y: 0, width: 1728, height: 1117), scale: 2.0, isMain: false),
            name: "Mirrored Projector", rotationDegrees: 0, isBuiltIn: false, mirrorsDisplayID: 1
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
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .timeout && latestToolOutput(forCallID: "c_timeout") != nil }
        XCTAssertEqual(ctrl.lastConfirmOutcome, .timeout)
        let outTimeout = try XCTUnwrap(latestToolOutput(forCallID: "c_timeout"))
        XCTAssertTrue(outTimeout.contains("\"outcome\":\"timeout\"") && outTimeout.contains("\"approved\":false"), outTimeout)

        // 2. A click near the target approves; a far one doesn't.
        ctrl.defaultConfirmDurationMS = 2_000
        adapter.playReply("r2", [("c_click_ok", "confirm", ["label": "Click to confirm", "x": 0.5, "y": 0.5])])
        _ = await waitUntil(3) { ctrl.activeConfirm != nil }
        let targetCG = try XCTUnwrap(ctrl.activeConfirm?.anchorCG)
        XCTAssertFalse(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 300, y: targetCG.y + 300)))
        XCTAssertTrue(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 20, y: targetCG.y - 15)))
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .approved && latestToolOutput(forCallID: "c_click_ok") != nil }
        XCTAssertEqual(ctrl.lastConfirmOutcome, .approved)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_click_ok")).contains("\"approved\":true"))

        // 3. A spoken "yes" approves.
        adapter.playReply("r3", [("c_voice_ok", "confirm", ["label": "Post message"])])
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.hasWaitingConfirm)
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "utt-yes", text: "yes", words: [], isFinal: true,
                                                       speechOnsetNS: LiveClock.monotonicNanoseconds(), completedNS: LiveClock.monotonicNanoseconds()))
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .approved && latestToolOutput(forCallID: "c_voice_ok") != nil }
        XCTAssertEqual(ctrl.lastConfirmOutcome, .approved)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_voice_ok")).contains("\"approved\":true"))

        // 4. cancel_confirm withdraws a waiting confirm.
        adapter.playReply("r4", [("c_tool_cancel", "confirm", ["label": "Purchase"])])
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.hasWaitingConfirm)
        adapter.playReply("r5", [("c_do_cancel", "cancel_confirm", [:])])
        _ = await waitUntil(3) { ctrl.lastConfirmOutcome == .cancelled && latestToolOutput(forCallID: "c_tool_cancel") != nil }
        XCTAssertEqual(ctrl.lastConfirmOutcome, .cancelled)
        XCTAssertTrue(try XCTUnwrap(latestToolOutput(forCallID: "c_tool_cancel")).contains("\"outcome\":\"cancelled\""))

        // 5. Esc cancels and pauses.
        adapter.playReply("r6", [("c_esc", "confirm", ["label": "Purchase now"])])
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.hasWaitingConfirm)
        ctrl.triggerPhysicalTakeover(reason: .escapeKey)
        _ = await waitUntil(3) { !ctrl.hasWaitingConfirm && ctrl.haltState == .pausedByTakeover }
        XCTAssertFalse(ctrl.hasWaitingConfirm)
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)

        // 6. Stop cancels and silences everything.
        await startTask(ctrl, "Confirm purchase", on: mockWS)
        adapter.playReply("r7", [("c_stop", "confirm", ["label": "Wire funds"])])
        _ = await waitUntil(3) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(ctrl.hasWaitingConfirm)
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let sentAtStop = mockWS.sentJSONObjects().count
        _ = await waitUntil(3) { !ctrl.hasWaitingConfirm && ctrl.haltState == .stopped }
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(ctrl.hasWaitingConfirm)
        XCTAssertEqual(ctrl.haltState, .stopped)
        XCTAssertEqual(mockWS.sentJSONObjects().count, sentAtStop, "Stop must silence all further WebSocket sends")
    }

    // MARK: - Ink Kit (Shapes, Highlight, Label, Eraser)

    @MainActor
    func testInkStrokesDrawHighlightLabelAndErase() async throws {
        let mockWS = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: mockWS)
        let ctrl = LiveCompanionController(preferences: { var p = CompanionPreferences(); p.reduceMotionOverride = true; return p }(),
                                           deltaIntervalMS: 0, modelAdapter: adapter)
        try await adapter.ensureConnected()
        await startTask(ctrl, "Box, highlight, label, then erase", on: mockWS)

        adapter.playReply("r_ink", [("ink_1", "ink", ["strokes": [
            ["shape": "rect", "points": [[0.1, 0.1], [0.5, 0.5]], "color": "#22C55E"],
            ["shape": "highlight", "points": [[0.1, 0.6], [0.8, 0.6]], "color": "#FACC15"],
            ["shape": "label", "points": [[0.5, 0.25]], "text": "Key Metric", "color": "#FDE047"]
        ]])])
        _ = await waitUntil(3) { answered(mockWS, "ink_1") }
        for _ in 0..<5 { ctrl.stepRenderClock() }

        let snap = ctrl.renderSnapshot
        let box = try XCTUnwrap(snap.strokes.first { $0.id == "ink_1/0" })
        XCTAssertEqual(box.kind, .rect)
        XCTAssertEqual(box.style.colorHex, "#22C55E")
        XCTAssertTrue(try XCTUnwrap(snap.strokes.first { $0.id == "ink_1/1" }).highlighter)
        let label = try XCTUnwrap(snap.labels.first { $0.id == "ink_1/2" })
        XCTAssertEqual(label.fullText, "Key Metric")
        XCTAssertEqual(label.colorHex, "#FDE047")

        adapter.playReply("r_erase", [("ink_2", "ink", ["strokes": [["shape": "eraser", "points": [[0.2, 0.6], [0.6, 0.6]]]]])])
        _ = await waitUntil(3) { answered(mockWS, "ink_2") }
        ctrl.stepRenderClock()
        XCTAssertFalse(try XCTUnwrap(ctrl.renderSnapshot.strokes.first { $0.id == "ink_1/1" }).erasedSamples.isEmpty)

        // Clearing one drawing by its id keeps every other drawing.
        adapter.playReply("r_clear_one", [("clear_1", "clear", ["ids": ["d2"]])])
        _ = await waitUntil(3) { answered(mockWS, "clear_1") }
        ctrl.stepRenderClock()
        XCTAssertNil(ctrl.renderSnapshot.strokes.first { $0.id == "ink_1/1" })
        XCTAssertNotNil(ctrl.renderSnapshot.strokes.first { $0.id == "ink_1/0" })
        XCTAssertNotNil(ctrl.renderSnapshot.labels.first { $0.id == "ink_1/2" })

        // A bare clear names nothing, so nothing is removed.
        adapter.playReply("r_clear_none", [("clear_2", "clear", [:])])
        _ = await waitUntil(3) { answered(mockWS, "clear_2") }
        ctrl.stepRenderClock()
        XCTAssertNotNil(ctrl.renderSnapshot.labels.first { $0.id == "ink_1/2" })

        adapter.playReply("r_clear_all", [("clear_3", "clear", ["all": true])])
        _ = await waitUntil(3) { answered(mockWS, "clear_3") }
        ctrl.stepRenderClock()
        XCTAssertTrue(ctrl.renderSnapshot.strokes.isEmpty && ctrl.renderSnapshot.labels.isEmpty)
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
}

/// The real pipe to a real process.
final class DriverConnectionTests: XCTestCase {
    /// Closing the connection while the driver is still talking, as at launch without a key, once ended the app.
    func testClosingAConnectionThatIsStillTalkingIsSafe() throws {
        for _ in 0..<40 {
            let transport = ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/usr/bin/yes")), heard = expectation(description: "heard")
            heard.assertForOverFulfill = false
            try transport.start(onLine: { _ in heard.fulfill() }, onClosed: { _ in XCTFail("closed on purpose") })
            wait(for: [heard], timeout: 5)
            transport.terminate()
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
}

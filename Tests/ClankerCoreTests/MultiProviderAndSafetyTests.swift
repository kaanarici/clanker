import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Offline tests for multi-provider streaming adapters (Anthropic, Gemini, OpenRouter, Local/Compatible),
/// per-provider keys & validation, voice fallback, secret scrubbing, per-app notes, Guide mode, and
/// destructive keyboard shortcut confirmation guardrails. Zero network traffic, zero spend.
final class MultiProviderAndSafetyTests: XCTestCase {
    func testLocalProviderRecognizesOnlyLoopbackHTTPAddresses() {
        for endpoint in ["http://localhost:11434", "http://127.0.0.1/v1", "http://127.0.1.2", "https://[::1]:1234"] {
            XCTAssertTrue(ModelProviderKind.isLocalEndpoint(endpoint), endpoint)
        }
        for endpoint in ["https://127.example.com", "https://127.0.0.1.example.com", "http://0.0.0.0",
                         "https://127.0.0.256", "http://192.168.1.1", "file://localhost/test"] {
            XCTAssertFalse(ModelProviderKind.isLocalEndpoint(endpoint), endpoint)
        }
    }

    private static let mainBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private static let notesRect = CGRect(x: 100, y: 100, width: 600, height: 500)

    @MainActor
    func testLocalInferenceContinuesWithoutInternetAndRetiresCloudRecovery() async {
        let cloud = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport())
        let ctrl = LiveCompanionController(modelAdapter: cloud, transcriber: OfflineStubTranscriber())
        ctrl.autoRecover = true
        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.issue?.kind, .offline)

        let local = HTTPStreamingModelAdapter(configuration: .defaultLocalCompatible, runtimeAPIKey: nil,
                                              transport: MockLiveHTTPStreamTransport())
        ctrl.setModelAdapter(local)
        XCTAssertNil(ctrl.issue)
        ctrl.isSessionRunning = true
        ctrl.networkPathChanged(online: true)
        ctrl.networkPathChanged(online: false)
        XCTAssertTrue(ctrl.isSessionRunning)
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(5_000)
        XCTAssertNil(ctrl.issue)
        ctrl.stopSession()
    }

    private func observation() -> Observation {
        Observation(frameID: 1, epoch: 0, displayGeneration: 0, windowID: 1, windowBoundsCG: Self.mainBounds,
                    transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: Self.mainBounds,
                                                   imagePixelSize: Self.mainBounds.size),
                    snapshotID: "s", regionRevision: 1, targetRegionHash: 1)
    }

    private func makeJPEG() throws -> Data {
        let img = try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))
        return try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: img))
    }

    private func makeScriptedDriver(appName: String = "Notes", bounds: CGRect = notesRect) -> MockComputahNDJSONTransport {
        let rectDict: (CGRect) -> [String: Any] = { ["x": $0.minX, "y": $0.minY, "width": $0.width, "height": $0.height] }
        return MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let params = (req["params"] as? [String: Any]) ?? [:]
            func ok(_ result: Any) -> [[String: Any]] { [["type": "result", "request_id": reqID, "ok": true, "result": result]] }
            switch (req["method"] as? String) ?? "" {
            case "health":
                return ok(["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                           "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                           "screen_locked": false, "secure_input_active": false, "responsible_self": false]])
            case "displays":
                return ok([["display_id": 1, "bounds": rectDict(Self.mainBounds), "visible_bounds": rectDict(Self.mainBounds), "scale": 2.0, "is_main": true]])
            case "apps":
                return ok([["app_id": "com.apple.\(appName.lowercased())", "name": appName, "pid": 101, "active": true, "hidden": false]])
            case "windows":
                return ok([["window_id": 10, "pid": 101, "title": appName, "bounds": rectDict(bounds),
                            "focused": true, "selectable": true, "minimized": false, "on_screen": true, "off_space": false, "layer": 0]])
            case "start":
                return ok(["lease_id": "lease-10", "generation": 1, "window_id": 10, "delivery_mode": "background",
                           "app": ["app_id": "com.apple.\(appName.lowercased())", "name": appName, "pid": 101, "active": true, "hidden": false]])
            case "observe":
                return ok(["snapshot_id": "snap-10-1", "lease_id": "lease-10", "generation": 1, "window_id": 10,
                           "title": appName, "bounds": rectDict(bounds), "scale_x": 1.0, "scale_y": 1.0,
                           "root_kind": "window", "output_mode": "full", "tree_markdown": "", "traversal_complete": true,
                           "truncated": false, "total_nodes": 0, "shown_nodes": 0, "elements": [], "elapsed_ms": 1])
            case "act":
                return ok(["snapshot_id": params["snapshot_id"] ?? "", "lease_id": "lease-10", "generation": 1,
                           "delivery_mode": params["delivery_mode"] ?? "background", "effect": "confirmed",
                           "evidence": [], "elapsed_ms": 1])
            case "stop":
                return ok(["stopped": true, "lease_id": "lease-10", "stop_generation": 2])
            default:
                return ok(["ok": true, "shutdown": true])
            }
        }
    }

    @MainActor
    func testLengthLimitNeverExecutesPartialCallsOrShowsPartialText() async throws {
        for streaming in [true, false] {
            let http = MockLiveHTTPStreamTransport()
            let message: [String: Any] = [
                "content": "I sent the message.",
                "tool_calls": [["id": "cut", "index": 0, "type": "function",
                                "function": ["name": "click", "arguments": #"{"x":0.5,"y":0.5}"#]]]
            ]
            if streaming {
                http.enqueueSSE([["choices": [["delta": message]]], ["choices": [["finish_reason": "length"]]]])
            } else {
                http.enqueueJSON(["choices": [["message": message, "finish_reason": "length"]]])
            }
            var prefs = CompanionPreferences()
            prefs.model = .defaultLocalCompatible
            prefs.model.modelID = "fixture"
            prefs.model.allowNetworkTransmission = true
            let adapter = HTTPStreamingModelAdapter(configuration: prefs.model, transport: http)
            let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
            let d = makeScriptedDriver(bounds: Self.mainBounds)
            let jpeg = try makeJPEG()
            ctrl.displayForNewTask = { 1 }
            ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
            await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
            ctrl.submitOrSteerPrompt("Check the message")
            let stopped = await waitUntil { !ctrl.isSessionRunning }
            XCTAssertTrue(stopped)
            XCTAssertEqual(ctrl.issue?.title, "Reply cut short")
            XCTAssertNil(ctrl.overlayEngine.label(id: "assistant-reply"))
            XCTAssertNil(ctrl.lastReceipt)
            XCTAssertFalse(d.sentRequests.contains { $0["method"] as? String == "act" })
            XCTAssertFalse(adapter.isBusy)
            ctrl.stopSession()
            await ctrl.stopLiveSession()
        }
    }

    /// Each provider has its own word for a reply that hit the limit. None of them means the task is done.
    func testAReplyCutShortIsNeverTakenForTheEnd() async throws {
        for (config, end) in [(ModelConfiguration.defaultAnthropic, ["type": "message_delta", "delta": ["stop_reason": "max_tokens"]] as [String: Any]),
                              (.defaultGemini, ["candidates": [["finishReason": "MAX_TOKENS"]]])] {
            let http = MockLiveHTTPStreamTransport()
            let text: [String: Any] = config.provider == .gemini
                ? ["candidates": [["content": ["parts": [["text": "I will now open the"]]]]]]
                : ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "I will now open the"]]
            http.enqueueSSE([text, end])
            let adapter = HTTPStreamingModelAdapter(configuration: config, transport: http)
            let ended = TestBox<[String]>([])
            adapter.onServerError = { code, _ in ended.mutate { $0.append(code) } }
            adapter.onTaskFinished = { ended.mutate { $0.append("finished") } }
            await adapter.submitInstruction("Open the report", observation: observation(), frame: nil, deicticCrop: nil,
                                            steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
            _ = await waitUntil { !ended.get().isEmpty }
            XCTAssertEqual(ended.get(), ["output_truncated"], config.provider.shortName)
        }
    }

    /// The provider charges for what it read, whether or not its answer was wanted to the end.
    func testAStoppedReplyStillCounts() async throws {
        for attempt in 0..<5 {
            let http = MockLiveHTTPStreamTransport()
            http.enqueueSSE([["type": "message_start", "message": ["usage": ["input_tokens": 200_000]]]]
                            + (0..<40).map { ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "\($0) "]] },
                            delayPerLineNS: 1_000_000)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("budget-stop-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let budget = LiveBudget(capUSD: 30, fileURL: file)
            let adapter = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, transport: http)
            adapter.budget = budget
            let began = TestBox(false)
            adapter.onReplyLatency = { _ in began.set(true) }
            await adapter.submitInstruction("Read this", observation: observation(), frame: nil, deicticCrop: nil,
                                            steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
            _ = await waitUntil { began.get() }
            adapter.silenceImmediately()
            let counted = await waitUntil(1) { budget.spentUSD > 0 }
            XCTAssertTrue(counted, "try \(attempt): the spending limit never hears of it")
        }
    }

    @MainActor
    func testInstantNavigationUsesDriverAndKeepsModelSequenceIndependent() async throws {
        for text in ["scroll down and buy", "click", "next tab?", "please scroll", "scroll down 100",
                     "type scroll down", "scroll up. Then stop.", "press Return", "again"] {
            XCTAssertNil(InstantCommand(text), text)
        }
        XCTAssertEqual(InstantCommand("Scroll up a bit."), .scroll(direction: "up", amount: 1))
        XCTAssertEqual(InstantCommand("scroll down 5"), .scroll(direction: "down", amount: 5))
        let jpeg = try makeJPEG()
        let http = MockLiveHTTPStreamTransport()
        var prefs = CompanionPreferences()
        prefs.model = .defaultLocalCompatible
        prefs.model.allowNetworkTransmission = true
        prefs.model.modelID = "fixture"
        let adapter = HTTPStreamingModelAdapter(configuration: prefs.model, transport: http)
        let driver = makeScriptedDriver(bounds: Self.mainBounds)
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: driver))
        var receipts = [ComputahActionReceipt]()
        ctrl.onActionReceipt = { receipts.append($0) }
        for text in ["next tab", "scroll down", "previous tab", "Scroll up a bit."] {
            let before = receipts.count
            let start = ContinuousClock.now
            ctrl.submitOrSteerPrompt(text)
            let done = await waitUntil(2) { !ctrl.isSessionRunning }
            print("Fixture navigation", text, start.duration(to: .now))
            XCTAssertTrue(done)
            XCTAssertEqual(receipts.count, before + 1)
            XCTAssertEqual(receipts.last?.ok, true, receipts.last?.refusalCode ?? "missing receipt")
        }
        XCTAssertTrue(http.recordedRequests.isEmpty)
        let obs = try XCTUnwrap(ctrl.coordinator.latestObservation)
        let update = CommandUpdate(connectionNamespace: ctrl.coordinator.connectionNamespace, sequenceID: 1,
                                   commandID: "provider-first", op: .ready, kind: .task, sourceFrameID: obs.frameID,
                                   steeringRevision: ctrl.coordinator.steeringRevision, displayGeneration: ctrl.coordinator.displayGeneration,
                                   payload: CommandPayload(taskTitle: "New turn"))
        guard case .taskStatusUpdated = ctrl.coordinator.ingest(update) else { return XCTFail("Sequence collision") }
        ctrl.preferences.guideOnlyEnabled = true
        ctrl.submitOrSteerPrompt("Scroll down")
        let blocked = await waitUntil(2) { !ctrl.isSessionRunning }
        XCTAssertTrue(blocked)
        XCTAssertEqual(ctrl.lastProblem, "Guide only is on.")
        XCTAssertEqual(driver.sentRequests.filter { ($0["method"] as? String) == "act" }.count, 4)
        XCTAssertTrue(http.recordedRequests.isEmpty)
        ctrl.stopSession()
        await ctrl.stopLiveSession()
    }

    // MARK: - 1. Anthropic Messages Streaming Tool Loop

    @MainActor
    func testAnthropicStreamingToolLoopExecutesClickDrawsInkAndTracksSpend() async throws {
        let jpeg = try makeJPEG()
        let http = MockLiveHTTPStreamTransport()
        // Turn 1: stream ink circle + click tool_use blocks
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_1", "usage": ["input_tokens": 2000, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 500]]]),
            ("content_block_start", ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": "toolu_ink", "name": "ink", "input": [:]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": "{\"strokes\":[{\"shape\":\"circle\",\"points\":[[0.2,0.2],[0.3,0.3]]}]}"]]),
            ("content_block_stop", ["type": "content_block_stop", "index": 0]),
            ("content_block_start", ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "toolu_click", "name": "click", "input": [:]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{\"x\":0.25,\"y\":0.30}"]]),
            ("content_block_stop", ["type": "content_block_stop", "index": 1]),
            ("message_delta", ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 400]]),
            ("message_stop", ["type": "message_stop"])
        ])
        // Turn 2: model sees updated screenshot and finishes with no more tools
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_2", "usage": ["input_tokens": 1000]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Done"]]),
            ("message_delta", ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 10]]),
            ("message_stop", ["type": "message_stop"])
        ])

        var cfg = ModelConfiguration.defaultAnthropic
        cfg.allowNetworkTransmission = true
        let budgetURL = FileManager.default.temporaryDirectory.appendingPathComponent("budget-ant-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: budgetURL) }
        let budget = LiveBudget(capUSD: 30, fileURL: budgetURL)
        let adapter = HTTPStreamingModelAdapter(configuration: cfg, runtimeAPIKey: "sk-ant-test-0000000000001234", transport: http)
        adapter.budget = budget

        var prefs = CompanionPreferences()
        prefs.model = cfg
        prefs.transcriptionBackend = .appleOnDevice
        let d = makeScriptedDriver()
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "sk-ant-test-0000000000001234", budget: budget)
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))

        ctrl.submitOrSteerPrompt("Circle and click the note")
        let finished = await waitUntil(4) { http.recordedRequests.count == 2 && !ctrl.isSessionRunning }
        XCTAssertTrue(finished, "Anthropic 2-turn tool loop should finish cleanly")

        let req1 = try XCTUnwrap(http.recordedRequests.first)
        XCTAssertEqual(req1.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req1.headers["x-api-key"], "sk-ant-test-0000000000001234")
        XCTAssertEqual(req1.headers["anthropic-version"], "2023-06-01")
        let body1 = try XCTUnwrap(req1.jsonBody())
        XCTAssertEqual(body1["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(body1["stream"] as? Bool, true)
        let tools = try XCTUnwrap(body1["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { ($0["name"] as? String) == "show_widget" })
        XCTAssertNotNil(tools.first?["input_schema"])

        // Click ran through computah driver and ink circle rendered
        XCTAssertTrue(d.sentRequests.contains { ($0["method"] as? String) == "act" })
        XCTAssertFalse(ctrl.renderSnapshot.strokes.isEmpty)

        // Second request includes tool_result with post-action screenshot
        let body2 = try XCTUnwrap(http.recordedRequests.last?.jsonBody())
        let msgs2 = try XCTUnwrap(body2["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs2.count, 3, "user + assistant(tool_use) + user(tool_result)")
        let toolResults = try XCTUnwrap(msgs2.last?["content"] as? [[String: Any]])
        XCTAssertTrue(toolResults.contains { ($0["tool_use_id"] as? String) == "toolu_click" })
        XCTAssertGreaterThan(budget.spentUSD, 0)
        await ctrl.stopLiveSession()
    }

    // MARK: - 2. Google Gemini Streaming Tool Loop (Header Auth, Schema Sanitization, Thought Signature)

    @MainActor
    func testGeminiStreamingToolLoopSanitizesSchemaPreservesThoughtSignatureAndRendersWidget() async throws {
        let jpeg = try makeJPEG()
        let http = MockLiveHTTPStreamTransport()
        http.enqueueSSE([
            [
                "candidates": [[
                    "content": [
                        "role": "model",
                        "parts": [[
                            "thoughtSignature": "sig_abc123",
                            "functionCall": [
                                "name": "show_widget",
                                "args": [
                                    "id": "summary-card",
                                    "title": "Flight Summary",
                                    "x": 0.5,
                                    "y": 0.4,
                                    "blocks": [["kind": "metric", "label": "Best fare", "value": "$420"]]
                                ]
                            ]
                        ]]
                    ]
                ]],
                "usageMetadata": ["promptTokenCount": 1500, "cachedContentTokenCount": 500, "candidatesTokenCount": 120]
            ]
        ])
        http.enqueueSSE([
            [
                "candidates": [["content": ["role": "model", "parts": [["text": "Shown."]]]]],
                "usageMetadata": ["promptTokenCount": 1600, "candidatesTokenCount": 10]
            ]
        ])

        var cfg = ModelConfiguration.defaultGemini
        cfg.allowNetworkTransmission = true
        let adapter = HTTPStreamingModelAdapter(configuration: cfg, runtimeAPIKey: "AIzaSyTestFakeGeminiKey0000001234", transport: http)
        var prefs = CompanionPreferences()
        prefs.model = cfg
        prefs.transcriptionBackend = .appleOnDevice
        let d = makeScriptedDriver()
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "AIzaSyTestFakeGeminiKey0000001234")
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))

        ctrl.submitOrSteerPrompt("Show a flight summary widget")
        let finished = await waitUntil(4) { http.recordedRequests.count == 2 && !ctrl.isSessionRunning }
        XCTAssertTrue(finished)

        let req1 = try XCTUnwrap(http.recordedRequests.first)
        XCTAssertEqual(req1.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:streamGenerateContent?alt=sse")
        XCTAssertFalse(req1.url?.absoluteString.contains("AIza") ?? true, "Gemini API key must never appear in URL")
        XCTAssertEqual(req1.headers["x-goog-api-key"], "AIzaSyTestFakeGeminiKey0000001234")

        // Gemini tool schema must not contain additionalProperties
        let body1Data = try XCTUnwrap(req1.bodyData)
        XCTAssertFalse(String(decoding: body1Data, as: UTF8.self).contains("additionalProperties"))

        // Native SwiftUI glass widget rendered cleanly
        XCTAssertEqual(ctrl.activeWidgets.first?.id, "summary-card")
        XCTAssertEqual(ctrl.activeWidgets.first?.title, "Flight Summary")

        // Follow-up preserves thoughtSignature on model turn and sends functionResponse
        let body2 = try XCTUnwrap(http.recordedRequests.last?.jsonBody())
        let contents = try XCTUnwrap(body2["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.count, 3)
        let modelParts = try XCTUnwrap(contents[1]["parts"] as? [[String: Any]])
        XCTAssertEqual(modelParts.first?["thoughtSignature"] as? String, "sig_abc123")
        let respParts = try XCTUnwrap(contents[2]["parts"] as? [[String: Any]])
        XCTAssertEqual((respParts.first?["functionResponse"] as? [String: Any])?["name"] as? String, "show_widget")
        await ctrl.stopLiveSession()
    }

    // MARK: - 3. OpenRouter & Local OpenAI-Compatible (Ollama/LM Studio, Keyless, $0 Spend)

    @MainActor
    func testOpenRouterStreamingAndLocalKeylessCompatibleServer() async throws {
        let jpeg = try makeJPEG()

        // A. OpenRouter streaming SSE with chunked tool arguments
        let orTransport = MockLiveHTTPStreamTransport()
        orTransport.enqueueSSE([
            ["choices": [["delta": ["tool_calls": [["index": 0, "id": "call_or_1", "type": "function", "function": ["name": "click", "arguments": "{\"x\":0.22,"]]]]]]],
            ["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": "\"y\":0.33}"]]]]]]],
            ["choices": [["delta": [:], "finish_reason": "tool_calls"]], "usage": ["prompt_tokens": 1200, "completion_tokens": 60]]
        ])
        orTransport.enqueueSSE([
            ["choices": [["delta": ["content": "Clicked."], "finish_reason": "stop"]]]
        ])

        var orCfg = ModelConfiguration.defaultOpenRouter
        orCfg.allowNetworkTransmission = true
        let orAdapter = HTTPStreamingModelAdapter(configuration: orCfg, runtimeAPIKey: "sk-or-v1-test-0000000000009999", transport: orTransport)
        var orPrefs = CompanionPreferences()
        orPrefs.model = orCfg
        orPrefs.transcriptionBackend = .appleOnDevice
        let d1 = makeScriptedDriver()
        let ctrl1 = LiveCompanionController(preferences: orPrefs, deltaIntervalMS: 0, modelAdapter: orAdapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "sk-or-v1-test-0000000000009999")
        ctrl1.displayForNewTask = { 1 }
        ctrl1.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl1.startLiveSession(driver: ComputahProcessClient(transport: d1))
        ctrl1.submitOrSteerPrompt("Click Notes")
        let orDone = await waitUntil(4) { orTransport.recordedRequests.count == 2 && !ctrl1.isSessionRunning }
        XCTAssertTrue(orDone)
        XCTAssertEqual(orTransport.recordedRequests.first?.headers["Authorization"], "Bearer sk-or-v1-test-0000000000009999")
        XCTAssertEqual(orTransport.recordedRequests.first?.headers["X-Title"], "Clanker")
        XCTAssertTrue(d1.sentRequests.contains { ($0["method"] as? String) == "act" })
        await ctrl1.stopLiveSession()

        // B. Local Ollama / LM Studio server: keyless, URL normalized, non-streaming JSON fallback, $0 spend
        let localTransport = MockLiveHTTPStreamTransport()
        localTransport.enqueueJSON([
            "choices": [[
                "message": [
                    "role": "assistant",
                    "tool_calls": [[
                        "id": "local_call_1",
                        "type": "function",
                        "function": ["name": "status", "arguments": "{\"title\":\"Checking notes\"}"]
                    ]]
                ]
            ]],
            "usage": ["prompt_tokens": 5000, "completion_tokens": 500]
        ])
        localTransport.enqueueJSON(["choices": [["message": ["role": "assistant", "content": "Done"]]]])

        var localCfg = ModelConfiguration.defaultLocalCompatible
        localCfg.endpointURL = "http://127.0.0.1:11434/v1"
        localCfg.modelID = "qwen2.5vl:7b"
        localCfg.allowNetworkTransmission = true
        let budgetURL = FileManager.default.temporaryDirectory.appendingPathComponent("budget-local-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: budgetURL) }
        let localBudget = LiveBudget(capUSD: 30, fileURL: budgetURL)
        let localAdapter = HTTPStreamingModelAdapter(configuration: localCfg, runtimeAPIKey: nil, transport: localTransport)
        localAdapter.budget = localBudget
        XCTAssertNoThrow(try localAdapter.validateRequestPreconditions())

        var localPrefs = CompanionPreferences()
        localPrefs.model = localCfg
        localPrefs.transcriptionBackend = .appleOnDevice
        let d2 = makeScriptedDriver()
        let ctrl2 = LiveCompanionController(preferences: localPrefs, deltaIntervalMS: 0, modelAdapter: localAdapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: nil, budget: localBudget)
        ctrl2.displayForNewTask = { 1 }
        ctrl2.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl2.startLiveSession(driver: ComputahProcessClient(transport: d2))
        ctrl2.submitOrSteerPrompt("Check my notes")
        let localDone = await waitUntil(4) { localTransport.recordedRequests.count == 2 && !ctrl2.isSessionRunning }
        XCTAssertTrue(localDone)
        XCTAssertEqual(localTransport.recordedRequests.first?.url?.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertNil(localTransport.recordedRequests.first?.headers["Authorization"], "Keyless local server sends no Authorization header")
        XCTAssertEqual(localBudget.spentUSD, 0, "Local loopback server bills $0")
        await ctrl2.stopLiveSession()
    }

    // MARK: - 4. Preconditions, Auth Errors, Secret Scrubbing & Screenshot Pruning

    @MainActor
    func testHTTPAdapterEnforcesOptInScrubsSecretsAndPrunesOldScreenshots() async throws {
        // Opt-in and missing key guards
        let disabledAdapter = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, runtimeAPIKey: "sk-ant-test-0000000000000000")
        XCTAssertThrowsError(try disabledAdapter.validateRequestPreconditions()) { err in
            XCTAssertEqual(err as? ModelAdapterError, .networkTransmissionDisabled)
        }
        var enabledNoKey = ModelConfiguration.defaultGemini
        enabledNoKey.allowNetworkTransmission = true
        let noKeyAdapter = HTTPStreamingModelAdapter(configuration: enabledNoKey, runtimeAPIKey: nil)
        XCTAssertThrowsError(try noKeyAdapter.validateRequestPreconditions()) { err in
            XCTAssertEqual(err as? ModelAdapterError, .missingRuntimeAPIKey)
        }

        // Auth rejection names the active provider
        let authTransport = MockLiveHTTPStreamTransport()
        authTransport.enqueueJSON(["error": ["type": "authentication_error", "message": "invalid x-api-key: sk-ant-secret1234567890"]], statusCode: 401)
        var antCfg = ModelConfiguration.defaultAnthropic
        antCfg.allowNetworkTransmission = true
        let antAdapter = HTTPStreamingModelAdapter(configuration: antCfg, runtimeAPIKey: "sk-ant-secret1234567890", transport: authTransport)
        var prefs = CompanionPreferences()
        prefs.model = antCfg
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: antAdapter, transcriber: OfflineStubTranscriber(), runtimeAPIKey: "sk-ant-secret1234567890")
        ctrl.submitOrSteerPrompt("Hello")
        let rejected = await waitUntil(3) { ctrl.issue?.kind == .keyRejected }
        XCTAssertTrue(rejected)
        XCTAssertEqual(ctrl.issue?.title, "Your Anthropic key was rejected")

        // SecretScrubber covers all key formats, unknown auth schemes, and query params
        let raw = "Error Authorization: CustomScheme supersecret99 x-api-key=sk-ant-abc1234567890123 https://u:pw@host/?key=AIzaSyAbCdEfGhIjKlMnOpQrStUvWx"
        let scrubbed = SecretScrubber.scrub(raw, knownSecrets: ["supersecret99"])
        XCTAssertFalse(scrubbed.contains("supersecret99"))
        XCTAssertFalse(scrubbed.contains("sk-ant-"))
        XCTAssertFalse(scrubbed.contains("AIzaSy"))
        XCTAssertFalse(scrubbed.contains(":pw@"))
        // Shapes no other rule would catch: the header and the query parameter have to do it alone.
        XCTAssertFalse(SecretScrubber.scrub("Authorization: CustomScheme opaque99zz").contains("opaque99zz"))
        for name in ["key", "api_key", "token", "access_token"] {
            XCTAssertFalse(SecretScrubber.scrub("https://h/?a=1&\(name)=plainvalue123").contains("plainvalue123"), name)
        }

        // Screenshot pruning drops older base64 images past maxRetainedImageTurns
        let pruneTransport = MockLiveHTTPStreamTransport()
        for _ in 0..<4 {
            pruneTransport.enqueueAnthropicSSE([
                ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "ok"]]),
                ("message_stop", ["type": "message_stop"])
            ])
        }
        let pruneAdapter = HTTPStreamingModelAdapter(configuration: antCfg, runtimeAPIKey: "sk-ant-test-0000000000000000", transport: pruneTransport)
        pruneAdapter.maxRetainedImageTurns = 2
        let jpeg = try makeJPEG()
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 1, windowBoundsCG: Self.mainBounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: Self.mainBounds, imagePixelSize: Self.mainBounds.size),
            snapshotID: "s1", regionRevision: 1, targetRegionHash: 1
        )
        let frame = CapturedFrame(frameID: 1, width: 64, height: 40, windowID: 1, windowBoundsCG: Self.mainBounds, displayID: 1, displayScale: 2, lumaGrid16x16: [], targetCropHash: 1, jpegData: jpeg)
        for n in 1...4 {
            await pruneAdapter.submitInstruction("Turn \(n)", observation: obs, frame: frame, deicticCrop: nil, steeringRevision: UInt64(n), displayGeneration: 0, connectionNamespace: 1)
            _ = await waitUntil(2) { pruneTransport.recordedRequests.count == n && !pruneAdapter.isBusy }
        }
        let lastBody = try XCTUnwrap(pruneTransport.recordedRequests.last?.jsonBody())
        let lastMsgs = try XCTUnwrap(lastBody["messages"] as? [[String: Any]])
        let firstUserContent = try XCTUnwrap(lastMsgs.first?["content"] as? [[String: Any]])
        XCTAssertTrue(firstUserContent.contains { ($0["text"] as? String) == "[earlier screenshot omitted]" })
        XCTAssertFalse(firstUserContent.contains { ($0["type"] as? String) == "image" })
    }

    // MARK: - 5. Per-Provider Keys, Validator & Voice Auto-Fallback

    func testPerProviderKeyStoreAndValidatorAndVoicePreservation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("keys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = ProviderKeyVault(directory: dir)
        try vault.save("sk-openai-1111111111111111", for: .openAIResponses)
        try vault.save("sk-ant-22222222222222222", for: .anthropic)
        try vault.save("AIzaSy33333333333333333333", for: .gemini)
        try vault.save("sk-or-v1-4444444444444444", for: .openRouter)

        XCTAssertEqual(try vault.load(.openAIResponses), "sk-openai-1111111111111111")
        XCTAssertEqual(try vault.load(.anthropic), "sk-ant-22222222222222222")
        XCTAssertEqual(try vault.load(.gemini), "AIzaSy33333333333333333333")
        XCTAssertEqual(try vault.load(.openRouter), "sk-or-v1-4444444444444444")
        XCTAssertEqual(APIKeyValidator.masked("sk-ant-22222222222222222"), "sk-ant-…2222")
        XCTAssertEqual(APIKeyValidator.masked("sk-or-v1-4444444444444444"), "sk-or-…4444")

        // Launch defaults: single OpenAI key keeps Terra Fast + GPT-Live-Transcribe
        let openAILaunch = AppLaunch.parsePreferences(["app"], hasKey: true)
        XCTAssertEqual(openAILaunch.model.provider, .openAIResponses)
        XCTAssertEqual(openAILaunch.model.modelID, "gpt-6.1-terra")
        XCTAssertEqual(openAILaunch.transcriptionBackend, .gptLiveTranscribe)

        // Saved Anthropic provider without OpenAI key preserves Anthropic and switches voice to Apple On-Device
        var savedAnt = CompanionPreferences()
        savedAnt.model = .defaultAnthropic
        savedAnt.transcriptionBackend = .gptLiveTranscribe
        savedAnt.voiceMode = .native
        let antLaunch = AppLaunch.parsePreferences(["app"], hasKey: true, saved: savedAnt, hasOpenAIKey: false)
        XCTAssertEqual(antLaunch.model.provider, .anthropic)
        XCTAssertTrue(antLaunch.model.allowNetworkTransmission)
        XCTAssertEqual(antLaunch.transcriptionBackend, .appleOnDevice)
        XCTAssertEqual(antLaunch.voiceMode, .transcribe)

        // Saved Local server launches live without any key
        var savedLocal = CompanionPreferences()
        savedLocal.model = .defaultLocalCompatible
        savedLocal.model.modelID = "qwen2.5vl:7b"
        let localLaunch = AppLaunch.parsePreferences(["app"], hasKey: false, saved: savedLocal, hasOpenAIKey: false)
        XCTAssertEqual(localLaunch.model.provider, .customCompatible)
        XCTAssertTrue(localLaunch.model.allowNetworkTransmission)
        XCTAssertEqual(localLaunch.transcriptionBackend, .appleOnDevice)

        // Validator supports Anthropic, Gemini, OpenRouter, and keyless Local model discovery
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MultiProviderMockURLProtocol.self]
        let v = APIKeyValidator(session: URLSession(configuration: config))

        MultiProviderMockURLProtocol.respond = (200, Data(#"{"data":[{"id":"claude-sonnet-5-5"}]}"#.utf8))
        let antRes = await v.check(provider: .anthropic, rawKey: "sk-ant-test-0000000000001234", endpointURL: ModelProviderKind.anthropic.defaultEndpointURL, modelID: "claude-sonnet-5-5")
        XCTAssertEqual(antRes.result, .connected)
        XCTAssertEqual(MultiProviderMockURLProtocol.lastHeaders["x-api-key"], "sk-ant-test-0000000000001234")

        MultiProviderMockURLProtocol.respond = (200, Data(#"{"models":[{"name":"models/gemini-3.8-flash"}]}"#.utf8))
        let gemRes = await v.check(provider: .gemini, rawKey: "AIzaSyTestFakeKey0000001234", endpointURL: ModelProviderKind.gemini.defaultEndpointURL, modelID: "gemini-3.8-flash")
        XCTAssertEqual(gemRes.result, .connected)
        XCTAssertEqual(MultiProviderMockURLProtocol.lastHeaders["x-goog-api-key"], "AIzaSyTestFakeKey0000001234")

        MultiProviderMockURLProtocol.respond = (200, Data(#"{"data":[{"id":"qwen2.5vl:7b"},{"id":"llama3.2-vision"}]}"#.utf8))
        let localRes = await v.check(provider: .customCompatible, rawKey: "", endpointURL: "http://127.0.0.1:11434/v1/chat/completions", modelID: "")
        XCTAssertEqual(localRes.result, .connected)
        XCTAssertEqual(localRes.discoveredModels, ["qwen2.5vl:7b", "llama3.2-vision"])
        XCTAssertEqual(MultiProviderMockURLProtocol.lastURL?.absoluteString, "http://127.0.0.1:11434/v1/models")
    }

    @MainActor
    func testSwitchingToAnthropicNeverLeaksKeyToOpenAIVoiceOrPillSummarizer() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.setProviderConfiguration(.defaultAnthropic, apiKey: "sk-ant-test-0000000000001234")
        XCTAssertEqual(ctrl.preferences.model.provider, .anthropic)
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .appleOnDevice)
        XCTAssertNil(ctrl.effectiveOpenAIAPIKey, "Anthropic key must never be used as an OpenAI key")
    }

    @MainActor
    func testSwitchingWithSavedOpenAIKeyUsesOnDeviceVoiceAndKeepsLocalRequestsLocal() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.setProviderConfiguration(.preferredTerraFast, apiKey: "fixture-openai")
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .gptLiveTranscribe)
        ctrl.setProviderConfiguration(.defaultAnthropic, apiKey: "fixture-anthropic")
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .appleOnDevice)
        ctrl.preferences.transcriptionBackend = .gptLiveTranscribe
        var local = ModelConfiguration.defaultLocalCompatible
        local.modelID = "fixture-model"
        ctrl.setProviderConfiguration(local, apiKey: nil)
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .appleOnDevice)
        XCTAssertNil(ctrl.effectiveOpenAIAPIKey)
        var saved = ctrl.preferences
        saved.transcriptionBackend = .gptLiveTranscribe
        let relaunched = AppLaunch.parsePreferences(["app"], hasKey: false, saved: saved, hasOpenAIKey: true)
        XCTAssertEqual(relaunched.transcriptionBackend, .appleOnDevice)
        ctrl.setProviderConfiguration(.preferredTerraFast, apiKey: "fixture-openai")
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .gptLiveTranscribe)
    }

    // MARK: - 6. Hardened Keyboard Shortcut Safety Gate

    @MainActor
    func testGuideOnlySurvivesRelaunchAndAppliesToMainAndHelperActions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = LiveCompanionController()
        before.preferencesFile = url
        before.isSessionRunning = true
        let epoch = before.coordinator.stateEpoch
        before.preferences.guideOnly = true
        XCTAssertFalse(before.isSessionRunning)
        XCTAssertGreaterThan(before.coordinator.stateEpoch, epoch)

        let stored = try XCTUnwrap(PreferencesStore.load(from: url))
        let prefs = AppLaunch.parsePreferences(["app"], hasKey: false, saved: stored)
        XCTAssertTrue(prefs.guideOnly)
        XCTAssertFalse(prefs.readOnlyGuidanceOnly)
        let controller = LiveCompanionController(preferences: prefs)
        let obs = controller.publishFreshFixtureObservation()
        for (i, kind) in [CommandKind.openApp, .click, .hotkey, .text, .drag, .scroll].enumerated() {
            let id = "guided-\(i)"
            let outcome = controller.coordinator.ingest(
                CommandUpdate(sequenceID: UInt64(i + 1), commandID: id, op: .ready, kind: kind,
                              sourceFrameID: obs.frameID, payload: CommandPayload()),
                liveObservation: obs
            )
            XCTAssertEqual(outcome, .rejected(commandID: id, reason: .readOnlyModeActive))
            let proposal = ValidatedActionProposal(
                commandID: id, toolCallID: id, kind: kind, sourceObservation: obs,
                validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(), payload: CommandPayload(),
                targetPointCG: nil, approvedByReview: nil)
            let result = await controller.executeHelperAction(proposal: proposal, pointsCG: []).receipt
            XCTAssertEqual(result.refusalCode, "guide_only")
        }
        controller.preferences.guideOnly = false
        let hotkey = ValidatedActionProposal(
            commandID: "quit", toolCallID: "quit", kind: .hotkey, sourceObservation: obs,
            validatedAtMonotonicNS: LiveClock.monotonicNanoseconds(),
            payload: CommandPayload(hotkeyChord: "cmd+q"), targetPointCG: nil, approvedByReview: nil)
        let result = await controller.executeHelperAction(proposal: hotkey, pointsCG: []).receipt
        XCTAssertEqual(result.refusalCode, "review_required")
    }

    func testDestructiveKeyboardShortcutsRequireActionReviewWhileBenignChordsPass() {
        let coordinator = LiveSessionCoordinator()
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 10, windowTitle: "Mail", windowBoundsCG: Self.notesRect,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: Self.notesRect, imagePixelSize: Self.notesRect.size),
            snapshotID: "s1", regionRevision: 1, targetRegionHash: 1
        )
        coordinator.registerObservation(obs)

        var seq: UInt64 = 1
        func ingestKey(_ chord: String) -> CommandIngestionOutcome {
            defer { seq += 1 }
            return coordinator.ingest(
                CommandUpdate(sequenceID: seq, commandID: "key-\(seq)", op: .ready, kind: .hotkey, sourceFrameID: 1,
                              payload: CommandPayload(hotkeyChord: chord)),
                liveObservation: obs
            )
        }

        // Guarded shortcuts require review
        for (chord, expectedText) in [
            ("cmd+q", "Quit app"),
            ("command + q", "Quit app"),
            ("cmd+w", "Close window"),
            ("cmd+opt+q", "Quit app"),
            ("cmd+opt+w", "Close window"),
            ("return, cmd+q", "Quit app"),
            ("cmd+backspace", "Delete or move to Trash"),
            ("cmd+shift+backspace", "Empty Trash"),
            ("cmd+opt+esc", "Force quit"),
            ("cmd+shift+d", "Send message")
        ] {
            let outcome = ingestKey(chord)
            guard case .reviewRequired(let review) = outcome else {
                XCTFail("Expected reviewRequired for \(chord), got \(outcome)")
                continue
            }
            XCTAssertTrue(review.summary.contains(expectedText), "Expected '\(expectedText)' in '\(review.summary)'")
            _ = coordinator.resolvePendingReview(decision: .denied)
        }

        // Benign shortcuts pass immediately without review
        for safeChord in ["cmd+c", "cmd+v", "cmd+s", "cmd+l", "cmd+tab", "cmd+space", "ctrl+right", "return", "left,down,left"] {
            let outcome = ingestKey(safeChord)
            guard case .actionReady = outcome else {
                XCTFail("Expected actionReady for benign shortcut \(safeChord), got \(outcome)")
                continue
            }
        }
    }

    // MARK: - 7. Per-App Notes Privacy, Scoping & Guide-Only Context

    @MainActor
    func testPerAppNotesAreScopedToActiveAppsAndGuideModeAnnouncesItself() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("app-notes.json")

        var notes = AppNotesStore.addNote("Sign emails with 'Best, Sam'", forApp: "Mail", in: [:])
        notes = AppNotesStore.addNote("Keep replies under two sentences", forApp: "Slack", in: notes)
        AppNotesStore.save(notes, to: url)
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
        XCTAssertEqual(perms, 0o600)
        XCTAssertEqual(AppNotesStore.load(from: url), notes)

        // Matching section includes ONLY visible apps and includes non-overridable safety guardrail
        let mailOnly = try XCTUnwrap(AppNotesStore.promptSection(forActiveApps: ["Mail [mail]", "Finder"], notes: notes))
        XCTAssertTrue(mailOnly.contains("Mail: Sign emails with 'Best, Sam'"))
        XCTAssertFalse(mailOnly.contains("Slack"), "Notes for non-visible apps must never be sent")
        XCTAssertTrue(mailOnly.contains("never skip confirmations"))
        XCTAssertNil(AppNotesStore.promptSection(forActiveApps: ["Safari [default browser]"], notes: notes))

        // Controller injects matching notes + Guide-only instruction into deskMap when enabled
        let jpeg = try makeJPEG()
        let d = makeScriptedDriver(appName: "Mail")
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        ctrl.appNotes = notes
        ctrl.preferences.readOnlyGuidanceOnly = true
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
        let screen = try await ctrl.observeScreen()
        let ctx = try XCTUnwrap(screen.observation.desktopContext)
        XCTAssertTrue(ctx.contains("Mail: Sign emails with 'Best, Sam'"))
        XCTAssertFalse(ctx.contains("Slack"))
        XCTAssertTrue(ctx.contains("Guide-only mode is active"))

        // Disabling appNotesEnabled suppresses notes completely
        ctrl.preferences.appNotesEnabled = false
        let screenNoNotes = try await ctrl.observeScreen()
        XCTAssertFalse(screenNoNotes.observation.desktopContext?.contains("Sign emails") ?? true)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSharedAppOmitsUnrelatedDesktopMetadataAfterPreferenceReplacement() async throws {
        let prefs = AppLaunch.parsePreferences(["app", "--share-app", "org.example.Shared"], hasKey: false)
        let ctrl = LiveCompanionController(preferences: prefs, transcriber: OfflineStubTranscriber())
        let jpeg = try makeJPEG()
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        let driver = ComputahProcessClient(transport: makeScriptedDriver(appName: "PrivateMail"))
        await ctrl.startLiveSession(driver: driver)
        ctrl.preferences = CompanionPreferences()
        XCTAssertTrue(ctrl.preferences.guideOnly)
        let screen = try await ctrl.observeScreen()
        XCTAssertEqual(screen.observation.windowTitle, "org.example.Shared")
        let context = try XCTUnwrap(screen.observation.desktopContext)
        XCTAssertTrue(context.contains("org.example.Shared"))
        XCTAssertFalse(context.contains("PrivateMail"))
        XCTAssertFalse(context.contains("Running apps"))
        await ctrl.stopLiveSession()
    }

    // MARK: - 8. Mid-Turn Follow-Up on HTTP Provider & Headless UI Instantiation

    @MainActor
    func testHTTPProviderFollowUpCancelsInFlightStreamAndReplansCleanly() async throws {
        let jpeg = try makeJPEG()
        let http = MockLiveHTTPStreamTransport()
        // Slow first stream that gets superseded mid-turn
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_slow", "usage": ["input_tokens": 500]]]),
            ("content_block_start", ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": "toolu_old", "name": "click", "input": [:]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": "{\"x\":0.1"]]),
            ("content_block_stop", ["type": "content_block_stop", "index": 0]),
            ("message_stop", ["type": "message_stop"])
        ], delayPerLineNS: 120_000_000)
        // Fast second stream for the follow-up instruction
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_new", "usage": ["input_tokens": 600]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Switched."]]),
            ("message_stop", ["type": "message_stop"])
        ])

        var cfg = ModelConfiguration.defaultAnthropic
        cfg.allowNetworkTransmission = true
        let adapter = HTTPStreamingModelAdapter(configuration: cfg, runtimeAPIKey: "sk-ant-test-0000000000001234", transport: http)
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 1, windowBoundsCG: Self.mainBounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: Self.mainBounds, imagePixelSize: Self.mainBounds.size),
            snapshotID: "s1", regionRevision: 1, targetRegionHash: 1
        )
        let frame = CapturedFrame(frameID: 1, width: 64, height: 40, windowID: 1, windowBoundsCG: Self.mainBounds, displayID: 1, displayScale: 2, lumaGrid16x16: [], targetCropHash: 1, jpegData: jpeg)

        let started = expectation(description: "tool call is open")
        adapter.onToolCallStarted = { started.fulfill() }
        await adapter.submitInstruction("Click the left button", observation: obs, frame: frame, deicticCrop: nil, steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        await fulfillment(of: [started], timeout: 4)

        await adapter.submitInstruction("Actually cancel that", observation: obs, frame: frame, deicticCrop: nil, steeringRevision: 2, displayGeneration: 0, connectionNamespace: 1)
        let settled = await waitUntil(3) { http.recordedRequests.count == 2 && !adapter.isBusy }
        XCTAssertTrue(settled)
        let followup = try XCTUnwrap(http.recordedRequests.last?.jsonBody()?["messages"] as? [[String: Any]])
        let blocks = followup.flatMap { $0["content"] as? [[String: Any]] ?? [] }
        XCTAssertFalse(blocks.contains { $0["tool_use_id"] as? String == "toolu_old" })
        XCTAssertFalse(blocks.contains { $0["id"] as? String == "toolu_old" })
    }
}

final class MultiProviderMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (Int, Data) = (200, Data())
    nonisolated(unsafe) static var lastURL: URL?
    nonisolated(unsafe) static var lastHeaders: [String: String] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lastURL = request.url
        Self.lastHeaders = request.allHTTPHeaderFields ?? [:]
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.respond.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.respond.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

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

    private func observation(windowID: UInt64 = 1, title: String = "Notes", bounds: CGRect = mainBounds) -> Observation {
        Observation.fixture(windowID: windowID, title: title, bounds: bounds, primaryHeight: 900, snapshotID: "s1")
    }

    private func makeScriptedDriver(appName: String = "Notes", bounds: CGRect = notesRect) -> MockComputahNDJSONTransport {
        FakeComputahRPC.scriptedDriver(
            displays: { [FakeComputahRPC.display(1, Self.mainBounds, main: true)] },
            windows: { [FakeComputahRPC.window(id: 10, pid: 101, title: appName, bounds: bounds, focused: true)] },
            apps: { [FakeComputahRPC.app(101, name: appName, appID: "com.apple.\(appName.lowercased())")] }
        )
    }

    @MainActor
    private func makeLiveController(
        config: ModelConfiguration,
        transport: MockLiveHTTPStreamTransport,
        apiKey: String? = nil,
        budget: LiveBudget? = nil,
        appName: String = "Notes",
        windowBounds: CGRect = notesRect
    ) async -> (ctrl: LiveCompanionController, adapter: HTTPStreamingModelAdapter, driver: MockComputahNDJSONTransport) {
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
        let adapter = HTTPStreamingModelAdapter(configuration: config, runtimeAPIKey: apiKey, transport: transport)
        adapter.budget = budget
        var prefs = CompanionPreferences()
        prefs.model = config
        prefs.transcriptionBackend = .appleOnDevice
        let d = makeScriptedDriver(appName: appName, bounds: windowBounds)
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: adapter,
                                           transcriber: OfflineStubTranscriber(), runtimeAPIKey: apiKey, budget: budget)
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, Self.mainBounds) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
        return (ctrl, adapter, d)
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
            var cfg = ModelConfiguration.defaultLocalCompatible
            cfg.modelID = "fixture"
            cfg.allowNetworkTransmission = true
            let (ctrl, adapter, d) = await makeLiveController(config: cfg, transport: http, windowBounds: Self.mainBounds)
            let receipts = ctrl.receipts()
            ctrl.submitOrSteerPrompt("Check the message")
            let stopped = await waitUntil { !ctrl.isSessionRunning }
            XCTAssertTrue(stopped)
            XCTAssertEqual(ctrl.issue?.title, "Reply cut short")
            XCTAssertNil(ctrl.overlayEngine.label(id: "assistant-reply"))
            XCTAssertTrue(receipts.get().isEmpty)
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
            let gotEnd = await waitUntil { !ended.get().isEmpty }
            XCTAssertTrue(gotEnd, config.provider.shortName)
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
            let sawLatency = await waitUntil { began.get() }
            XCTAssertTrue(sawLatency)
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
        let http = MockLiveHTTPStreamTransport()
        var cfg = ModelConfiguration.defaultLocalCompatible
        cfg.allowNetworkTransmission = true
        cfg.modelID = "fixture"
        let (ctrl, _, driver) = await makeLiveController(config: cfg, transport: http, windowBounds: Self.mainBounds)
        var receipts = [ComputahActionReceipt]()
        ctrl.onActionReceipt = { receipts.append($0) }
        for text in ["next tab", "scroll down", "previous tab", "Scroll up a bit."] {
            let before = receipts.count
            ctrl.submitOrSteerPrompt(text)
            let done = await waitUntil(2) { !ctrl.isSessionRunning }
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
        let (ctrl, _, d) = await makeLiveController(config: cfg, transport: http, apiKey: "sk-ant-test-0000000000001234", budget: budget)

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
        let (ctrl, _, _) = await makeLiveController(config: cfg, transport: http, apiKey: "AIzaSyTestFakeGeminiKey0000001234")

        ctrl.submitOrSteerPrompt("Show a flight summary widget")
        let finished = await waitUntil(4) { http.recordedRequests.count == 2 && !ctrl.isSessionRunning }
        XCTAssertTrue(finished)

        let req1 = try XCTUnwrap(http.recordedRequests.first)
        XCTAssertEqual(req1.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:streamGenerateContent?alt=sse")
        XCTAssertFalse(req1.url?.absoluteString.contains("AIza") ?? true, "Gemini API key must never appear in URL")
        XCTAssertEqual(req1.headers["x-goog-api-key"], "AIzaSyTestFakeGeminiKey0000001234")

        // Gemini tool schema must not contain additionalProperties, array type unions, or empty/missing OBJECT properties.
        let body1Data = try XCTUnwrap(req1.bodyData)
        XCTAssertFalse(String(decoding: body1Data, as: UTF8.self).contains("additionalProperties"))
        let body1 = try XCTUnwrap(req1.jsonBody())
        func assertGeminiSchemaValid(_ node: Any) {
            if let dict = node as? [String: Any] {
                if let typeVal = dict["type"] {
                    XCTAssertTrue(typeVal is String, "Gemini rejects non-scalar JSON Schema type: \(typeVal)")
                    if (typeVal as? String)?.lowercased() == "object" {
                        let props = dict["properties"] as? [String: Any]
                        XCTAssertTrue(props != nil && !(props?.isEmpty ?? true), "Gemini rejects OBJECT without non-empty properties: \(dict)")
                    }
                }
                for value in dict.values { assertGeminiSchemaValid(value) }
            } else if let arr = node as? [Any] {
                for item in arr { assertGeminiSchemaValid(item) }
            }
        }
        assertGeminiSchemaValid(body1["tools"] ?? [])
        let decls = try XCTUnwrap(((body1["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        let cancelDecl = try XCTUnwrap(decls.first { ($0["name"] as? String) == "cancel_confirm" })
        XCTAssertNil(cancelDecl["parameters"], "parameterless Gemini tools must omit empty OBJECT parameters")
        let clickProps = try XCTUnwrap((decls.first { ($0["name"] as? String) == "click" }?["parameters"] as? [String: Any])?["properties"] as? [String: Any])
        let reviewSchema = try XCTUnwrap(clickProps["review"] as? [String: Any])
        XCTAssertEqual(reviewSchema["type"] as? String, "string")
        XCTAssertEqual(reviewSchema["nullable"] as? Bool, true)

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
        let (ctrl1, _, d1) = await makeLiveController(config: orCfg, transport: orTransport, apiKey: "sk-or-v1-test-0000000000009999")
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
        let (ctrl2, localAdapter, _) = await makeLiveController(config: localCfg, transport: localTransport, apiKey: nil, budget: localBudget)
        XCTAssertNoThrow(try localAdapter.validateRequestPreconditions())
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
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
        let obs = observation()
        let frame = CapturedFrame(frameID: 1, width: 64, height: 40, jpegData: jpeg)
        for n in 1...4 {
            await pruneAdapter.submitInstruction("Turn \(n)", observation: obs, frame: frame, deicticCrop: nil, steeringRevision: UInt64(n), displayGeneration: 0, connectionNamespace: 1)
            let settled = await waitUntil(2) { pruneTransport.recordedRequests.count == n && !pruneAdapter.isBusy }
            XCTAssertTrue(settled)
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

        let dirPerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int)
        XCTAssertEqual(dirPerms & 0o777, 0o700)
        let openAIFile = APIKeyStore.fileURL(for: .openAIResponses, directory: dir)
        let filePerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: openAIFile.path)[.posixPermissions] as? Int)
        XCTAssertEqual(filePerms & 0o777, 0o600)

        XCTAssertEqual(try vault.load(.openAIResponses), "sk-openai-1111111111111111")
        XCTAssertEqual(try vault.load(.anthropic), "sk-ant-22222222222222222")
        XCTAssertEqual(try vault.load(.gemini), "AIzaSy33333333333333333333")
        XCTAssertEqual(try vault.load(.openRouter), "sk-or-v1-4444444444444444")
        XCTAssertNil(try vault.load(.offlineRehearsal))
        try vault.save(nil, for: .openAIResponses)
        XCTAssertNil(try vault.load(.openAIResponses))
        XCTAssertFalse(FileManager.default.fileExists(atPath: openAIFile.path))
        XCTAssertEqual(try vault.load(.gemini), "AIzaSy33333333333333333333")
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
        let http = MockHTTP()
        let v = APIKeyValidator(session: http.session)

        http.setResponse(200, #"{"data":[{"id":"claude-sonnet-5-5"}]}"#)
        let antRes = await v.check(provider: .anthropic, rawKey: "sk-ant-test-0000000000001234", endpointURL: ModelProviderKind.anthropic.defaultEndpointURL, modelID: "claude-sonnet-5-5")
        XCTAssertEqual(antRes.result, .connected)
        XCTAssertEqual(http.lastHeaders["x-api-key"], "sk-ant-test-0000000000001234")

        http.setResponse(200, #"{"models":[{"name":"models/gemini-3.8-flash"}]}"#)
        let gemRes = await v.check(provider: .gemini, rawKey: "AIzaSyTestFakeKey0000001234", endpointURL: ModelProviderKind.gemini.defaultEndpointURL, modelID: "gemini-3.8-flash")
        XCTAssertEqual(gemRes.result, .connected)
        XCTAssertEqual(http.lastHeaders["x-goog-api-key"], "AIzaSyTestFakeKey0000001234")

        http.setResponse(200, #"{"data":[{"id":"qwen2.5vl:7b"},{"id":"llama3.2-vision"}]}"#)
        let localRes = await v.check(provider: .customCompatible, rawKey: "", endpointURL: "http://127.0.0.1:11434/v1/chat/completions", modelID: "")
        XCTAssertEqual(localRes.result, .connected)
        XCTAssertEqual(localRes.discoveredModels, ["qwen2.5vl:7b", "llama3.2-vision"])
        XCTAssertEqual(http.lastURL?.absoluteString, "http://127.0.0.1:11434/v1/models")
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
                payload: CommandPayload(),
                targetPointCG: nil, approvedByReview: nil)
            let result = await controller.executeHelperAction(proposal).receipt
            XCTAssertEqual(result.refusalCode, "guide_only")
        }
        controller.preferences.guideOnly = false
        let hotkey = ValidatedActionProposal(
            commandID: "quit", toolCallID: "quit", kind: .hotkey, sourceObservation: obs,
            payload: CommandPayload(hotkeyChord: "cmd+q"), targetPointCG: nil, approvedByReview: nil)
        let result = await controller.executeHelperAction(hotkey).receipt
        XCTAssertEqual(result.refusalCode, "review_required")
    }

    func testDestructiveKeyboardShortcutsRequireActionReviewWhileBenignChordsPass() {
        let coordinator = LiveSessionCoordinator()
        let obs = observation(windowID: 10, title: "Mail", bounds: Self.notesRect)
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

        // Click review gate aligns with isConsequential: phrases, guarded names, CJK labels, and underscore-joined tokens.
        for label in ["Place Order", "Don't Save", "Quit", "Close window", "发送", "删除", "delete_account"] {
            XCTAssertTrue(coordinator.shouldRequireActionReview(kind: .click, payload: CommandPayload(targetLabel: label)),
                          "Expected review required for consequential label '\(label)'")
        }
        XCTAssertFalse(coordinator.shouldRequireActionReview(kind: .click, payload: CommandPayload(targetLabel: "Cancel")))
        XCTAssertTrue(ControlUnderPoint(role: "AXSearchField", name: "Search", frame: .zero, isControl: true, value: "cats").isFilledOneLineField)
        XCTAssertEqual(SecretScrubber.scrub("wss://alice:s3cr3t@relay.example.com/ws"), "wss://alice:[redacted]@relay.example.com/ws")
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
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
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
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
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
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
        let http = MockLiveHTTPStreamTransport()
        // Slow first stream that gets superseded mid-turn
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_slow", "usage": ["input_tokens": 500]]]),
            ("content_block_start", ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": "toolu_old", "name": "click", "input": [:]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": "{\"x\":0.1"]]),
            ("content_block_stop", ["type": "content_block_stop", "index": 0]),
            ("message_stop", ["type": "message_stop"])
        ], delayPerLineNS: 20_000_000)
        // Fast second stream for the follow-up instruction
        http.enqueueAnthropicSSE([
            ("message_start", ["type": "message_start", "message": ["id": "msg_new", "usage": ["input_tokens": 600]]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Switched."]]),
            ("message_stop", ["type": "message_stop"])
        ])

        var cfg = ModelConfiguration.defaultAnthropic
        cfg.allowNetworkTransmission = true
        let adapter = HTTPStreamingModelAdapter(configuration: cfg, runtimeAPIKey: "sk-ant-test-0000000000001234", transport: http)
        let obs = observation()
        let frame = CapturedFrame(frameID: 1, width: 64, height: 40, jpegData: jpeg)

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

    @MainActor
    func testTheSpendCapSettingDrivesTheBudget() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(CompanionPreferences().spendCapUSD, 30)
        let budget = LiveBudget(capUSD: 999, fileURL: url)
        var prefs = CompanionPreferences()
        prefs.spendCapUSD = 0.0001
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, transcriber: OfflineStubTranscriber(), budget: budget)
        XCTAssertEqual(budget.capUSD, 0.0001)
        budget.record(usage: ["input_tokens": 1_000, "output_tokens": 0], model: "gpt-6.1-terra", tier: .default)
        XCTAssertFalse(budget.allowsMore)
        ctrl.preferences.spendCapUSD = 50
        XCTAssertEqual(budget.capUSD, 50)
        XCTAssertTrue(budget.allowsMore)
    }

    func testHTTPAdapterResendUnsentReturnsFalseOnPreconditionFailureAndPreservesToolFollowUp() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("http-resend-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = LiveBudget(capUSD: 0, fileURL: url)

        // 1. Precondition failure (missing model ID) must return false, not true.
        var badConfig = ModelConfiguration.defaultAnthropic
        badConfig.modelID = ""
        let badAdapter = HTTPStreamingModelAdapter(configuration: badConfig, runtimeAPIKey: "sk-test", transport: MockLiveHTTPStreamTransport())
        badAdapter.budget = budget
        await badAdapter.submitInstruction("Hi", observation: observation(), frame: nil, deicticCrop: nil,
                                           steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        XCTAssertTrue(badAdapter.hasUnsentTurn)
        budget.capUSD = 10
        let badSent = await badAdapter.resendUnsent()
        XCTAssertFalse(badSent, "resendUnsent must return false when request preconditions fail")

        // 2. Budget-paused tool output follow-up must preserve onOutputsSent on retry.
        budget.capUSD = 10
        let http = MockLiveHTTPStreamTransport()
        http.enqueueSSE([
            ["type": "message_start", "message": ["usage": ["input_tokens": 100]]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": "t1", "name": "click"]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": #"{"x":0.5,"y":0.5}"#]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
            ["type": "message_stop"],
        ])
        http.enqueueSSE([["type": "message_stop"]])
        let adapter = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, runtimeAPIKey: "sk-test", transport: http)
        adapter.budget = budget
        let outputsSent = TestBox(0)
        adapter.onOutputsSent = { outputsSent.mutate { $0 += 1 } }
        let ready = expectation(description: "tool call ready")
        adapter.setUpdateHandler { u in if u.op == .ready { ready.fulfill() } }
        await adapter.submitInstruction("Click", observation: observation(), frame: nil, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        await fulfillment(of: [ready], timeout: 3)
        let batchFinished = await waitUntil(2) { http.recordedRequests.count == 1 && !adapter.batches.isEmpty && adapter.batches[0].batch.finished }
        XCTAssertTrue(batchFinished)

        budget.capUSD = 0
        await adapter.submitToolOutput(callID: "t1", outputJSON: #"{"ok":true}"#, postActionFrame: nil,
                                       observation: observation(), steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        XCTAssertTrue(adapter.hasUnsentTurn)
        XCTAssertEqual(outputsSent.get(), 0)

        budget.capUSD = 10
        let resent = await adapter.resendUnsent()
        XCTAssertTrue(resent)
        XCTAssertEqual(outputsSent.get(), 1, "tool output follow-up retry must fire onOutputsSent")
    }

    func testWebSocketResponseFailedClearsUnansweredCallIDs() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        try await adapter.ensureConnected()
        await adapter.submitInstruction("Click", observation: observation(), frame: nil, deicticCrop: nil,
                                        steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"resp_fail"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","output_index":0,"item":{"id":"i1","type":"function_call","call_id":"call_fail_1","name":"click","arguments":""}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","item_id":"i1","arguments":"{\"x\":0.5,\"y\":0.5}"}"#)
        adapter.handleServerEventJSON(#"{"type":"response.failed","response":{"id":"resp_fail","error":{"code":"server_error","message":"boom"}}}"#)
        XCTAssertFalse(adapter.isBusy)
        // A later turn with a fresh call must not be polluted by orphaned call_fail_1 in unansweredCallIDs.
        let before = ws.sentJSONObjects().count
        await adapter.submitInstruction("Next", observation: observation(), frame: nil, deicticCrop: nil,
                                        steeringRevision: 2, displayGeneration: 0, connectionNamespace: 1)
        let sent = ws.sentJSONObjects().dropFirst(before)
        let items = sent.flatMap { ($0["input"] as? [[String: Any]]) ?? [] }
        XCTAssertFalse(items.contains { ($0["call_id"] as? String) == "call_fail_1" },
                       "failed response must remove its call IDs from unansweredCallIDs")
        await adapter.disconnect()
    }

    func testGeminiSkipsThoughtPartsHandlesStreamErrorsAndAnthropicRejectsTruncatedToolCalls() async throws {
        // 1. Gemini skips thought:true parts, bills thought-only tokens across partial chunks, and handles mid-stream error frames + array HTTP errors.
        let gemHTTP = MockLiveHTTPStreamTransport()
        gemHTTP.enqueueSSE([
            ["candidates": [["content": ["parts": [
                ["text": "internal chain of thought", "thought": true],
                ["text": "Done."]
            ]]]], "usageMetadata": ["promptTokenCount": 100, "thoughtsTokenCount": 4000]],
            ["usageMetadata": ["candidatesTokenCount": 1000]]
        ])
        let budgetFile = FileManager.default.temporaryDirectory.appendingPathComponent("gem-budget-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: budgetFile) }
        let gemBudget = LiveBudget(capUSD: 10, fileURL: budgetFile)
        let gemAdapter = HTTPStreamingModelAdapter(configuration: .defaultGemini, transport: gemHTTP)
        gemAdapter.budget = gemBudget
        let texts = TestBox<[String]>([])
        gemAdapter.onTextReply = { text, _ in texts.mutate { $0.append(text) } }
        let gemDone = expectation(description: "gemini finished")
        gemAdapter.onTaskFinished = { gemDone.fulfill() }
        await gemAdapter.submitInstruction("Check", observation: observation(), frame: nil, deicticCrop: nil,
                                           steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        await fulfillment(of: [gemDone], timeout: 3)
        XCTAssertEqual(texts.get(), ["Done."], "Gemini thought:true parts must never leak into assistantText")
        XCTAssertGreaterThan(gemBudget.spentUSD, 0, "Gemini thought-only and candidate tokens must be billed")

        // Multi-line SSE data event + keepalive data line must parse cleanly without poisoning subsequent events.
        let multiHTTP = MockLiveHTTPStreamTransport()
        multiHTTP.enqueue(MockLiveHTTPStreamTransport.ScriptedResponse(lines: [
            "data: ping",
            "data: {",
            "data:   \"candidates\": [{\"content\": {\"parts\": [{\"text\": \"Multi-line OK\"}]}}]",
            "data: }",
            "",
            "data:   [DONE]"
        ]))
        let multiAdapter = HTTPStreamingModelAdapter(configuration: .defaultGemini, transport: multiHTTP)
        let multiTexts = TestBox<[String]>([])
        multiAdapter.onTextReply = { text, _ in multiTexts.mutate { $0.append(text) } }
        let multiDone = expectation(description: "multi-line sse finished")
        multiAdapter.onTaskFinished = { multiDone.fulfill() }
        await multiAdapter.submitInstruction("Check", observation: observation(), frame: nil, deicticCrop: nil,
                                             steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        await fulfillment(of: [multiDone], timeout: 3)
        XCTAssertEqual(multiTexts.get(), ["Multi-line OK"])

        let errHTTP = MockLiveHTTPStreamTransport()
        errHTTP.enqueueSSE([
            ["error": ["code": 429, "status": "RESOURCE_EXHAUSTED", "message": "quota exceeded for sk-secret1234567890123456"]]
        ])
        let errAdapter = HTTPStreamingModelAdapter(configuration: .defaultGemini, runtimeAPIKey: "sk-secret1234567890123456", transport: errHTTP)
        let errs = TestBox<[(String, String)]>([])
        errAdapter.onServerError = { code, msg in errs.mutate { $0.append((code, msg)) } }
        await errAdapter.submitInstruction("Check", observation: observation(), frame: nil, deicticCrop: nil,
                                           steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        let gotErr = await waitUntil(2) { !errs.get().isEmpty }
        XCTAssertTrue(gotErr)
        XCTAssertEqual(errs.get().first?.0, "rate_limit_exceeded")
        XCTAssertFalse(errs.get().first?.1.contains("sk-secret1234567890123456") ?? true)
        let arrayErr = HTTPStreamingModelAdapter.extractHTTPError(
            statusCode: 429,
            body: #"[{"error":{"status":"RESOURCE_EXHAUSTED","message":"slow down"}}]"#
        )
        XCTAssertEqual(arrayErr.code, "rate_limit_exceeded")

        // 2. Anthropic reply truncated at max_tokens after an empty tool_use block must fail as output_truncated and NEVER emit .ready.
        let antHTTP = MockLiveHTTPStreamTransport()
        antHTTP.enqueueSSE([
            ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": "tu_1", "name": "click"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "max_tokens"]]
        ])
        let antAdapter = HTTPStreamingModelAdapter(configuration: .defaultAnthropic, transport: antHTTP)
        let antUpdates = TestBox<[CommandUpdate]>([])
        antAdapter.setUpdateHandler { u in antUpdates.mutate { $0.append(u) } }
        let antErrs = TestBox<[String]>([])
        antAdapter.onServerError = { code, _ in antErrs.mutate { $0.append(code) } }
        await antAdapter.submitInstruction("Click", observation: observation(), frame: nil, deicticCrop: nil,
                                           steeringRevision: 1, displayGeneration: 0, connectionNamespace: 1)
        let gotTrunc = await waitUntil(2) { !antErrs.get().isEmpty }
        XCTAssertTrue(gotTrunc)
        XCTAssertEqual(antErrs.get(), ["output_truncated"])
        XCTAssertTrue(antUpdates.get().filter { $0.op == .ready }.isEmpty, "truncated Anthropic tool_use must never emit .ready")
    }

    func testSpeechContextFiltersBlockedAndExcludedAppsAndCoreEdgeGuardsHold() {
        // SpeechContext never leaks blocked password managers or excluded/non-shared apps.
        let apps: [(bundleID: String?, name: String?, path: String?)] = [
            ("com.1password.1password", "1Password", "/Applications/1Password.app/Contents/MacOS/1Password"),
            ("com.apple.keychainaccess", "Keychain Access", "/System/Applications/Utilities/Keychain Access.app/Contents/MacOS/Keychain Access"),
            ("com.apple.Safari", "Safari", "/Applications/Safari.app/Contents/MacOS/Safari"),
            ("com.apple.Notes", "Notes", "/System/Applications/Notes.app/Contents/MacOS/Notes"),
        ]
        let filtered = SpeechContext.build(languages: ["en"], apps: apps, sharedApplicationID: nil, excludedApplicationIDs: ["com.apple.Notes"])
        XCTAssertEqual(filtered.keywords, ["Clanker", "Safari"])
        let sharedOnly = SpeechContext.build(languages: ["en"], apps: apps, sharedApplicationID: "com.apple.Notes", excludedApplicationIDs: [])
        XCTAssertEqual(sharedOnly.keywords, ["Clanker", "Notes"])

        // Whitespace-padded loopback URLs still classify as local endpoints (HTTP default, WS opt-in).
        XCTAssertTrue(ModelProviderKind.isLocalEndpoint(" http://127.0.0.1:11434/v1 "))
        XCTAssertFalse(ModelProviderKind.isLocalEndpoint("ws://127.0.0.1:8080/v1/responses"))
        XCTAssertTrue(ModelProviderKind.isLocalEndpoint("ws://127.0.0.1:8080/v1/responses", allowWebSocket: true))

        // CLI flag parsing rejects missing --voice argument and never swallows --read-only across any flag.
        XCTAssertEqual(AppLaunch.unknownOption(["Clanker", "--voice", "--read-only"]), "--voice")
        XCTAssertEqual(AppLaunch.unknownOption(["Clanker", "--api-key-file", "--practice"]), "--api-key-file")
        XCTAssertEqual(AppLaunch.unknownOption(["Clanker", "-NSFoo", "--voice"]), "-NSFoo")
        XCTAssertTrue(AppLaunch.parsePreferences(["Clanker", "--voice", "--read-only"], hasKey: true).readOnlyGuidanceOnly)
        XCTAssertTrue(AppLaunch.parsePreferences(["Clanker", "--preset", "--read-only"], hasKey: true, devFlags: true).readOnlyGuidanceOnly)
        XCTAssertNil(AppLaunch.parsePreferences(["Clanker", "--share-app", "--read-only"], hasKey: true).sharedApplicationID)

        // Deictic resolver rejects off-display pointers instead of clamping to the wrong screen edge.
        let obs = observation()
        let log = CursorTrajectoryLog()
        log.record(pointCG: CGPoint(x: 3200, y: 400), atMonotonicNS: 100)
        let utt = TranscriptUtterance(
            itemID: "u-off", text: "click this",
            words: [TimedWord(word: "this", startMonotonicNS: 90, endMonotonicNS: 110)],
            isFinal: true, speechOnsetNS: 90, completedNS: 110
        )
        XCTAssertNil(DeicticPointerResolver().resolve(utterance: utt, cursorLog: log, observation: obs))

        // Gemini HTML widget block using "source" key decodes cleanly.
        let decoded = WidgetBlock.decode(from: ["kind": "html", "source": "<div>hi</div>", "height": 120])
        XCTAssertEqual(decoded, WidgetBlock.html(source: "<div>hi</div>", height: 120))
    }
}

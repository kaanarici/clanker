import XCTest
@testable import ClankerCore

/// Helpers beside the person, what is paid for, and what the log may hold.
@MainActor
final class LiveHelperAndPrivacyTests: LiveTestCase {
    func testAHelperSeesTheScreenAndTypesOnlyWhereItClicked() async throws {
        var prefs = CompanionPreferences()
        prefs.model = .preferredTerraFast
        try await live(driver([Self.notes, Self.mail]), on: [Self.notes, Self.mail], preferences: prefs, key: "test")
        let helper = MockLiveWebSocketTransport()
        ctrl.helperTransportFactory = { helper }
        ctrl.systemFocusedPID = { 101 }
        ctrl.focusedField = { _ in Self.control("AXTextArea", "Reply", value: "hello") }
        _ = try? await ctrl.observeScreen()
        let shown = try XCTUnwrap(ctrl.coordinator.latestObservation).frameID
        _ = ctrl.spawnHelper(name: "Notes", task: "Find the invoice")
        await expect(3) { !turns(on: helper).isEmpty }
        XCTAssertTrue(turns(on: helper).first.map { "\($0)".contains("input_image") } == true, "a helper must not work blind")
        for (id, name, args) in [("t", "type", ["text": "hello"]), ("c", "click", at(1100, 350)), ("t2", "type", ["text": "hello"]), ("r", "key", ["keys": "return"])] as [(String, String, [String: Any])] {
            helper.pushIncomingJSON(["type": "response.created", "response": ["id": "r\(id)"]])
            helper.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "i\(id)", "type": "function_call", "call_id": id, "name": name]])
            // Streamed the way a server does: the point is known, and sent ahead, before the call is complete.
            let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            helper.pushIncomingJSON(["type": "response.function_call_arguments.delta", "item_id": "i\(id)", "delta": json])
            helper.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "i\(id)", "arguments": json])
            helper.pushIncomingJSON(["type": "response.completed", "response": ["id": "r\(id)"]])
            await expect(3, id) { outputItem(id, on: helper) != nil }
        }
        XCTAssertTrue(outputItem("t", on: helper)?.text.contains("no_focused_window") == true, outputItem("t", on: helper)?.text ?? "")
        XCTAssertEqual(outputItem("c", on: helper)?.image, true)
        XCTAssertTrue(outputItem("r", on: helper)?.text.contains("review_required") == true, "a helper can't ask, so it can't send")
        XCTAssertEqual(Set(acts.map(\.lease)), ["lease-20"], "nothing in Notes, where the person is typing")
        XCTAssertEqual(acts.map(\.action), ["click", "type_text"])
        XCTAssertEqual(ctrl.coordinator.latestObservation?.frameID, shown, "the main agent's view stays its own")
    }

    func testEverythingThatCostsMoneyIsCounted() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).json")
        let budget = LiveBudget(capUSD: 10, fileURL: file)
        // A minute of talking, then a long silence with the mic left on.
        let ws = MockLiveWebSocketTransport()
        let ear = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        ear.budget = budget
        try await ear.start()
        func chunk(_ speech: Bool) -> AudioChunk {
            AudioChunk(sequence: 1, captureMonotonicNS: 1, sampleRate: 24_000, pcm16Data: Data(count: 48_000), isSpeech: speech)
        }
        for n in 0..<60 { await ear.appendAudioChunk(chunk(true), speechOnset: n == 0) }
        await ear.commitTurn(endedAtMonotonicNS: 2)
        for _ in 0..<600 { await ear.appendAudioChunk(chunk(false), speechOnset: false) }
        let sent = ws.sentJSONObjects().count
        await ear.appendAudioChunk(chunk(true), speechOnset: true)
        XCTAssertEqual(ws.sentJSONObjects().dropFirst(sent).compactMap { $0["type"] as? String },
                       ["input_audio_buffer.clear", "input_audio_buffer.append", "input_audio_buffer.append"], "the moment before they spoke goes too")
        await ear.stop()
        XCTAssertEqual(budget.spentUSD, 0.017 * 1.3, accuracy: 0.017 * 0.1, "ten minutes of silence are not paid for")

        let before = budget.spentUSD
        let small = PillSummarizer(fetch: { req in
            (Data(#"{"output_text":"yes","usage":{"input_tokens":1000000,"output_tokens":1000000}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        small.budget = budget
        _ = await small.readAnswer("sure", card: "Send", apiKey: "sk-test")
        XCTAssertEqual(budget.spentUSD - before, 0.6, accuracy: 0.001)
        // A server elsewhere is asked what each reply cost; one on this Mac costs nothing.
        for (url, asks) in [("https://llm.example.com/v1", true), ("http://127.0.0.1:1234/v1", false)] {
            var model = ModelConfiguration.defaultLocalCompatible
            model.endpointURL = url
            XCTAssertEqual(HTTPRequestBody(configuration: model, instructions: "", allowHelpers: false).encode([])["stream_options"] != nil, asks, url)
        }
        try? FileManager.default.removeItem(at: file)
    }

    /// Whatever happens in a turn, the log file never holds the key, the request, what was typed or what came back.
    func testTheLogNeverHoldsAKeyOrAnyonesWords() async throws {
        let lines = TestBox<[String]>([])
        LiveCompanionController.logWatch = { l in lines.mutate { $0.append(l) } }
        defer { LiveCompanionController.logWatch = nil }
        let refuse = TestBox(false)
        let d = driver([Self.notes], effect: { _, _ in
            refuse.get() ? ["effect": "refused", "code": "secure_input", "reason": "field holds SENTINEL-reason"] : nil
        })
        try await live(d, on: [Self.notes])
        // The key passes through these on its way to every provider and voice engine. Nothing is connected.
        var settings = CompanionPreferences()
        for provider in ModelProviderKind.configurableLiveProviders {
            settings.model = .defaultConfiguration(for: provider)
            _ = LiveCompanionController.makeAdapter(settings, key: "sk-SENTINEL-key", budget: nil)
        }
        for backend in [TranscriptionBackendKind.gptLiveTranscribe, .appleOnDevice] {
            settings.transcriptionBackend = backend
            _ = LiveCompanionController.makeTranscriber(settings, key: "sk-SENTINEL-key")
        }
        await start("Write SENTINEL-request")
        try await call("a1", "click", at(400, 350))
        try await call("a2", "type", ["text": "SENTINEL-typed"])
        refuse.set(true)
        try await call("a3", "type", ["text": "SENTINEL-again"])
        for (keys, logged) in [("cmd+shift+s", " cmd+shift+s"), ("return", " return"), ("h,u,n,t,e,r", " 6 keys"), ("shift+h", " 1 key"), ("7", " 1 key"), ("hunter2", " 1 key"), ("cmd+hunter2", " 1 key")] {
            XCTAssertEqual(LiveCompanionController.keysForLog(keys), logged)
        }
        ctrl.handleServerError(code: "server_error", message: "SENTINEL-server")
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "v", text: "and SENTINEL-spoken", words: [], isFinal: true, speechOnsetNS: 1, completedNS: 2))
        await ctrl.stopLiveSession()
        let log = lines.get()
        XCTAssertTrue(log.contains { $0.hasPrefix("click") } && log.contains { $0.contains("secure_input") } && log.contains { $0.hasPrefix("voice: final") },
                      "the turn was logged: \(log)")
        XCTAssertEqual(log.filter { $0.contains("SENTINEL") }, [])
    }

    func testHelperKeepsItsOwnObservationAndDisconnectsWhenFinished() async throws {
        var prefs = CompanionPreferences()
        prefs.model = .preferredTerraFast
        let d = driver([Self.notes], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, Self.left)]))
        try await live(d, on: [Self.notes], preferences: prefs, key: "test")
        let capturedDisplays = TestBox<[UInt32]>([])
        ctrl.displayScreenshotProvider = { id in
            capturedDisplays.mutate { $0.append(id) }
            let rect = id == 2 ? Self.left : Self.main
            return (FrameChangeDetector.makeSyntheticJPEG(), Int(rect.width), Int(rect.height), rect)
        }
        let helperWS = MockLiveWebSocketTransport()
        ctrl.helperTransportFactory = { helperWS }
        await start("Work on display 1")

        let spawned = ctrl.spawnHelper(name: "Notes", task: "Click Notes")
        guard case .success = spawned else { return XCTFail("spawn failed") }
        await expect(3, "helper sent its initial turn") { !turns(on: helperWS).isEmpty }

        // Main agent switches to display 2 while helper reply is still in flight; helper must stay pinned to display 1!
        let mainObsBefore = try XCTUnwrap(ctrl.coordinator.latestObservation)
        XCTAssertEqual(mainObsBefore.transform.displayID, 1)
        _ = try await ctrl.observeScreen(displayID: 2)
        XCTAssertEqual(ctrl.coordinator.latestObservation?.transform.displayID, 2)
        capturedDisplays.set([])

        helperWS.pushIncomingJSON(["type": "response.created", "response": ["id": "rh1"]])
        helperWS.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "ih1", "type": "function_call", "call_id": "hc1", "name": "click"]])
        let clickArgs = #"{"x":\#(400.0 / Self.main.width),"y":\#(350.0 / Self.main.height)}"#
        helperWS.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "ih1", "arguments": clickArgs])
        helperWS.pushIncomingJSON(["type": "response.completed", "response": ["id": "rh1"]])
        await expect(3, "helper click lands on display 1 Notes window") { self.acts.count == 1 }
        XCTAssertEqual(acts.first?.lease, "lease-10", "helper must map through its own display-1 observation, not main's display-2")
        await expect(3, "helper answered click") { outputItem("hc1", on: helperWS) != nil }
        XCTAssertEqual(capturedDisplays.get(), [1], "helper post-action capture must stay pinned to display 1")

        // Steering the helper while main is still on display 2 must also keep display 1 grounded:
        // start rh_pre_steer, send steer (which updates lastSent via helperContext(fallback:)), then finish rh_pre_steer
        // as incomplete and open rh_steer_2 so rh_steer_2 snapshots the post-steer TurnContext!
        helperWS.pushIncomingJSON(["type": "response.created", "response": ["id": "rh_pre_steer"]])
        XCTAssertTrue(ctrl.steerHelper(idOrName: "Notes", instruction: "Click once more"))
        await expect(3, "helper received steer turn") {
            helperWS.sentJSONObjects().contains { ($0["type"] as? String) == "response.steer" }
        }
        helperWS.pushIncomingJSON(["type": "response.incomplete", "response": ["id": "rh_pre_steer", "output": []]])
        helperWS.pushIncomingJSON(["type": "response.created", "response": ["id": "rh_steer_2"]])
        helperWS.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "ih2", "type": "function_call", "call_id": "hc2", "name": "click"]])
        helperWS.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "ih2", "arguments": clickArgs])
        helperWS.pushIncomingJSON(["type": "response.completed", "response": ["id": "rh_steer_2"]])
        await expect(3, "steered helper click still lands on display 1") { self.acts.count == 2 }
        XCTAssertEqual(acts.last?.lease, "lease-10")
        await expect(3, "steered helper answered click") { outputItem("hc2", on: helperWS) != nil }
        XCTAssertEqual(capturedDisplays.get(), [1, 1], "steered helper capture must stay pinned to display 1")

        // When helper finishes normally, its WebSocket must disconnect instead of leaking open.
        helperWS.pushIncomingJSON(["type": "response.created", "response": ["id": "rh2"]])
        helperWS.pushIncomingJSON(["type": "response.completed", "response": ["id": "rh2", "output": []]])
        await expect(3, "helper WebSocket disconnects on finish") { helperWS.isClosed }
    }

    func testHelperStopCancelsPendingSteerAndSuspendedActionAndConfirmTurnCancelsCleanly() async throws {
        final class Streams: LiveHTTPStreamTransport, @unchecked Sendable {
            let started = XCTestExpectation(description: "first stream")
            let closed = XCTestExpectation(description: "stream disconnected")
            let unexpected = XCTestExpectation(description: "steer sent after Stop")
            private let lock = NSLock()
            private var opened = false
            func stream(request: URLRequest) async throws -> HTTPStreamResponse {
                let first = lock.withLock { defer { opened = true }; return !opened }
                guard first else { unexpected.fulfill(); throw CancellationError() }
                let lines = AsyncThrowingStream<String, Error> { c in c.onTermination = { [closed] _ in closed.fulfill() } }
                started.fulfill()
                return HTTPStreamResponse(statusCode: 200, lines: lines)
            }
        }
        final class SlowDriver: ComputahDriverBridge, @unchecked Sendable {
            let started = XCTestExpectation(description: "click started")
            let cancelled = XCTestExpectation(description: "click task cancelled")
            let finished = XCTestExpectation(description: "late receipt")
            let gate = AsyncStream<Void>.makeStream()
            func health() async -> ComputahHealthSummary { .init(ok: true, protocolVersion: 1, backend: "test", detail: "") }
            func emergencyStop(leaseID: String?, reason: String) async {}
            func execute(proposal: ValidatedActionProposal, liveObservation: Observation,
                         coordinator: LiveSessionCoordinator) async -> ComputahActionReceipt {
                await withTaskCancellationHandler {
                    started.fulfill()
                    for await _ in gate.stream { break }
                } onCancel: { self.cancelled.fulfill() }
                finished.fulfill()
                return .init(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                             method: "act", elapsedMS: 1, refusalCode: nil, message: "clicked")
            }
        }

        // 1. Stop before steer runs never opens a second HTTP stream.
        let http = Streams()
        http.unexpected.isInverted = true
        var httpPrefs = CompanionPreferences()
        httpPrefs.model = .defaultAnthropic
        let httpCtrl = LiveCompanionController(preferences: httpPrefs, modelAdapter: HTTPStreamingModelAdapter(
            configuration: httpPrefs.model, runtimeAPIKey: "test", transport: MockLiveHTTPStreamTransport(), allowHelpers: true))
        httpCtrl.runtimeAPIKey = "test"
        httpCtrl.helperHTTPTransportFactory = { http }
        httpCtrl.publishFreshFixtureObservation()
        let h1 = try httpCtrl.spawnHelper(name: "Docs", task: "Summarize changes").get()
        await fulfillment(of: [http.started], timeout: 2)
        XCTAssertTrue(httpCtrl.steerHelper(idOrName: h1.id, instruction: "Include costs"))
        httpCtrl.stopHelper(id: h1.id)
        await fulfillment(of: [http.closed], timeout: 2)
        await fulfillment(of: [http.unexpected], timeout: 0.15)

        // 2. Stop cancels a suspended driver action and ignores any late receipt.
        let socket = MockLiveWebSocketTransport()
        let driver = SlowDriver()
        defer { driver.gate.continuation.finish() }
        var wsPrefs = CompanionPreferences()
        wsPrefs.model = .preferredTerraFast
        let wsCtrl = LiveCompanionController(preferences: wsPrefs, modelAdapter: OpenAIResponsesWebSocketAdapter(
            configuration: wsPrefs.model, runtimeAPIKey: "test", transport: MockLiveWebSocketTransport(), allowHelpers: true))
        wsCtrl.runtimeAPIKey = "test"
        wsCtrl.helperTransportFactory = { socket }
        wsCtrl.activeDriver = driver
        wsCtrl.publishFreshFixtureObservation()
        let h2 = try wsCtrl.spawnHelper(name: "Search", task: "Click the result").get()
        await expect(2) { !socket.sentJSONObjects().isEmpty }
        socket.pushIncomingJSON(["type": "response.created", "response": ["id": "r"]])
        socket.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "i", "type": "function_call", "call_id": "c", "name": "click"]])
        socket.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "i", "arguments": #"{"x":0.5,"y":0.5}"#])
        socket.pushIncomingJSON(["type": "response.completed", "response": ["id": "r"]])
        await fulfillment(of: [driver.started], timeout: 2)
        wsCtrl.stopHelper(id: h2.id)
        await fulfillment(of: [driver.cancelled], timeout: 1)
        driver.gate.continuation.finish()
        await fulfillment(of: [driver.finished], timeout: 2)
        XCTAssertTrue(wsCtrl.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds()).helpers.first { $0.id == h2.id }?.ripples.isEmpty ?? true)
        XCTAssertEqual(socket.sentJSONObjects().count, 1, "A late receipt must not start another turn")

        // 3. ConfirmTurn cancelled before or during acquire never hangs and never blocks later waiters.
        let turn = ConfirmTurn()
        let acquired = await turn.acquire(ownerID: "main", isMain: true)
        XCTAssertTrue(acquired)
        let pre = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await turn.acquire(ownerID: "helper-pre", isMain: false)
        }
        let preGot = await pre.value
        XCTAssertFalse(preGot)
        let queued = Task { await turn.acquire(ownerID: "helper-wait", isMain: false) }
        let queuedWait = await waitUntilAsync(2) { await turn.waitingCount == 1 }
        XCTAssertTrue(queuedWait)
        queued.cancel()
        let queuedGot = await queued.value
        XCTAssertFalse(queuedGot)
        await turn.release(ownerID: "main")
        let nextGot = await turn.acquire(ownerID: "helper-next", isMain: false)
        XCTAssertTrue(nextGot)
        await turn.release(ownerID: "helper-next")
    }
}

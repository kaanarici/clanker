import XCTest
@testable import ClankerCore

@MainActor
final class NamedAppQuitTests: XCTestCase {
    private func controller(secure: Bool = false, locked: Bool = false) -> (LiveCompanionController, MockLiveHTTPStreamTransport, MockComputahNDJSONTransport) {
        var prefs = CompanionPreferences()
        prefs.model = .defaultLocalCompatible
        prefs.model.allowNetworkTransmission = true
        let http = MockLiveHTTPStreamTransport()
        let driver = MockComputahNDJSONTransport { req in
            FakeComputahRPC.ok(req, FakeComputahRPC.health(locked: locked, secure: secure))
        }
        let adapter = HTTPStreamingModelAdapter(configuration: prefs.model, transport: http)
        let c = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        c.isLiveCapture = true
        c.pollPause = { _ in await Task.yield() }
        c.computahClient = ComputahProcessClient(transport: driver)
        c.displayScreenshotProvider = { _ in
            XCTFail("A named quit should never need a display")
            throw CancellationError()
        }
        return (c, http, driver)
    }

    private func waitForIdle(_ c: LiveCompanionController) async throws {
        for _ in 0..<250 where c.isSessionRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(c.isSessionRunning)
        XCTAssertNil(c.pendingReview)
        XCTAssertNil(c.activeConfirm)
        XCTAssertNil(c.taskText)
        XCTAssertNil(c.resumeTaskText)
    }

    func testRequiresExactlyOneCompleteDirectInstructionAndOneExactName() async {
        let target = NamedAppQuit(name: "Paper Planes", pid: 43, request: { false }, exited: { false })
        for text in ["close paper planes", "Could you please quit Paper Planes for me?", "QUIT the Paper Planes app.", "Close   Paper Planes, please!"] {
            XCTAssertEqual(NamedAppQuit.match(text, running: { [target] })?.pid, 43, text)
            XCTAssertNil(NamedAppQuit.match(text, running: { [target, target] }))
        }
        for text in ["close it", "close Paper", "close paper planes window", "close paper planes and open mail",
                     "don't quit paper planes", "tell me how to close Paper Planes", "type quit paper planes",
                     "force quit paper planes", "quit paper planes without saving", "close paper planes? no"] {
            XCTAssertNil(NamedAppQuit.match(text, running: { [target] }), text)
        }
    }

    func testTypedAndTranscribedCommandsBindOnceAndSkipModelAndInput() async throws {
        for voice in [true, false] {
            let (c, http, driver) = controller()
            defer { c.stopSession() }
            var requests = [UInt32]()
            let target = NamedAppQuit(name: "Acorn Notes", pid: 45, request: { requests.append(45); return true }, exited: { !requests.isEmpty })
            c.quitTargets = { [target] }
            if voice {
                c.handleFinalTranscript(TranscriptUtterance(itemID: "one", text: "Can you close Acorn Notes?", words: [],
                                                           isFinal: true, speechOnsetNS: 10, completedNS: 20))
            } else {
                c.submitOrSteerPrompt("quit Acorn Notes")
            }
            c.quitTargets = { [NamedAppQuit(name: "Acorn Notes", pid: 46, request: { requests.append(46); return true }, exited: { false })] }
            try await waitForIdle(c)
            XCTAssertEqual(requests, [45])
            XCTAssertTrue(http.recordedRequests.isEmpty)
            XCTAssertEqual(driver.sentRequests.compactMap { $0["method"] as? String }, ["health"])
            XCTAssertNil(c.lastProblem)
        }
    }

    func testStopSecureInputLockAndGuideOnlyBlockDelivery() async throws {
        for reason in ["stop", "secure", "lock", "guide", "review"] {
            let (c, http, _) = controller(secure: reason == "secure", locked: reason == "lock")
            defer { c.stopSession() }
            let target = NamedAppQuit(name: "Ledger", pid: 45, request: { XCTFail(reason); return false }, exited: { false })
            c.quitTargets = { [target] }
            c.submitOrSteerPrompt("close Ledger")
            if reason == "stop" { c.stopSession() }
            if reason == "guide" { c.preferences.guideOnly = true }
            defer { XCTAssertTrue(http.recordedRequests.isEmpty, reason) }
            if reason == "review" {
                // Something else is already waiting on the person's decision.
                let obs = c.publishFreshFixtureObservation()
                guard case .reviewRequired = c.coordinator.ingest(CommandUpdate(sequenceID: 1, commandID: "k", op: .ready, kind: .hotkey,
                    sourceFrameID: obs.frameID, steeringRevision: c.coordinator.steeringRevision,
                    payload: CommandPayload(hotkeyChord: "cmd+w"))) else { return XCTFail("expected a review") }
                let ended = await waitUntil(3) { !c.isSessionRunning }
                XCTAssertTrue(ended)
                XCTAssertEqual(c.lastProblem, "Input is paused.", reason)
                continue
            }
            try await waitForIdle(c)
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(http.recordedRequests.isEmpty)
            if reason == "stop" || reason == "guide" {
                XCTAssertEqual(c.haltState, .stopped)
            } else {
                XCTAssertEqual(c.lastProblem, "Input is paused.", reason)
            }
        }
    }

    func testDisplayChangeDuringLocalQuitCannotStrandRunningOrReplay() async throws {
        let (c, http, _) = controller()
        defer { c.stopSession() }
        c.quitTargets = { [NamedAppQuit(name: "Ledger", pid: 45, request: { XCTFail("cancelled"); return false }, exited: { false })] }
        c.submitOrSteerPrompt("close Ledger")
        c.handleDisplayReconfiguration()
        XCTAssertFalse(c.isSessionRunning)
        XCTAssertNil(c.taskText)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(http.recordedRequests.isEmpty)
    }

    func testOrdinaryResponsesTurnUsesLocalRouteAfterPreload() async throws {
        let (c, _, driver) = controller()
        defer { c.stopSession() }
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        c.setModelAdapter(adapter)
        try await adapter.ensureConnected()
        let obs = c.publishFreshFixtureObservation()
        let frame = try XCTUnwrap(c.capturePipeline.latestFrame)
        c.preload.sending = Task { (obs, frame) }
        var sent = false
        c.quitTargets = { [NamedAppQuit(name: "Ledger", pid: 45, request: { sent = true; return true }, exited: { sent })] }
        let before = ws.sentJSONObjects().count
        c.handleFinalTranscript(TranscriptUtterance(itemID: "ordinary", text: "Please close my Ledger app.", words: [],
                                                   isFinal: true, speechOnsetNS: 10, completedNS: 20))
        try await waitForIdle(c)
        XCTAssertNil(c.preload.sending)
        XCTAssertTrue(sent)
        XCTAssertEqual(ws.sentJSONObjects().count, before)
        XCTAssertEqual(driver.sentRequests.compactMap { $0["method"] as? String }, ["health"])
    }

    func testRefusedQuitAndSaveSheetDoNotClaimSuccessOrRetry() async throws {
        for accepted in [false, true] {
            let (c, http, _) = controller()
            defer { c.stopSession() }
            var requests = 0, waited = Duration.zero
            c.pollPause = { waited += $0; await Task.yield() }
            c.quitTargets = { [NamedAppQuit(name: "Ledger", pid: 45, request: { requests += 1; return accepted }, exited: { false })] }
            c.submitOrSteerPrompt("close Ledger")
            try await waitForIdle(c)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(waited, accepted ? .milliseconds(1_500) : .zero, "time to save before it says the app is still open")
            XCTAssertEqual(c.issue?.kind, .appStillOpen)
            XCTAssertTrue(http.recordedRequests.isEmpty)
        }
    }
}

extension NamedAppQuitTests {
    func testARefusalShowsAndASuccessfulRetryPutsBackWhatWasThere() async throws {
        for setup in [LiveIssue.keyMissing(for: .openAIResponses), nil] {
            let (c, http, _) = controller()
            defer { c.stopSession() }
            if setup != nil {
                var model = ModelConfiguration.preferredTerraFast
                model.allowNetworkTransmission = false
                c.preferences.model = model
            }
            c.issue = setup
            var exits = false, closed = false, calls = 0
            c.quitTargets = { [NamedAppQuit(name: "Studio", pid: 42, request: { calls += 1; closed = exits; return exits }, exited: { closed })] }
            c.submitOrSteerPrompt("close Studio")
            try await waitForIdle(c)
            XCTAssertEqual(c.issue?.kind, .appStillOpen)
            exits = true
            c.submitOrSteerPrompt("quit Studio")
            try await waitForIdle(c)
            XCTAssertEqual(calls, 2)
            XCTAssertNil(c.lastProblem)
            XCTAssertEqual(c.issue, setup)
            XCTAssertTrue(http.recordedRequests.isEmpty)
        }
    }

    func testReconfigurationAfterNormalQuitChecksTheOriginalProcessWithoutRepeating() async throws {
        for stopped in [false, true] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let driver = MockComputahNDJSONTransport { FakeComputahRPC.ok($0, FakeComputahRPC.health()) }
            c.isLiveCapture = true
            // The display changes while it is still waiting to see the app exit.
            let gate = TestBox(false)
            c.pollPause = { _ in while !gate.get(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
            c.computahClient = ComputahProcessClient(transport: driver)
            c.setModelAdapter(OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport()))
            c.preferences.useOfflinePractice = false
            c.displayScreenshotProvider = { _ in XCTFail("A quit must not turn into a screen request"); throw CancellationError() }
            var requests = 0
            c.quitTargets = { [NamedAppQuit(name: "Journal", pid: 42, request: { requests += 1; return true }, exited: { false })] }
            c.submitOrSteerPrompt("Quit Journal")
            for _ in 0..<100 where requests == 0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(requests, 1)
            c.handleDisplayReconfiguration()
            gate.set(true)
            if stopped { c.stopSession() }
            for _ in 0..<240 where c.isSessionRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(c.isSessionRunning)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(c.issue?.kind == .appStillOpen, !stopped)
            XCTAssertEqual(driver.sentRequests.filter { $0["method"] as? String == "health" }.count, 1)
        }
    }
}

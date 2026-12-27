import XCTest
@testable import ClankerCore

/// Stop, takeover, lost connections, limits and crashes: what ends, and what picks up again.
@MainActor
final class LiveRecoveryTests: LiveTestCase {
    func testStopAndTakeoverHaltEverythingWithNoSends() async throws {
        try await live(driver([Self.notes]))
        let point = at(400, 350)
        // Each round starts right after the last halt; the quiet period after the person's input is
        // its own behaviour (and its own test), not this one's.
        ctrl.preferences.pointerQuietPeriodMS = 0
        ctrl.preferences.clickQuietPeriodMS = 0
        ctrl.preferences.keyboardQuietPeriodMS = 0

        for (i, reason) in [InterruptionReason.stopButton, .physicalClick, .physicalPointerMoved, .escapeKey].enumerated() {
            ctrl.voiceState = .listening
            ctrl.isCompactVoiceMode = true
            ctrl.promptText = "draft"
            await start("Click Notes")
            let first = try await call("c_ok_\(i)", "click", point)
            XCTAssertTrue(first.ok, "\(reason): \(first.refusalCode ?? "") \(first.message ?? "")")

            // A click is already streaming when the user stops or takes over; its arguments land after.
            adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_late_\(i)\"}}")
            adapter.handleServerEventJSON("{\"type\":\"response.output_item.added\",\"item\":{\"id\":\"it_\(i)\",\"type\":\"function_call\",\"call_id\":\"c_late_\(i)\",\"name\":\"click\"}}")
            let stops = { self.methods.filter { $0 == "stop" }.count }
            let released = stops()
            ctrl.triggerPhysicalTakeover(reason: reason)
            let (sent, acted) = (ws.sentJSONObjects().count, acts.count)
            adapter.handleServerEventJSON("{\"type\":\"response.function_call_arguments.done\",\"item_id\":\"it_\(i)\",\"arguments\":\"{\\\"x\\\":0.2,\\\"y\\\":0.3}\"}")
            adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_late_\(i)\"}}")
            // A complete click issued in the same instant as the halt never runs either.
            adapter.playReply("resp_same_\(i)", [("c_same_\(i)", "click", point)])
            ctrl.triggerPhysicalTakeover(reason: reason)
            try? await Task.sleep(for: .milliseconds(20))

            XCTAssertEqual(acts.count, acted, "\(reason): no driver act after the halt")
            XCTAssertEqual(ws.sentJSONObjects().count, sent, "\(reason): nothing goes to Terra after the halt")
            XCTAssertEqual(ctrl.haltState, reason == .stopButton ? .stopped : .pausedByTakeover)
            if reason == .stopButton {
                XCTAssertEqual(ctrl.voiceState, .off)
                XCTAssertFalse(ctrl.isCompactVoiceMode)
                XCTAssertEqual(ctrl.promptText, "")
            } else {
                XCTAssertEqual(ctrl.voiceState, .listening, "Physical takeover must leave mic/voice state unchanged")
                XCTAssertTrue(ctrl.isCompactVoiceMode)
            }
            XCTAssertFalse(ctrl.isSessionRunning)
            await expect(2, "\(reason): the lease is released") { stops() > released }
        }
        XCTAssertEqual(labels.last, "Paused · You have control")
        assertCleanLabels()
    }

    /// Said while the wait is going on, not after it; gone the moment something comes back; never said about a quick reply.
    func testASlowReplyIsMentionedWhileWaitingAndForgottenWhenItComes() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        await start("Click Notes")
        try await call("quick", "click", at(400, 350))
        XCTAssertNil(ctrl.issue)
        ctrl.slowReplyMS = 30
        try await call("next", "click", at(420, 350))
        await expect(2, "nothing has come back yet, and it says so") { ctrl.issue?.kind == .slowConnection }
        ctrl.slowReplyMS = 4_000
        adapter.playReply("resp_late", [("late", "click", at(440, 350))], complete: false)
        await expect(1) { ctrl.issue == nil }
        ctrl.slowReplyMS = 30
        ctrl.awaitAnswer()
        ctrl.stopSession()
        try await Task.sleep(for: .milliseconds(45))
        XCTAssertNil(ctrl.issue, "after Stop nobody is waiting")
    }

    /// The request went out and nothing ever came back.
    func testARequestNobodyAnswersGoesOutAgainOnANewConnection() async throws {
        try await recovering(driver([]))
        ctrl.lostReplyMS = 60
        await start("Keep going")
        let before = turns.count
        ctrl.lostReplyMS = 60_000
        await waitForAnotherTurn(after: before, "waiting longer would not have helped")
        XCTAssertTrue("\(turns.last ?? [:])".contains("Keep going"))
    }

    func testRetryAfterCaptureFailureUsesTheEditedDraftOnce() async throws {
        try await live(driver([Self.notes]))
        ctrl.unsentText = "First draft"
        ctrl.issue = LiveIssue(.captureFailed)
        ctrl.promptText = "Corrected draft"
        await expect { preloads.count == 1 }
        acknowledgePreload()
        ctrl.perform(.retry)
        await expect(1) { !turns.isEmpty }
        XCTAssertNil(ctrl.issue)
        XCTAssertTrue(sentTexts.contains { $0.contains("Corrected draft") })
        XCTAssertFalse(sentTexts.contains { $0.contains("First draft") })
        XCTAssertEqual(turns.count, 1)
    }

    func testOfflineDuringCountdownDoesNotReconnectOrOverrideOfflineState() async throws {
        try await recovering(driver([Self.notes]))
        ctrl.handleSocketDropped()
        ctrl.networkPathChanged(online: false)
        let attempted = await waitUntil(0.08) { ws.connectCount > 1 || ctrl.issue?.kind != .offline }
        XCTAssertFalse(attempted)
        XCTAssertEqual(ctrl.issue?.kind, .offline)
        ctrl.stopSession()
    }

    func testOfflineMidTaskPausesThenReconnectsAndResumesWithAFreshScreenshot() async throws {
        try await recovering(driver([Self.notes]), on: [Self.notes])
        await start("Write a note")
        // A click is in progress when the network goes.
        adapter.playReply("resp_c1", [("c1", "click", at(400, 350))], complete: false)
        _ = await waitUntil(5) { acts.count == 1 }

        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.issue?.kind, .offline)
        XCTAssertEqual(ctrl.issue?.title, "You’re offline")
        XCTAssertFalse(ctrl.isSessionRunning)
        await expect(5, "held keys and buttons are released") { methods.contains("stop") }

        let before = turns.count
        ctrl.networkPathChanged(online: true)
        var sawCountdown = false
        let reconnected = await waitUntil(3) {
            if case .reconnecting? = ctrl.issue?.kind { sawCountdown = true }
            if ws.connectCount >= 2 && turns.count == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_warm"]])
            }
            return ctrl.issue == nil && turns.count > before
        }
        XCTAssertTrue(sawCountdown)
        XCTAssertTrue(reconnected, "\(String(describing: ctrl.issue))")
        let resumed = try XCTUnwrap(turns.last)
        XCTAssertNil(resumed["previous_response_id"], "a new conversation on the new socket")
        let text = sentTexts.last ?? ""
        XCTAssertTrue(text.contains("may already have taken effect") && text.contains("Write a note"), text)
        XCTAssertEqual(Self.contentTypes(resumed).last, "input_image")
        XCTAssertTrue(ctrl.isSessionRunning)
    }

    func testReconnectCanBeCancelledAndGivesUpAfterRepeatedFailures() async throws {
        try await recovering(driver([]))
        ctrl.reconnectTimeoutMS = 30
        await start("Do it")
        ctrl.networkPathChanged(online: false)
        ctrl.networkPathChanged(online: true)
        _ = await waitUntil { if case .reconnecting? = ctrl.issue?.kind { return true }; return false }
        ctrl.perform(.cancelReconnect)
        XCTAssertNil(ctrl.issue)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(ws.connectCount, 1, "nothing reconnects after Cancel")

        // The server never answers: back off, then stop with Retry.
        ctrl.maxReconnectAttempts = 2
        ctrl.networkPathChanged(online: false)
        ctrl.networkPathChanged(online: true)
        await expect(5) { ctrl.issue?.kind == .connectionFailed }
        XCTAssertEqual(ctrl.issue?.actions, [.retry])
    }

    func testADroppedSocketReconnectsOnItsOwn() async throws {
        try await recovering(driver([]))
        await start("Keep going")
        ws.close()
        await expect { if case .reconnecting? = ctrl.issue?.kind { return true }; return false }
        let before = turns.count
        await waitForAnotherTurn(after: before, "and it picks the task up again")
    }

    func testSlowRepliesTwiceInARowShowASlowConnection() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.noteReplyLatency(5_000)
        XCTAssertNil(ctrl.issue)
        ctrl.noteReplyLatency(6_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection)
        XCTAssertEqual(ctrl.issue?.dismissible, true)
        ctrl.noteReplyLatency(900)
        XCTAssertNil(ctrl.issue, "cleared when replies are fast again")
    }

    func testTakeoverKeepsTheLatestMidTurnCorrection() async throws {
        try await recovering(driver([Self.notes]))
        let idle = TestBox(0.0)
        ctrl.userIdleSeconds = { idle.get() }
        await start("Find three pictures")
        adapter.playReply("in_progress", [], complete: false)
        ctrl.submitOrSteerPrompt("Actually only use the favorites")
        await expect(2) { ws.sentJSONObjects().contains { $0["type"] as? String == "response.steer" } }
        let before = turns.count
        ctrl.pauseForPhysicalTakeover(reason: .physicalClick)
        try await Task.sleep(for: .milliseconds(35))
        idle.set(3)
        await expect(2) { turns.count > before }
        let text = try XCTUnwrap(sentTexts.last)
        XCTAssertTrue(text.contains("Find three pictures"))
        XCTAssertTrue(text.contains("Actually only use the favorites"))
    }

    func testATakeoverPausesThenResumesAfterTheUserGoesQuiet() async throws {
        try await recovering(driver([Self.notes]))
        ctrl.takeoverQuietSeconds = 0.04
        let idle = TestBox(0.0)
        ctrl.userIdleSeconds = { idle.get() }
        await start("Write a note")
        let before = turns.count

        ctrl.pauseForPhysicalTakeover(reason: .physicalClick)
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(turns.count, before, "waits while the person is still using the Mac")
        idle.set(0.5)
        await expect(2) { turns.count > before }
        XCTAssertTrue((sentTexts.last ?? "").contains("paused because the person used the mouse or keyboard"))
        XCTAssertEqual(ctrl.haltState, .active)

        // Esc stops outright.
        let count = turns.count
        ctrl.pauseForPhysicalTakeover(reason: .escapeKey)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(turns.count, count)
    }

    func testARevokedPermissionPausesWithItsSettingsButton() async throws {
        let d = driver([Self.notes],
                       effect: { _, _ in ["effect": "refused", "code": "permission_denied", "reason": "accessibility"] })
        try await recovering(d, on: [Self.notes])
        await start("Click Notes")
        adapter.playReply("resp_p", [("c1", "click", at(400, 350))], complete: false)
        await expect(3) { ctrl.issue?.kind == .accessibilityOff }
        XCTAssertEqual(ctrl.issue?.actions, [.openAccessibilitySettings])
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)
    }

    func testTheSpendLimitPausesAndRaisingItContinues() async throws {
        let budget = makeBudget(capUSD: 1)
        var prefs = CompanionPreferences()
        prefs.spendCapUSD = 1
        try await live(driver([Self.notes]), on: [Self.notes], preferences: prefs, budget: budget)
        ctrl.autoRecover = true
        await start("Click Notes")

        // The reply that used up the budget asks for a click; its result can't be sent.
        budget.record(usage: ["input_tokens": 1_000_000, "output_tokens": 0], model: "gpt-6.1-terra", tier: .default)
        await expect { ctrl.issue?.kind == .limitReached }
        XCTAssertEqual(ctrl.issue?.actions, [.openSpendLimit])
        let sentBefore = ws.sentJSONObjects().count
        adapter.playReply("resp_c", [("c1", "click", at(400, 350))], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_c","output":[{"type":"function_call"}]}}"#)
        _ = await waitUntil { adapter.unsentPayload != nil }
        XCTAssertNotNil(adapter.unsentPayload)
        XCTAssertEqual(ws.sentJSONObjects().count, sentBefore, "nothing goes out over the limit")

        ctrl.preferences.spendCapUSD = 5
        await expect(2, "raising the limit sends what was waiting") { answered(ws, "c1") }
        XCTAssertNil(ctrl.issue)

        // A new task over the limit keeps its text.
        ctrl.preferences.spendCapUSD = 0.5
        ctrl.submitOrSteerPrompt("Another one")
        XCTAssertEqual(ctrl.unsentText, "Another one")
        XCTAssertEqual(ctrl.issue?.kind, .limitReached)
    }

    func testLosingTheShownDisplayShowsABriefNotice() async throws {
        let box = TestBox([Self.display(1, Self.main, main: true), Self.display(2, Self.left)])
        try await recovering(driver(displays: box))
        await start("Look left")
        try await call("l1", "look", ["display": 2])
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        box.set([Self.display(1, Self.main, main: true)])
        ctrl.handleDisplayReconfiguration()
        await expect { ctrl.issue?.kind == .displayChanged }
        XCTAssertEqual(ctrl.issue?.dismissible, true)
        XCTAssertNotEqual(ctrl.shownDisplayID, 2, "it no longer looks at a display that is gone")
    }

    func testATooLongRequestKeepsTheTextToEdit() async throws {
        try await recovering(driver([]))
        await start("A very long request")
        ws.pushIncomingJSON(["type": "error", "error": ["code": "context_length_exceeded", "message": "Your input exceeds the context window"]])
        await expect { ctrl.issue?.kind == .requestTooLong }
        XCTAssertEqual(ctrl.unsentText, "A very long request")
        XCTAssertFalse(ctrl.issue?.title.contains("_") ?? true)
    }

    func testADriverCrashRestartsItAndResumes() async throws {
        let d = driver([Self.notes])
        try await recovering(d)
        let fresh = driver([Self.notes])
        ctrl.makeDriver = { ComputahProcessClient(transport: fresh) }
        await start("Write a note")
        let before = turns.count

        d.terminate()
        await expect { ctrl.issue?.kind == .driverRestarting }
        XCTAssertEqual(ctrl.issue?.title, "Restarting the controls")
        await expect(3, "\(String(describing: ctrl.issue))") { ctrl.issue == nil && turns.count > before }
        XCTAssertTrue(ctrl.isLiveCapture)
        XCTAssertTrue((sentTexts.last ?? "").contains("The controls restarted"))
    }

    func testATooLongConversationStartsOverOnceAndThenAsksForAShorterRequest() async throws {
        try await recovering(driver([]))
        await start("Sort the list")
        adapter.playReply("first", [("w", "wait", ["seconds": 0])])
        await expect(3) { outputItem("w") != nil }
        adapter.playReply("old", [], complete: false)
        let before = turns.count
        let tooLong: [String: Any] = ["type": "response.failed", "response": ["id": "old", "error": ["code": "context_length_exceeded", "message": "too long"]]]
        ws.pushIncomingJSON(tooLong)
        await expect(3) { turns.count == before + 1 }
        let fresh = try XCTUnwrap(turns.last)
        XCTAssertNil(fresh["previous_response_id"], "a new conversation, not the long one")
        XCTAssertTrue("\(fresh)".contains("Sort the list"))
        XCTAssertNil(ctrl.issue)
        ws.pushIncomingJSON(["type": "error", "error": ["code": "context_length_exceeded", "message": "too long"]])
        await expect(3) { ctrl.issue?.kind == .requestTooLong }
        XCTAssertFalse(adapter.isBusy, "the next request must not queue behind one that was refused")
    }

    func testWordsARunningReplyCouldNotTakeAreSaidAgain() async throws {
        try await live(driver([]))
        await start("Write a title")
        adapter.playReply("r1", [], complete: false)
        ctrl.submitOrSteerPrompt("make it bold")
        await expect(3) { ws.sentJSONObjects().contains { $0["type"] as? String == "response.steer" } }
        let steer = try XCTUnwrap(ws.sentJSONObjects().last { $0["type"] as? String == "response.steer" })
        ws.pushIncomingJSON(["type": "response.steer.failed", "error": ["code": "too_many_pending_steers", "message": "x"],
                             "steer": ["id": "s", "previous_response_id": "r1", "input": steer["input"] ?? []]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "r1", "output": []]])
        await expect(3) { turns.last.map { "\($0)".contains("make it bold") } == true }
        XCTAssertTrue(ctrl.isSessionRunning, "not done before the last words are")
    }

    func testABusyModelIsAskedAgainAndThenByTheButton() async throws {
        try await recovering(driver([]))
        await start("Sort the list")
        let asked = { self.sentTexts.filter { $0.contains("Sort the list") }.count }
        for time in 1...2 {
            ws.pushIncomingJSON(["type": "error", "error": ["code": "service_unavailable", "message": "busy"]])
            let connects = ws.connectCount
            let again = await waitUntil(3) {
                if ws.connectCount > connects { ws.pushIncomingJSON(["type": "response.created", "response": ["id": "warm\(time)"]]) }
                return asked() == time + 1
            }
            XCTAssertTrue(again, "\(time): \(asked())")
        }
        ws.pushIncomingJSON(["type": "error", "error": ["code": "service_unavailable", "message": "busy"]])
        await expect(3) { ctrl.issue?.kind == .serviceUnavailable }
        let connects = ws.connectCount
        ctrl.retryConnection()
        await expect(3, "Try again goes on with the task") {
            if ws.connectCount > connects { ws.pushIncomingJSON(["type": "response.created", "response": ["id": "warm"]]) }
            return asked() == 4
        }
    }

    func testStopDuringDriverRestartBackoffCancelsRestart() async throws {
        try await recovering(driver([Self.notes]))
        ctrl.driverRestartDelayMS = 15
        let restarts = TestBox(0)
        ctrl.makeDriver = {
            restarts.mutate { $0 += 1 }
            return nil
        }
        await start("Click Notes")
        d.terminate()
        await expect(2) { ctrl.issue?.kind == .driverRestarting }
        ctrl.stopSession()
        try await Task.sleep(for: .milliseconds(35))
        XCTAssertEqual(restarts.get(), 0, "cancelling during driver restart backoff must not launch a new driver")
    }

    func testDriverRestartSurvivesPhysicalTakeover() async throws {
        try await recovering(driver([Self.notes]))
        ctrl.driverRestartDelayMS = 20
        let replacement = driver([Self.notes])
        ctrl.makeDriver = { ComputahProcessClient(transport: replacement) }
        await start("Click Notes")
        d.terminate()
        await expect(2) { ctrl.issue?.kind == .driverRestarting }
        // A physical takeover during driver restart backoff must NOT cancel recovery and leave Clanker dead on fixtureDriver.
        ctrl.pauseForPhysicalTakeover(reason: .physicalClick)
        await expect(2, "driver restart must finish despite physical takeover") {
            ctrl.isLiveCapture && ctrl.issue == nil
        }
    }

    func testSameAppWindowLeaseReplacementEvictsPreviousWindowSnapshot() async throws {
        let winA = Win(id: 10, pid: 101, title: "Doc A", rect: CGRect(x: 100, y: 100, width: 400, height: 400))
        let winB = Win(id: 11, pid: 101, title: "Doc B", rect: CGRect(x: 600, y: 100, width: 400, height: 400))
        try await live(driver([winA, winB], evictSamePID: true), on: [winA, winB])
        await start("Alternate between A and B")
        let r1 = try await call("a1", "click", at(200, 200))
        let r2 = try await call("b1", "click", at(700, 200))
        let r3 = try await call("a2", "click", at(200, 200))
        XCTAssertTrue(r1.ok && r2.ok && r3.ok, "A -> B -> A on same PID must succeed without hitting stale lease_revoked")
        // Zero refused acts: Swift evicted A's stale lease/snapshot when B took PID 101's lease.
        XCTAssertEqual(acts.count, 3, "no wasted refused act against evicted lease")
    }

    /// A live network provider in production mode must never silently receive a synthetic fixture
    /// window (9001) when the driver is not live yet.
    func testLiveProviderNeverSilentlyFallsBackToSyntheticFixtureWindowWhenDriverOffline() async {
        let localWS = MockLiveWebSocketTransport()
        var cfg = ModelConfiguration.preferredTerraFast
        cfg.allowNetworkTransmission = true
        let localAdapter = OpenAIResponsesWebSocketAdapter(configuration: cfg, runtimeAPIKey: "test", transport: localWS)
        var prefs = CompanionPreferences()
        prefs.model = cfg
        let c = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: localAdapter, transcriber: OfflineStubTranscriber())
        c.autoRecover = true
        // Driver intentionally not started (isLive == false).
        c.submitOrSteerPrompt("Open Safari")
        let failed = await waitUntil(2) { !c.isSessionRunning && c.issue != nil }
        XCTAssertTrue(failed, "must surface capture/driver failure instead of sending synthetic fixture")
        XCTAssertEqual(modelTurnCount(localWS), 0, "must never send synthetic window 9001 to a live provider")
        await localAdapter.disconnect()
    }

    func testOutagesStartedOverAndDriverRestartsResetAcrossNewTurnsAndRecovery() async throws {
        try await recovering(driver([Self.notes]), on: [Self.notes])
        await start("Click Notes")
        adapter.playReply("r_done", [])
        await expect(2) { !ctrl.isSessionRunning }
        ctrl.outages = 2
        ctrl.startedOverFor = "Click Notes"
        ctrl.submitOrSteerPrompt("Fresh task")
        XCTAssertEqual(ctrl.outages, 0, "new prompt must clear outage counter")
        XCTAssertNil(ctrl.startedOverFor, "new prompt must clear context-length start-over marker")

        ctrl.driverRestarts = 4
        let replacement = driver([Self.notes])
        ctrl.makeDriver = { ComputahProcessClient(transport: replacement) }
        d.terminate()
        await expect(2, "driver restart succeeds and clears driverRestarts") {
            ctrl.isLiveCapture && ctrl.driverRestarts == 0 && ctrl.issue == nil
        }
    }

    func testStartOverHelperRetryIsBoundedWhenNamelessHelpersKeepCoveringTarget() async throws {
        let helpers = (1...6).map { i in
            Win(id: 500 + i, pid: 101, title: "", rect: CGRect(x: 100, y: 100, width: 600, height: 500))
        }
        let d = driver(helpers + [Self.notes], effect: { _, _ in
            ["effect": "refused", "code": "covered_target", "reason": "helper overlay", "covering_window_id": 999]
        })
        try await live(d, on: helpers + [Self.notes])
        await start("Click Notes")
        let receipt = try await call("c1", "click", at(400, 350))
        XCTAssertFalse(receipt.ok)
        XCTAssertEqual(receipt.refusalCode, "covered_target")
        XCTAssertLessThanOrEqual(acts.count, 5, "StartOver retries must be capped instead of recursing unboundedly")
    }

    func testConnectionResetWithTryAgainMessageStillResumesAndPreloadErrorsStaySilent() async throws {
        try await recovering(driver([Self.notes]))
        await start("Finish report")
        let before = turns.count
        ws.pushIncomingJSON(["type": "error", "error": ["code": "websocket_connection_limit_reached", "message": "Connection limit reached. Please try again."]])
        await waitForAnotherTurn(after: before, "connection reset with 'try again' wording must still auto-resume")
        XCTAssertTrue(ctrl.isSessionRunning)
        XCTAssertNil(ctrl.issue)

        // Preload must stay blocked while a silenced response is still active, and a refused preload error never fires onServerError.
        let preloadWS = MockLiveWebSocketTransport()
        let preloadAdapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: preloadWS)
        try await preloadAdapter.ensureConnected()
        let errors = TestBox<[String]>([])
        preloadAdapter.onServerError = { code, _ in errors.mutate { $0.append(code) } }
        let obs = Observation.fixture(frameID: 10), frame = CapturedFrame(frameID: 10, width: 64, height: 40, jpegData: FrameChangeDetector.makeSyntheticJPEG())
        preloadAdapter.playReply("active_r", [("c_open", "click", ["x": 0.5, "y": 0.5])], complete: false)
        preloadAdapter.silenceImmediately()
        let preloadedWhileActive = await preloadAdapter.preload(observation: obs, frame: frame)
        XCTAssertFalse(preloadedWhileActive, "preload must not run while a silenced response is still active")
        preloadWS.pushIncomingJSON(["type": "response.completed", "response": ["id": "active_r", "output": []]])
        let drained = await waitUntil(2) { preloadAdapter.activeResponseID == nil }
        XCTAssertTrue(drained)
        let sentPreload = await preloadAdapter.preload(observation: obs, frame: frame)
        XCTAssertTrue(sentPreload)
        preloadWS.pushIncomingJSON(["type": "error", "error": ["code": "service_unavailable", "message": "Please try again"]])
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(errors.get().isEmpty, "refused preload error must not trigger onServerError")
        await preloadAdapter.disconnect()
    }
}

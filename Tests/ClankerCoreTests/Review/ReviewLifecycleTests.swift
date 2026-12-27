import XCTest
@testable import ClankerCore

/// Review lifecycle: deadlines, reading-time renewal, reply timing, interruption, and confirm prompt state machine.
@MainActor
final class ReviewLifecycleTests: XCTestCase {
    // MARK: Deadlines & Single-Dispatch Binding

    func testAnswerWithoutAnimationTickRespectsTheDeadline() async {
        for (instant, expected) in [(11.999, ConfirmPromptState.Outcome.approved), (12.0, .elapsed), (15.0, .elapsed)] {
            let engine = OverlayStageEngine()
            engine.presentConfirm(id: "first", anchorCG: .zero, text: "Share", durationMS: 2000, nowSec: 10)
            XCTAssertEqual(engine.resolveConfirm(id: "first", approved: true, nowSec: instant), expected)
            XCTAssertEqual(engine.confirmState(id: "first")?.allowsAction, instant < 12)
            XCTAssertNil(engine.resolveConfirm(id: "first", approved: true, nowSec: instant))
            engine.presentConfirm(id: "second", anchorCG: .zero, text: "Send", durationMS: 2000, nowSec: 16)
            XCTAssertNil(engine.resolveConfirm(id: "first", approved: true, nowSec: 16.1))
            XCTAssertEqual(engine.confirmState(id: "second")?.outcome, .waiting)
        }
    }

    func testCardCantUndoTimeoutOrCancellation() async throws {
        for expired in [true, false] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let obs = c.publishFreshFixtureObservation()
            c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "review", op: .ready, kind: .hotkey,
                sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: "review")))
            for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(10)) }
            let id = try XCTUnwrap(c.activeConfirm?.id)
            if expired {
                c.overlayEngine.presentConfirm(id: id, anchorCG: .zero, text: "Quit", durationMS: 2000,
                                               nowSec: LiveClock.monotonicSeconds() - 2.01)
            } else {
                XCTAssertTrue(c.cancelConfirm())
            }
            c.approvePendingReview()
            XCTAssertNil(c.pendingReview)
            XCTAssertNil(c.actionTail, "A declined or expired review must not dispatch an action")
            XCTAssertFalse(c.overlayEngine.confirmState(id: id)?.allowsAction ?? true)
            XCTAssertEqual(c.taskLabel, expired ? "Timed out" : "Review cancelled")
        }
    }

    func testOlderCardCannotAnswerNewReviewAndCurrentApprovalOnlyDispatchesOnce() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        func request(_ n: UInt64) async throws -> ActionReviewRequest {
            let obs = c.publishFreshFixtureObservation()
            let id = "quit-\(n)"
            c.handleIncomingUpdate(CommandUpdate(sequenceID: n, commandID: id, op: .ready, kind: .hotkey,
                sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: id)))
            for _ in 0..<100 where c.activeConfirm?.id != id { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(c.activeConfirm?.id, id)
            return try XCTUnwrap(c.pendingReview)
        }
        let first = try await request(1)
        c.denyPendingReview(expected: first)
        let second = try await request(2)
        c.approvePendingReview(expected: first)
        c.denyPendingReview(expected: first)
        XCTAssertEqual(c.pendingReview, second)
        XCTAssertEqual(c.overlayEngine.confirmState(id: second.commandID)?.outcome, .waiting)
        XCTAssertNil(c.actionTail)
        c.approvePendingReview(expected: second)
        let action = try XCTUnwrap(c.actionTail)
        XCTAssertNil(c.pendingReview)
        c.approvePendingReview(expected: second)
        XCTAssertEqual(action, c.actionTail)
        await action.value
    }

    func testSpokenYesCannotAnswerAnUnpresentedReviewWithAReusedID() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        let id = "shortcut"
        c.overlayEngine.presentConfirm(id: id, anchorCG: .zero, text: "Previous turn", durationMS: 5000)
        XCTAssertEqual(c.overlayEngine.resolveConfirm(id: id, approved: true), .approved)
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: id, op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: id)))
        let pending = try XCTUnwrap(c.pendingReview)
        XCTAssertNil(c.activeConfirm)
        c.handleFinalTranscript(TranscriptUtterance(itemID: "answer", text: "Yes", words: [], isFinal: true,
                                                    speechOnsetNS: 10, completedNS: 20))
        XCTAssertNil(c.actionTail)
        XCTAssertEqual(c.pendingReview, pending)
    }

    func testApprovedShortcutWhoseTargetChangedAnswersTheProviderWithoutActing() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let c = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        defer { c.stopSession() }
        try await adapter.ensureConnected()
        c.submitOrSteerPrompt("Close the current document")
        for _ in 0..<100 where socket.sentJSONObjects().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        adapter.playReply("resp", [("win", "key", ["keys": "cmd+w"])])
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(10)) }
        let review = try XCTUnwrap(c.pendingReview)
        let changed = c.publishFreshFixtureObservation(signature: "another document")
        XCTAssertFalse(review.sourceObservation.matchesLiveTarget(changed))
        XCTAssertTrue(c.handleConfirmTabKey())
        func replies() -> [String] {
            socket.sentJSONObjects().flatMap { $0["input"] as? [[String: Any]] ?? [] }
                .filter { $0["call_id"] as? String == "win" }.compactMap { $0["output"] as? String }
        }
        for _ in 0..<100 where replies().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(c.actionTail)
        XCTAssertNil(c.pendingReview)
        XCTAssertEqual(replies().count, 1)
        XCTAssertTrue(replies().first?.contains("target_moved_or_content_changed") == true)
    }

    // MARK: Reading Time & Renewal

    /// An unanswered card waits 30 seconds, however short its text. A yes just before the end still acts, one after it never does.
    func testACardWaitsThirtySecondsForItsAnswer() async throws {
        for (count, waited) in [(1, 29.0), (200, 29.0), (1, 30.1)] {
            let c = LiveCompanionController(deltaIntervalMS: 0)
            defer { c.stopSession() }
            c.isSessionRunning = true
            let observation = c.publishFreshFixtureObservation()
            let context = TurnContext(rev: c.coordinator.steeringRevision, dispGen: c.coordinator.displayGeneration,
                                      ns: c.coordinator.connectionNamespace, obs: observation)
            let files = (1...count).map { "statement-\($0).pdf" }.joined(separator: ", ")
            let args = ["keys": "cmd+delete", "review": "Move to Trash: \(files)"]
            var stream = ToolCallStream()
            var updates = stream.begin(itemID: "i", callID: "delete", tool: .key, responseID: "r", context: context)
            updates += stream.ingest(itemID: "i", delta: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self))
            updates += stream.finish(try XCTUnwrap(stream.take("i")), args: args)
            for update in updates { c.handleIncomingUpdate(update) }
            let shown = await waitUntil { c.activeConfirm != nil }
            XCTAssertTrue(shown)
            let id = try XCTUnwrap(c.activeConfirm?.id)
            let prompt = try XCTUnwrap(c.overlayEngine.confirmState(id: id))
            XCTAssertTrue(prompt.text.contains(files))
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, 0)
            let expected: ConfirmPromptState.Outcome = waited < 30 ? .approved : .elapsed
            XCTAssertEqual(c.overlayEngine.resolveConfirm(id: id, approved: true, nowSec: prompt.createdAtSec + waited), expected)
            let answered = await waitUntil { c.pendingReview == nil }
            XCTAssertTrue(answered)
            await c.actionTail?.value
            XCTAssertEqual(c.fixtureDriver.executedToolCallIDs.count, waited < 30 ? 1 : 0)
        }
    }

    func testPagingRenewsOnlyTheWaitingReviewAndNeverPastThreeMinutes() {
        let engine = OverlayStageEngine()
        engine.presentConfirm(id: "review", anchorCG: .zero, text: "Move documents", durationMS: 30_000,
                              hasTarget: false, usesComposerCard: true, nowSec: 100)
        engine.extendReviewForReading(id: "old", nowSec: 120)
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 30)
        engine.extendReviewForReading(id: "review", nowSec: 129)
        _ = engine.tick(nowSec: 131)
        XCTAssertEqual(engine.confirmState(id: "review")?.outcome, .waiting)
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 59)
        for time in stride(from: 149, through: 269, by: 20) {
            engine.extendReviewForReading(id: "review", nowSec: Double(time))
        }
        XCTAssertEqual(engine.confirmState(id: "review")?.durationSec, 180)
        XCTAssertEqual(engine.resolveConfirm(id: "review", approved: true, nowSec: 280), .elapsed)
    }

    func testLateScrollCannotArmAnExpiredCancelledOrStandaloneQuestion() {
        let engine = OverlayStageEngine()
        for id in ["expired", "cancelled", "standalone"] {
            engine.presentConfirm(id: id, anchorCG: .zero, text: id, durationMS: 5_000,
                                  usesComposerCard: id != "standalone", nowSec: 10)
        }
        _ = engine.resolveConfirm(id: "cancelled", approved: false, nowSec: 11)
        engine.extendReviewForReading(id: "cancelled", nowSec: 12)
        engine.extendReviewForReading(id: "standalone", nowSec: 13)
        engine.extendReviewForReading(id: "expired", nowSec: 15)
        _ = engine.tick(nowSec: 15)
        XCTAssertNil(engine.confirmState(id: "cancelled"))
        for id in ["expired", "standalone"] {
            XCTAssertEqual(engine.confirmState(id: id)?.outcome, .elapsed)
            XCTAssertNil(engine.resolveConfirm(id: id, approved: true, nowSec: 15.1))
        }
    }

    // MARK: Reply Timing

    func testExpiredReviewTimesTheNextReplyWithoutClaimingAnAction() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(transport: socket)
        let controller = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        let desktop = TestBox(ResilienceDesktop(names: ["Draft", "Player"]))
        controller.defaultConfirmDurationMS = 250
        controller.fixtureDesktopContext = "Draft and player"
        controller.displayDescriptorsOverride = []
        controller.displayForNewTask = { 1 }
        controller.displayScreenshotProvider = { _ in
            let screen = desktop.get()
            return (try XCTUnwrap(screen.image()), screen.width, 540, .zero)
        }
        controller.frontAppPID = { ResilienceDesktop.pid(0) }
        controller.systemFocusedPID = controller.frontAppPID
        controller.userIdleSeconds = { 10 }
        controller.pageState = { _ in nil }
        let driver = MockComputahNDJSONTransport { request in desktop.mutate { $0.respond(request) } }
        await controller.startLiveSession(driver: ComputahProcessClient(transport: driver))
        await startTask(controller, "Update the project", on: socket)
        adapter.playReply("first", [("skip", "key", ["keys": "cmd+w"])])
        let displayed = await waitUntil { controller.activeConfirm != nil }
        XCTAssertTrue(displayed)
        XCTAssertNil(controller.pendingStep, "The decision clock is separate from model time")
        let sent = await waitUntil { answered(socket, "skip") }
        XCTAssertTrue(sent)
        XCTAssertTrue(socket.sentMessages.last?.contains("timeout") == true)
        let stamped = await waitUntil { controller.pendingStep?.sentNS != nil }
        XCTAssertTrue(stamped)
        XCTAssertEqual(controller.pendingStep?.kind, "review_timeout")
        XCTAssertEqual(controller.pendingStep?.actions, 0)
        XCTAssertTrue(desktop.get().attempts.isEmpty)
        adapter.playReply("end", [])
        let finished = await waitUntil { !controller.isSessionRunning }
        XCTAssertTrue(finished)
        XCTAssertNil(controller.pendingStep)
        await controller.stopLiveSession()
        await adapter.disconnect()
    }

    // MARK: Interruption & Confirm Prompt Engine

    private func reviewing() async throws -> LiveCompanionController {
        let c = LiveCompanionController()
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "pending", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "pending")))
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(c.overlayEngine.confirmState(id: "pending")?.outcome, .waiting)
        return c
    }

    func testStopDisarmsEverySurfaceBeforeTheNextFrame() async throws {
        for reason in [InterruptionReason.stopButton, .stopShortcut] {
            let controller = try await reviewing()
            controller.triggerPhysicalTakeover(reason: reason)
            XCTAssertNil(controller.pendingReview)
            XCTAssertFalse(controller.handleConfirmTabKey())
            XCTAssertNotEqual(controller.overlayEngine.confirmState(id: "pending")?.outcome, .waiting)
            XCTAssertFalse(controller.frame.snapshot.confirms.contains { $0.outcome == .waiting })
            XCTAssertNil(controller.actionTail)
        }
    }

    func testEscapeOnPresentedReviewDeclinesItOnceAndNextEscapeStillStops() async throws {
        let controller = try await reviewing()
        defer { controller.stopSession() }
        controller.overlayEngine.resolveConfirm(approved: false)
        controller.triggerPhysicalTakeover(reason: .escapeKey)
        XCTAssertFalse(controller.stoppedByUser)
        XCTAssertNil(controller.pendingReview)
        XCTAssertNil(controller.actionTail)
        controller.triggerPhysicalTakeover(reason: .escapeKey)
        XCTAssertTrue(controller.stoppedByUser)
    }

    func testSpokenAnswerBelongsToExistingRequestAndCountsOnlyPresentedReviews() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.startVoiceReviewCount(spoken: true)
        let original = try XCTUnwrap(c.voiceReviewCount?.id)
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "pending", op: .ready, kind: .hotkey,
            sourceFrameID: obs.frameID, payload: CommandPayload(hotkeyChord: "cmd+w", toolCallID: "pending")))
        XCTAssertEqual(c.voiceReviewCount?.policy, 0)
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        c.handleFinalTranscript(TranscriptUtterance(itemID: "decline", text: "no", words: [], isFinal: true,
                                                    speechOnsetNS: 10, completedNS: 20))
        XCTAssertEqual(c.voiceReviewCount?.summary, "voice request=\(original) policy=1 tool=0")
        c.triggerPhysicalTakeover(reason: .stopButton)
        XCTAssertNil(c.voiceReviewCount)
    }

    func testPassiveClickDoesNotDispatchAnAlreadyManuallyClickedAction() async throws {
        let c = LiveCompanionController()
        defer { c.stopSession() }
        let obs = c.publishFreshFixtureObservation()
        c.isSessionRunning = true
        c.handleIncomingUpdate(CommandUpdate(sequenceID: 1, commandID: "send", op: .ready, kind: .click,
            sourceFrameID: obs.frameID, payload: CommandPayload(points: [CGPoint(x: 0.2, y: 0.4)], targetLabel: "Send", toolCallID: "send")))
        for _ in 0..<100 where c.activeConfirm == nil { try await Task.sleep(for: .milliseconds(5)) }
        c.cursorLog.record(pointCG: try XCTUnwrap(c.activeConfirm?.anchorCG))
        c.triggerPhysicalTakeover(reason: .physicalClick)
        XCTAssertFalse(c.overlayEngine.confirmState(id: "send")?.allowsAction ?? false)
        XCTAssertNil(c.pendingReview)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(c.actionTail)
    }

    func testConfirmTimingOutDoesNotAct() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "post", anchorCG: .zero, text: "to post", durationMS: 2000, nowSec: 10)
        XCTAssertEqual(e.tick(nowSec: 11).confirms.first?.outcome, .waiting)
        XCTAssertEqual(e.tick(nowSec: 11).confirms.first?.progress(at: 11) ?? 0, 0.5, accuracy: 0.01)
        _ = e.tick(nowSec: 12.01)
        XCTAssertEqual(e.confirmState(id: "post")?.outcome, .elapsed)
        XCTAssertFalse(e.confirmState(id: "post")!.allowsAction)
    }

    func testApproveAndCancel() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "a", anchorCG: .zero, text: "Click to send", durationMS: 5000, nowSec: 0)
        XCTAssertEqual(e.resolveConfirm(approved: true, nowSec: 1), .approved)
        XCTAssertTrue(e.confirmState(id: "a")!.allowsAction)
        e.presentConfirm(id: "b", anchorCG: .zero, text: "Click to delete", durationMS: 5000, nowSec: 0)
        XCTAssertEqual(e.resolveConfirm(approved: false, nowSec: 1), .cancelled)
        XCTAssertFalse(e.confirmState(id: "b")!.allowsAction)
        _ = e.tick(nowSec: 1.2)
        XCTAssertEqual(e.confirmState(id: "b")?.outcome, .cancelled)
    }

    func testStopCancelsAWaitingConfirmation() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "post", anchorCG: .zero, text: "Click to post", durationMS: 3000, nowSec: 0)
        e.cancelActiveInProgress()
        XCTAssertEqual(e.confirmState(id: "post")?.outcome, .cancelled)
        e.presentConfirm(id: "again", anchorCG: .zero, text: "Click to post", durationMS: 3000, nowSec: 0)
        e.clearAllAnnotations()
        XCTAssertEqual(e.confirmState(id: "again")?.outcome, .cancelled)
    }

    func testResolvedConfirmationIsRemovedAfterItShowsItsOutcome() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "p", anchorCG: .zero, text: "Click to post", durationMS: 1000, nowSec: 0)
        e.resolveConfirm(approved: true, nowSec: 0.5)
        XCTAssertEqual(e.tick(nowSec: 0.6).confirms.count, 1)
        XCTAssertEqual(e.tick(nowSec: 0.5 + OverlayStageEngine.confirmLingerSec + 0.05).confirms.count, 0)
    }

    func testAnUntargetedShortcutCannotBeApprovedByClickingTheScreenCenter() async throws {
        let controller = LiveCompanionController()
        defer { controller.stopSession() }
        let obs = controller.publishFreshFixtureObservation()
        controller.handleIncomingUpdate(CommandUpdate(
            sequenceID: 1, commandID: "quit", op: .ready, kind: .hotkey, sourceFrameID: obs.frameID,
            payload: CommandPayload(hotkeyChord: "cmd+q", toolCallID: "quit")
        ))
        for _ in 0..<100 where controller.activeConfirm == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let prompt = try XCTUnwrap(controller.activeConfirm)
        XCTAssertTrue(prompt.label.contains("Quit"))
        XCTAssertFalse(controller.handleConfirmClick(atCGPoint: prompt.anchorCG))
        XCTAssertTrue(controller.handleConfirmTabKey())
    }

    func testAbandonedStepCannotBeChargedToNextTurn() {
        let controller = LiveCompanionController()
        let old = StepTiming(kind: "wait", actionMS: 6000, doneNS: 1)
        var pending = old
        pending.sentNS = 2
        controller.pendingStep = pending
        controller.stopSession()
        XCTAssertNil(controller.pendingStep)
    }

    /// Actions queued behind a confirm wait for it, fail on timeout, run on Tab, and handle near/far clicks and cancel_confirm.
    func testQueuedActionsBehindConfirmTimeoutClickApprovalAndToolCancel() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        ctrl.defaultConfirmDurationMS = 60
        try await adapter.ensureConnected()
        defer { Task { await adapter.disconnect() } }
        await startTask(ctrl, "Send it", on: ws)

        // 1. Timeout cancels confirm and refuses queued click.
        adapter.playReply("r1", [("c1", "confirm", ["label": "Send email", "x": 0.5, "y": 0.5]), ("c2", "click", ["x": 0.9, "y": 0.1])])
        let w1 = await waitUntil(2) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(w1)
        XCTAssertTrue(ctrl.fixtureDriver.executedToolCallIDs.isEmpty)
        let s1 = await waitUntil(2) { answered(ws, "c2") }
        XCTAssertTrue(s1)
        XCTAssertTrue(ctrl.fixtureDriver.executedToolCallIDs.isEmpty)
        XCTAssertTrue(ws.toolOutput(forCallID: "c1")?.contains("\"outcome\":\"timeout\"") == true)
        XCTAssertTrue(ws.toolOutput(forCallID: "c2")?.contains("not_confirmed") == true)

        // 2. Tab approves and runs queued click.
        ctrl.defaultConfirmDurationMS = 2_000
        adapter.playReply("r2", [("c3", "confirm", ["label": "Send email"]), ("c4", "click", ["x": 0.9, "y": 0.1])])
        let w2 = await waitUntil(2) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(w2)
        XCTAssertTrue(ctrl.handleConfirmTabKey())
        let s2 = await waitUntil(2) { answered(ws, "c4") }
        XCTAssertTrue(s2)
        XCTAssertEqual(ctrl.fixtureDriver.executedToolCallIDs, ["c4"])
        XCTAssertTrue(ws.toolOutput(forCallID: "c3")?.contains("\"approved\":true") == true)

        // 3. Click near the target approves; a far click does not.
        adapter.playReply("r3", [("c5", "confirm", ["label": "Click to confirm", "x": 0.5, "y": 0.5])])
        let w3 = await waitUntil(2) { ctrl.activeConfirm != nil }
        XCTAssertTrue(w3)
        let targetCG = try XCTUnwrap(ctrl.activeConfirm?.anchorCG)
        XCTAssertFalse(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 300, y: targetCG.y + 300)))
        XCTAssertTrue(ctrl.handleConfirmClick(atCGPoint: CGPoint(x: targetCG.x + 20, y: targetCG.y - 15)))
        let s3 = await waitUntil(2) { ws.toolOutput(forCallID: "c5") != nil }
        XCTAssertTrue(s3)
        XCTAssertTrue(ws.toolOutput(forCallID: "c5")?.contains("\"approved\":true") == true)

        // 4. cancel_confirm withdraws a waiting confirm.
        adapter.playReply("r4", [("c6", "confirm", ["label": "Purchase"])])
        let w4 = await waitUntil(2) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(w4)
        adapter.playReply("r5", [("c7", "cancel_confirm", [:])])
        let s4 = await waitUntil(2) { ws.toolOutput(forCallID: "c6") != nil }
        XCTAssertTrue(s4)
        XCTAssertTrue(ws.toolOutput(forCallID: "c6")?.contains("\"outcome\":\"cancelled\"") == true)

        // 5. Esc cancels and pauses; Stop cancels and silences further sends.
        adapter.playReply("r6", [("c8", "confirm", ["label": "Purchase now"])])
        let w5 = await waitUntil(2) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(w5)
        ctrl.triggerPhysicalTakeover(reason: .escapeKey)
        let paused = await waitUntil(2) { !ctrl.hasWaitingConfirm && ctrl.haltState == .pausedByTakeover }
        XCTAssertTrue(paused)
        await startTask(ctrl, "Confirm purchase", on: ws)
        adapter.playReply("r7", [("c9", "confirm", ["label": "Wire funds"])])
        let w6 = await waitUntil(2) { ctrl.hasWaitingConfirm }
        XCTAssertTrue(w6)
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let sentAtStop = ws.sentJSONObjects().count
        let stopped = await waitUntil(2) { !ctrl.hasWaitingConfirm && ctrl.haltState == .stopped }
        XCTAssertTrue(stopped)
        await Task.yield()
        XCTAssertEqual(ws.sentJSONObjects().count, sentAtStop)
    }
}

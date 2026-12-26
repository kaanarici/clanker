import AppKit
import XCTest
@testable import ClankerCore

/// What the model hears back after an action, and when: how long to wait for the screen, whether anything changed, and when to stop repeating.
@MainActor
final class LiveOutcomeTests: LiveTestCase {
    override func live(_ driver: MockComputahNDJSONTransport, on windows: [Win]? = nil, config: ModelConfiguration = .preferredTerraFast,
                       shots: TestBox<Data?> = TestBox(nil), preferences: CompanionPreferences = CompanionPreferences(), key: String? = nil, budget: LiveBudget? = nil) async throws {
        try await super.live(driver, on: windows, config: config, shots: shots, preferences: preferences, key: key, budget: budget)
        ctrl.outcomeTimeScale = 1.0
    }

    nonisolated private static func frame(_ seed: UInt8) -> Data { FrameChangeDetector.makeSyntheticJPEG(width: 160, height: 100, seed: seed) }

    /// Clicks once, or only rests the pointer there, on a screen played by `screen(ms since the click landed)` and a page reported by
    /// `page(ms)`. Returns the screenshot sent back, and how long the capture waited.
    private func clickAndWatch(screen: @escaping @Sendable (Double?) -> Data, page: (@Sendable (Double) -> PageState?)? = nil, hover: Bool = false) async throws -> (sent: Data?, waitedMS: Double) {
        let clickedAt = TestBox<UInt64?>(nil)
        try await live(driver([Self.notes], effect: { _, _ in clickedAt.set(LiveClock.monotonicNanoseconds()); return nil }), on: [Self.notes])
        let since = { @Sendable in clickedAt.get().map { Double(LiveClock.monotonicNanoseconds() - $0) / 1e6 } }
        ctrl.displayScreenshotProvider = { _ in (screen(since()), 1440, 900, .zero) }
        ctrl.regionLuma = { _, _ in
            CGImageSourceCreateWithData(screen(since()) as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                .flatMap { FrameChangeDetector.lumaGrid(from: $0, columns: 64, rows: 48) }
        }
        if let page {
            ctrl.pageState = { pid in
                XCTAssertEqual(pid, 101, "reads the page of the app the agent acts in")
                return page(since() ?? 0)
            }
        }
        await start("Open the link")
        let click = try await call("c1", hover ? "move" : "click", at(400, 350).merging(hover ? ["hover": true] : [:]) { $1 })
        XCTAssertTrue(click.ok)
        let step = try XCTUnwrap(ctrl.pendingStep)
        return (outputItem("c1")?.jpeg, Double((step.capturedNS ?? 0) - step.doneNS) / 1e6)
    }

    /// The item under the pointer lights up at once; its menu opens a third of a second later.
    func testAHoverWaitsForTheMenuItOpens() async throws {
        let (item, lit, menu) = (Self.frame(20), Self.frame(120), Self.frame(220))
        let step = try await clickAndWatch(screen: { ms in ms.map { $0 < 40 ? item : $0 < 330 ? lit : menu } ?? item }, hover: true)
        XCTAssertEqual(step.sent, menu)
    }

    func testUnchangedScrollDoesNotClaimTheListMoved() async throws {
        try await live(driver([Self.notes]), shots: TestBox(nil))
        let screen = Self.frame(120)
        ctrl.displayScreenshotProvider = { _ in (screen, 1440, 900, .zero) }
        ctrl.systemWindowAt = { _ in Self.notes.info }
        await start("Scroll through the list")
        var args = at(400, 350)
        args["direction"] = "down"
        try await call("scroll-end", "scroll", args)
        let answer = try XCTUnwrap(outputItem("scroll-end")?.text)
        XCTAssertTrue(answer.contains("scroll_boundary_possible"), answer)
        XCTAssertTrue(answer.contains("unconfirmed"), answer)
    }

    func testAClickThatChangedNothingSaysSoAndOneThatDidSaysThat() async throws {
        let screen = TestBox(Self.frame(1))
        let d = driver([Self.notes],
                       effect: { _, n in if n == 2 { screen.set(Self.frame(120)) }; return nil })
        try await live(d, shots: TestBox(nil))
        ctrl.displayScreenshotProvider = { _ in (screen.get(), 1440, 900, .zero) }
        ctrl.systemWindowAt = { p in [Self.notes].first { $0.rect.contains(p) }?.info }
        await start("Press the button")

        try await call("c1", "click", at(400, 350))
        let dead = try XCTUnwrap(outputItem("c1")?.text)
        XCTAssertTrue(dead.contains("\"screen_changed\":false"), dead)
        XCTAssertTrue(dead.contains("\"outcome\":\"unconfirmed\""), dead)
        XCTAssertTrue(dead.lowercased().contains("nothing on screen changed"), dead)
        XCTAssertTrue(dead.contains("\"ok\":true"), "the driver delivered it; the fact says what the screen shows")

        try await call("c2", "click", at(420, 360))
        let live = try XCTUnwrap(outputItem("c2")?.text)
        XCTAssertTrue(live.contains("\"screen_changed\":true"), live)
        XCTAssertFalse(live.lowercased().contains("nothing on screen changed"), live)
    }

    func testTheSameDeadStepThreeTimesStopsTheLoopInsteadOfRetrying() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        await start("Press the button")
        let spot = at(400, 350)

        try await call("c1", "click", spot)
        try await call("c2", "click", spot)
        XCTAssertTrue(outputItem("c2")?.text.contains("\"repeat\":2") == true, outputItem("c2")?.text ?? "")
        try await call("c3", "click", spot)
        let third = try XCTUnwrap(outputItem("c3")?.text)
        XCTAssertTrue(third.contains("\"repeat\":3"), third)
        XCTAssertTrue(third.lowercased().contains("stop repeating"), third)
        XCTAssertEqual(acts.count, 3)

        let fourth = try await call("c4", "click", spot)
        XCTAssertFalse(fourth.ok)
        XCTAssertEqual(fourth.refusalCode, "repeat_loop")
        XCTAssertEqual(acts.count, 3, "the fourth identical step is not sent to the app")
        XCTAssertNotEqual(ctrl.lastProblem, nil)

        let other = try await call("c5", "click", at(500, 400))
        XCTAssertTrue(other.ok, "a different step still runs")
        XCTAssertEqual(acts.count, 4)
    }

    /// "Wait 3 seconds" for a page that is there after half a second costs half a second, but never cuts a load, a
    /// still screen or a wait the person asked for short.
    func testAWaitEndsWhenWhatItWaitedForHasLoaded() async throws {
        typealias Load = (task: String, seconds: Double, paints: Double?, busyUntil: Double, took: ClosedRange<Double>)
        for load in [("Open the report", 0.7, 0.04, 0, 0.1...0.55), ("Open the report", 0.7, 0.04, 0.24, 0.24...0.65),
                     ("Open the report", 0.25, nil, 0, 0.24...0.6), ("Wait a second, then look", 0.25, 0.03, 0, 0.24...0.6)] as [Load] {
            try await live(driver([Self.notes]))
            ctrl.loadedStillSec = 0.08
            await start(load.task)
            ctrl.keyboardTarget = Self.notes.info
            let start = LiveClock.monotonicSeconds()
            let since = { @Sendable in LiveClock.monotonicSeconds() - start }
            ctrl.regionLuma = { _, _ in Array(repeating: load.paints.map { since() > $0 } == true ? 200 : 20, count: 64 * 48) }
            ctrl.pageState = { _ in PageState(busy: since() < load.busyUntil, title: "A", url: "a") }
            adapter.playReply("resp_load", [("load", "wait", ["seconds": load.seconds])])
            await expect(5) { outputItem("load") != nil }
            XCTAssertTrue(load.took.contains(since()), "\(load): took \(since())")
        }
    }

    func testAdditionPreservesRequestedWait() async throws {
        try await live(driver([Self.notes]))
        await start("Wait a second")
        adapter.playReply("resp_delay", [("delay", "wait", ["seconds": 0.35])])
        try await Task.sleep(for: .milliseconds(40))
        ctrl.submitOrSteerPrompt("Also add a note afterwards.")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(outputItem("delay"))
        await expect(2) { outputItem("delay") != nil }
        XCTAssertFalse(outputItem("delay")?.text.contains("interrupted") == true)
    }

    /// The defect: a link's page starts loading a moment after the click, so the screen is still at first, then
    /// it paints, then sits on a blank image slot until the image arrives. The model must get the finished page.
    func testALinkThatLoadsLateIsShownOnceThePageHasFinished() async throws {
        let before = Self.gray(0.2), text = Self.gray(0.6), done = Self.gray(0.9)
        let (sent, waited) = try await clickAndWatch(
            screen: { ms in guard let ms else { return before }; return ms < 150 ? before : ms < 320 ? text : done },
            page: { ms in PageState(busy: ms >= 145 && ms < 320, title: ms < 150 ? "A" : "B", url: ms < 150 ? "a" : "b") })
        XCTAssertEqual(sent, done, "the model sees the finished page, not the one before the click or mid-load")
        XCTAssertLessThan(waited, 900, "sent soon after the page finished")
    }

    func testAnEditThatShowsAtOnceIsSentAtOnce() async throws {
        let before = Self.gray(0.2), typed = Self.gray(0.5)
        let (sent, waited) = try await clickAndWatch(screen: { $0 == nil ? before : typed }, page: nil)
        XCTAssertEqual(sent, typed)
        XCTAssertLessThan(waited, 250, "a change already on screen only needs a short still check")
    }

    func testAClickThatChangesNothingWaitsOnlyTheShortStartWindow() async throws {
        let still = Self.gray(0.2)
        let (sent, waited) = try await clickAndWatch(screen: { _ in still }, page: nil)
        XCTAssertEqual(sent, still)
        XCTAssertGreaterThan(waited, 100, "gives the change time to begin")
        XCTAssertLessThan(waited, 300, "then sends the unchanged screen instead of waiting on")
        let page = PageState(busy: false, title: "A", url: "a")
        let (_, webWaited) = try await clickAndWatch(screen: { _ in still }, page: { _ in page })
        XCTAssertGreaterThan(webWaited, 380, "a page gets longer to start loading")
        XCTAssertLessThan(webWaited, 700)
    }

    func testEndlessMotionIsCapped() async throws {
        let page = PageState(busy: false, title: "Video", url: "v")
        // Every sample differs from the last, so the motion never looks still whatever the sampling rate.
        let samples = TestBox(0)
        let clickedAt = TestBox<UInt64?>(nil)
        try await live(driver([Self.notes], effect: { _, _ in clickedAt.set(LiveClock.monotonicNanoseconds()); return nil }), on: [Self.notes])
        XCTAssertEqual(ctrl.outcomeMotionCapMS, 1_500.0)
        ctrl.outcomeMotionCapMS = 300.0
        let since = { @Sendable in clickedAt.get().map { Double(LiveClock.monotonicNanoseconds() - $0) / 1e6 } }
        let frame = { @Sendable (ms: Double?) -> Data in
            guard ms != nil else { return Self.gray(0.3) }
            let n = samples.mutate { n -> Int in n += 1; return n }
            return Self.gray(0.1 + CGFloat(n % 2) * 0.5)
        }
        ctrl.displayScreenshotProvider = { _ in (frame(since()), 1440, 900, .zero) }
        ctrl.regionLuma = { _, _ in
            CGImageSourceCreateWithData(frame(since()) as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                .flatMap { FrameChangeDetector.lumaGrid(from: $0, columns: 64, rows: 48) }
        }
        ctrl.pageState = { _ in page }
        await start("Open the link")
        let click = try await call("c1", "click", at(400, 350))
        XCTAssertTrue(click.ok)
        let step = try XCTUnwrap(ctrl.pendingStep)
        let waitedMS = Double((step.capturedNS ?? 0) - step.doneNS) / 1e6
        XCTAssertGreaterThan(waitedMS, 250)
        XCTAssertLessThan(waitedMS, 800, "video or a spinner never stalls the step for long")
    }

    func testEachStepIsTimedFromActionToTheModelsNextCall() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        await start("Click Notes")

        let r = try await call("c1", "click", at(400, 350))
        XCTAssertTrue(r.ok)
        await expect(3, "the step is stamped when its output goes out") { ctrl.pendingStep?.sentNS != nil }
        let step = try XCTUnwrap(ctrl.pendingStep)
        XCTAssertEqual(step.kind, "click")
        XCTAssertNotNil(step.capturedNS)
        XCTAssertGreaterThan(step.jpegBytes ?? 0, 0)
        XCTAssertGreaterThanOrEqual(step.capturedNS ?? 0, step.doneNS + 25_000_000, "capture follows the post-action settle")

        adapter.playReply("resp_next", [("c2", "move", ["x": 0.5, "y": 0.5])])
        await expect(3, "the model's next call closes the step") { ctrl.pendingStep == nil }
    }

    func testPhaseAndLastProblemFollowTheTask() async throws {
        let d = driver([Self.notes],
                       effect: { _, _ in ["effect": "refused", "code": "blocked_app", "reason": "blocked"] })
        try await live(d, on: [Self.notes])
        var phases: [AgentPhase] = []
        let watch = ctrl.$phase.sink { phases.append($0) }
        defer { watch.cancel() }
        XCTAssertEqual(ctrl.phase, .idle)
        await start("Click Notes")
        XCTAssertEqual(ctrl.phase, .thinking)

        let done = expectation(description: "receipt")
        ctrl.onActionReceipt = { _ in done.fulfill() }
        adapter.playReply("resp_c1", [("c1", "click", at(400, 350))], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_c1","output":[{"type":"function_call"}]}}"#)
        await fulfillment(of: [done], timeout: 3)
        _ = await waitUntil { outputItem("c1") != nil }
        XCTAssertTrue(phases.contains(.acting))
        XCTAssertEqual(ctrl.phase, .thinking, "back to waiting on the model")
        XCTAssertEqual(ctrl.lastProblem, "That app is off limits.")

        adapter.playReply("resp_end", [])
        _ = await waitUntil { ctrl.phase == .idle }
        XCTAssertEqual(ctrl.phase, .idle, "the model finished the task")
        ctrl.submitOrSteerPrompt("Try again")
        XCTAssertNil(ctrl.lastProblem, "a new task clears it")
        ctrl.stopSession()
        XCTAssertEqual(ctrl.phase, .idle)
    }

    func testATaskThatEndsOnAFailedStepSaysSo() async throws {
        for fails in [true, false] {
            try await scripted()
            ctrl.controlAt = Self.controls([Self.control("AXButton", "Send", CGRect(x: 600, y: 300, width: 80, height: 30))])
            await script("s1", "click 640 315")
            if !fails {
                await script("s2", "click 200 600")
            }
            adapter.playReply("end", [])
            await expect(3) { !ctrl.isSessionRunning }
            XCTAssertEqual(ctrl.issue?.kind, fails ? .notFinished : nil)
        }
    }

    func testTheModelSetsAPlainTaskTitle() async throws {
        try await live(driver([]))
        await start("let's play 2048")
        adapter.playReply("resp_t", [("s1", "status", ["title": "Play_2048"])], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_t","output":[{"type":"function_call"}]}}"#)
        _ = await waitUntil { ctrl.taskLabel == "Play 2048" }
        XCTAssertEqual(ctrl.taskLabel, "Play 2048")
        await expect(3, "the title call is answered so the task goes on") { outputItem("s1") != nil }
        XCTAssertEqual(LiveCompanionController.pillTitle(String(repeating: "word ", count: 20)).count, 40)
        assertCleanLabels()
    }

    func testMissingReadbackIsNotAConfirmedNavigation() async {
        for changed in [true, false] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "next"
            let r = ComputahActionReceipt(ok: true, commandID: "next", toolCallID: "next", method: "act",
                                          elapsedMS: 1, effectKind: "unverifiable")
            let receipts = c.receipts()
            await c.replyWithScreen(r, callID: "next", epoch: c.coordinator.stateEpoch, kind: "hotkey", observedChange: changed)
            XCTAssertEqual(c.issue?.kind, changed ? nil : .navigationUnconfirmed)
            XCTAssertEqual(receipts.get(), [r])
            XCTAssertNil(c.actionTail)
        }
    }

    func testUnverifiedLocalInputIsReportedWithoutSendingItAgain() async {
        for kind in [CommandKind.hotkey, .scroll] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "nav"
            let receipt = ComputahActionReceipt(ok: true, commandID: "nav", toolCallID: "nav", method: "act",
                                                elapsedMS: 5, refusalCode: "suspected_noop", effectKind: "suspected_noop")
            let receipts = c.receipts()
            await c.replyWithScreen(receipt, callID: "nav", epoch: c.coordinator.stateEpoch, kind: kind.rawValue)
            XCTAssertFalse(c.isSessionRunning)
            XCTAssertNil(c.instantCallID)
            XCTAssertNil(c.actionTail)
            XCTAssertNotNil(c.lastProblem)
            XCTAssertNotNil(c.issue)
            XCTAssertEqual(c.issue?.title, c.lastProblem)
            XCTAssertEqual(receipts.get(), [receipt])
        }
    }

    func testNoNoticeForVerifiedOrVisiblyChangedInputAndNoDisplacedWarnings() async {
        for (effect, changed, warning) in [("confirmed", false, false), ("suspected_noop", true, false), ("suspected_noop", false, true)] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            c.instantCallID = "nav"
            if warning { c.issue = LiveIssue(.limitReached) }
            let r = ComputahActionReceipt(ok: true, commandID: "nav", toolCallID: "nav", method: "act", elapsedMS: 1, effectKind: effect)
            await c.replyWithScreen(r, callID: "nav", epoch: c.coordinator.stateEpoch, kind: "scroll", observedChange: changed)
            XCTAssertEqual(c.issue?.kind, warning ? .limitReached : nil)
            XCTAssertEqual(c.lastProblem != nil, warning)
        }
    }
}

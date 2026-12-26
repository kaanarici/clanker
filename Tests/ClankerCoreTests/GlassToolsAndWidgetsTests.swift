import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class GlassToolsAndWidgetsTests: XCTestCase {

    // MARK: - Frost Spotlight

    @MainActor
    func testFrostSpotlightUpsertIrisAndClear() {
        let engine = OverlayStageEngine()
        let rect = CGRect(x: 200, y: 150, width: 320, height: 54)
        engine.upsertFrost(id: "spot-1", targetRectCG: rect, nowSec: 10.0)

        let early = engine.tick(nowSec: 10.05)
        XCTAssertEqual(early.frosts.count, 1)
        XCTAssertEqual(early.frosts[0].targetRectCG, rect)
        let pEarly = early.frosts[0].irisProgress(at: 10.05)
        let pDone = early.frosts[0].irisProgress(at: 10.50)
        XCTAssertGreaterThan(pEarly, 0)
        XCTAssertLessThan(pEarly, pDone)
        XCTAssertEqual(pDone, 1.0, accuracy: 0.001)

        XCTAssertTrue(engine.annotationSummaries().contains { $0.id == "spot-1" && $0.kind == "frost" })

        let removed = engine.removeAnnotations { id, _ in id == "spot-1" }
        XCTAssertEqual(removed, 1)
        XCTAssertTrue(engine.tick(nowSec: 10.6).frosts.isEmpty)
    }

    @MainActor
    func testFrostShapeViaInkToolStream() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(
            configuration: .preferredTerraFast,
            runtimeAPIKey: "sk-test-fake",
            transport: ws
        )
        adapter.stream.pixels = false  // raw wire JSON below, in fractions
        let ctrl = LiveCompanionController(modelAdapter: adapter)
        ctrl.publishFreshFixtureObservation()

        await startTask(ctrl, "show me the boarding pass", on: ws)
        let reply = """
        {"type":"response.created","response":{"id":"resp_frost_1"}}
        {"type":"response.output_item.added","item":{"id":"item_1","type":"function_call","call_id":"call_frost","name":"ink"}}
        {"type":"response.function_call_arguments.done","item_id":"item_1","arguments":"{\\"strokes\\":[{\\"shape\\":\\"frost\\",\\"id\\":\\"pass\\",\\"points\\":[[0.2,0.3],[0.6,0.45]]}]}"}
        {"type":"response.completed","response":{"id":"resp_frost_1"}}
        """
        for line in reply.split(separator: "\n") { ws.pushIncoming(String(line)) }

        let appeared = await waitUntil(3) { !ctrl.renderSnapshot.frosts.isEmpty }
        XCTAssertTrue(appeared)
        XCTAssertEqual(ctrl.renderSnapshot.frosts.count, 1)
        let r = ctrl.renderSnapshot.frosts[0].targetRectCG
        XCTAssertGreaterThan(r.width, 100)
        XCTAssertGreaterThan(r.height, 40)
        await adapter.disconnect()
    }

    // MARK: - Interactive Glass Widgets (Streaming Skeleton -> Ready)

    func testWidgetHTMLShellSanitizesExternalLoadersAndInjectsDesignSystem() {
        let raw = """
        <script src="https://evil.example/a.js"></script>
        <iframe src="https://evil.example"></iframe>
        <link rel="stylesheet" href="https://evil.example/style.css">
        <object data="https://evil.example/o"></object>
        <embed src="https://evil.example/e">
        <div class="card">
          <input type="range" id="s" min="0" max="100" value="42">
          <svg width="80" height="40"><circle cx="20" cy="20" r="10"/></svg>
        </div>
        <script>document.getElementById('s').oninput = e => window.computah.send(e.target.value);</script>
        """
        let wrapped = WidgetHTMLShell.wrap(html: raw, title: "Slider Demo", accentHex: "#129E95")
        XCTAssertTrue(wrapped.contains(WidgetHTMLShell.contentSecurityPolicy))
        XCTAssertTrue(wrapped.contains("--cl-accent: #129E95;"))
        XCTAssertTrue(wrapped.contains("window.computah"))
        XCTAssertTrue(wrapped.contains("<input type=\"range\""))
        XCTAssertTrue(wrapped.contains("<svg"))
        XCTAssertFalse(wrapped.contains("evil.example"))
        for tag in ["<iframe", "<object", "<embed"] { XCTAssertFalse(wrapped.contains(tag), tag) }
        // The policy is spelled out here, so loosening it in the source fails.
        let policy = WidgetHTMLShell.contentSecurityPolicy
        XCTAssertTrue(policy.hasPrefix("default-src 'none'"), policy)
        for opening in ["connect-src", "frame-src", "http", "*", "unsafe-eval"] { XCTAssertFalse(policy.contains(opening), opening) }

        // Malicious accent CSS injection and unclosed iframe/object tags are rejected/stripped.
        let hostile = WidgetHTMLShell.wrap(
            html: "<iframe src=\"https://evil.example\"><object data=\"https://evil.example\"><div>ok</div>",
            title: "Safe",
            accentHex: "#2B6AF5; background: url(https://evil.example)"
        )
        XCTAssertTrue(hostile.contains("--cl-accent: #2B6AF5;"))
        XCTAssertFalse(hostile.contains("evil.example"))
        XCTAssertFalse(hostile.contains("<iframe"))
        XCTAssertFalse(hostile.contains("<object"))
    }

    @MainActor
    func testShowWidgetStreamsBuildingCardWithoutRawHTMLThenCommitsReady() async {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(
            configuration: .preferredTerraFast,
            runtimeAPIKey: "sk-test-fake",
            transport: ws
        )
        let ctrl = LiveCompanionController(modelAdapter: adapter)
        ctrl.publishFreshFixtureObservation()

        await startTask(ctrl, "draw an interactive slider", on: ws)
        ws.pushIncoming(#"{"type":"response.created","response":{"id":"resp_w1"}}"#)
        ws.pushIncoming(#"{"type":"response.output_item.added","item":{"id":"item_w1","type":"function_call","call_id":"call_w1","name":"show_widget"}}"#)
        // Partial delta with title + x + y + incomplete raw HTML
        ws.pushIncoming(#"{"type":"response.function_call_arguments.delta","item_id":"item_w1","delta":"{\"id\":\"calc\",\"title\":\"Compound Growth\",\"x\":0.5,\"y\":0.5,\"html\":\"<div><span>partial raw"}"#)

        let buildingShown = await waitUntil(3) { ctrl.activeWidgets.first?.phase == .building }
        XCTAssertTrue(buildingShown, "Expected frosted building skeleton before HTML finishes streaming")
        XCTAssertEqual(ctrl.activeWidgets.first?.title, "Compound Growth")
        XCTAssertEqual(ctrl.activeWidgets.first?.html, "", "Raw streaming HTML must never be exposed during building phase")

        // Complete arguments arrive
        ws.pushIncoming(#"{"type":"response.function_call_arguments.done","item_id":"item_w1","arguments":"{\"id\":\"calc\",\"title\":\"Compound Growth\",\"x\":0.5,\"y\":0.5,\"width\":420,\"height\":300,\"html\":\"<div><input type='range' value='50'/></div>\"}"}"#)
        ws.pushIncoming(#"{"type":"response.completed","response":{"id":"resp_w1"}}"#)

        let readyShown = await waitUntil(3) { ctrl.activeWidgets.first?.phase == .ready }
        XCTAssertTrue(readyShown)
        XCTAssertEqual(ctrl.activeWidgets.first?.id, "calc")
        XCTAssertEqual(ctrl.activeWidgets.first?.size, CGSize(width: 420, height: 300))
        XCTAssertTrue(ctrl.activeWidgets.first?.html.contains("<input type='range'") == true)

        var received: (String, String)?
        ctrl.onWidgetInteraction = { id, payload in received = (id, payload) }
        ctrl.handleWidgetMessage(widgetID: "calc", payload: "{\"rate\":7.5}")
        XCTAssertEqual(received?.0, "calc")
        XCTAssertEqual(received?.1, "{\"rate\":7.5}")

        ctrl.dismissWidget(id: "calc")
        XCTAssertTrue(ctrl.activeWidgets.isEmpty)
        await adapter.disconnect()
    }

    // MARK: - Native SwiftUI Widget Blocks & Expression Engine

    func testWidgetExpressionEvaluatesCompoundGrowthFormula() {
        let env: [String: Double] = ["monthly": 500, "rate": 7, "x": 20]
        let balance = WidgetExpression.evaluate("monthly * 12 * ((pow(1 + rate / 100, x) - 1) / (rate / 100))", env: env)
        XCTAssertNotNil(balance)
        XCTAssertGreaterThan(balance ?? 0, 200_000)
        XCTAssertEqual(WidgetExpression.format(500, style: "currency"), "$500")
        XCTAssertEqual(WidgetExpression.format(12.5, style: "currency"), "$12.50")
        XCTAssertEqual(WidgetExpression.format(12.0, style: "currency"), "$12.00")
        XCTAssertEqual(WidgetExpression.format(7.0, style: "percent"), "7.0%")
        XCTAssertEqual(WidgetExpression.format(142_000, style: "currency_delta"), "+$142k")

        let tricky = #"<ifr<iframe src="https://evil.example">ame src="https://evil.example"><script src="https://evil.example/x.js"><link href="//evil.example/a.css"><div>ok</div>"#
        let cleaned = WidgetHTMLShell.sanitize(tricky)
        XCTAssertFalse(cleaned.localizedCaseInsensitiveContains("iframe"))
        XCTAssertFalse(cleaned.localizedCaseInsensitiveContains("script"))
        XCTAssertFalse(cleaned.localizedCaseInsensitiveContains("evil.example"))
        XCTAssertTrue(cleaned.contains("<div>ok</div>"))
        let wrappedNewlineAccent = WidgetHTMLShell.wrap(html: "<p>hi</p>", title: "Test", accentHex: "#123456\n")
        XCTAssertTrue(wrappedNewlineAccent.contains("--cl-accent: #2B6AF5;"))
        XCTAssertFalse(wrappedNewlineAccent.contains("#123456"))
    }

    @MainActor
    func testShowWidgetStreamsNativeSwiftUIBlocksIncrementally() async {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(
            configuration: .preferredTerraFast,
            runtimeAPIKey: "sk-test-fake",
            transport: ws
        )
        let ctrl = LiveCompanionController(modelAdapter: adapter)
        ctrl.publishFreshFixtureObservation()

        await startTask(ctrl, "make a native compound growth calculator", on: ws)
        ws.pushIncoming(#"{"type":"response.created","response":{"id":"resp_nb1"}}"#)
        ws.pushIncoming(#"{"type":"response.output_item.added","item":{"id":"item_nb1","type":"function_call","call_id":"call_nb1","name":"show_widget"}}"#)
        // First block completes while the rest of the JSON is still streaming
        ws.pushIncoming(#"{"type":"response.function_call_arguments.delta","item_id":"item_nb1","delta":"{\"id\":\"native-calc\",\"title\":\"Compound Growth\",\"x\":0.5,\"y\":0.5,\"blocks\":[{\"kind\":\"metric\",\"label\":\"20-Year Balance\",\"expr\":\"monthly * 240\",\"format\":\"currency\"},{\"kind\":\"slid"}"#)

        let streamedOneBlock = await waitUntil(3) {
            ctrl.activeWidgets.first?.phase == .building && ctrl.activeWidgets.first?.blocks.count == 1
        }
        XCTAssertTrue(streamedOneBlock, "Expected first native SwiftUI block to appear while streaming")

        // Complete payload arrives with slider + chart + toggle
        ws.pushIncoming(#"{"type":"response.function_call_arguments.done","item_id":"item_nb1","arguments":"{\"id\":\"native-calc\",\"title\":\"Compound Growth\",\"x\":0.5,\"y\":0.5,\"width\":410,\"height\":360,\"blocks\":[{\"kind\":\"metric\",\"label\":\"20-Year Balance\",\"expr\":\"monthly * 12 * ((pow(1 + rate / 100, 20) - 1) / (rate / 100))\",\"format\":\"currency\"},{\"kind\":\"chart\",\"style\":\"area\",\"formula\":{\"min_x\":0,\"max_x\":20,\"steps\":20,\"expr\":\"monthly * 12 * ((pow(1 + rate / 100, x) - 1) / (rate / 100))\",\"baseline_expr\":\"monthly * 12 * x\"}},{\"kind\":\"slider\",\"id\":\"monthly\",\"label\":\"Monthly deposit\",\"min\":100,\"max\":2000,\"step\":50,\"value\":500,\"format\":\"currency\"},{\"kind\":\"slider\",\"id\":\"rate\",\"label\":\"Annual return\",\"min\":2,\"max\":12,\"step\":0.5,\"value\":7,\"format\":\"percent\"}]}"}"#)
        ws.pushIncoming(#"{"type":"response.completed","response":{"id":"resp_nb1"}}"#)

        let ready = await waitUntil(3) {
            ctrl.activeWidgets.first?.phase == .ready && ctrl.activeWidgets.first?.blocks.count == 4
        }
        XCTAssertTrue(ready)
        await adapter.disconnect()
    }

    // MARK: - Helpers

    @MainActor
    func testSpawnHelpersPaletteCapAndPerHelperIsolation() {
        let ctrl = LiveCompanionController()
        ctrl.publishFreshFixtureObservation()
        ctrl.orbHomeCG = { CGPoint(x: 500, y: 700) }

        let h1 = try? ctrl.spawnHelper(name: "Flights", task: "Check gate").get()
        let h2 = try? ctrl.spawnHelper(name: "Hotel", task: "Find check-in").get()
        let h3 = try? ctrl.spawnHelper(name: "Notes", task: "Summarize").get()
        XCTAssertEqual(h1?.color, .teal)
        XCTAssertEqual(h2?.color, .amber)
        XCTAssertEqual(h3?.color, .violet)
        XCTAssertEqual(ctrl.activeHelpers.count, 3)

        // 4th concurrent helper hits the palette cap cleanly — even when one visible marble is fading `.done`.
        if let h3 { ctrl.updateHelperState(id: h3.id, phase: .done) }
        if case .failure(let err) = ctrl.spawnHelper(name: "Extra", task: "Overflow") {
            XCTAssertEqual(err, .capacityReached(limit: 3))
        } else {
            XCTFail("Expected capacityReached for 4th concurrent helper")
        }

        // Visuals owned by h1 are removed when stopping only h1; h2's visuals remain intact
        let h1ID = h1!.id
        let h2ID = h2!.id
        ctrl.overlayEngine.upsertFrost(id: "f1", targetRectCG: CGRect(x: 10, y: 10, width: 100, height: 40), ownerID: h1ID, accentColor: .teal)
        ctrl.overlayEngine.upsertFrost(id: "f2", targetRectCG: CGRect(x: 200, y: 10, width: 100, height: 40), ownerID: h2ID, accentColor: .amber)
        ctrl.activeWidgets.append(OverlayWidgetState(id: "w1", title: "Flight Card", html: "<p>TP 238</p>", anchorCG: CGPoint(x: 300, y: 300), phase: .ready, ownerID: h1ID, accentColor: .teal))
        ctrl.activeWidgets.append(OverlayWidgetState(id: "w2", title: "Hotel Card", html: "<p>Alfama</p>", anchorCG: CGPoint(x: 500, y: 300), phase: .ready, ownerID: h2ID, accentColor: .amber))

        ctrl.stopHelper(id: h1ID)
        XCTAssertEqual(ctrl.activeHelpers.map(\.id), [h2ID, h3!.id])
        XCTAssertEqual(ctrl.activeWidgets.map(\.id), ["w2"])
        let now = LiveClock.monotonicSeconds()
        let immediate = ctrl.overlayEngine.tick(nowSec: now + 0.05)
        XCTAssertEqual(immediate.frosts.first(where: { $0.id == "f1" })?.isCancelled, true)
        XCTAssertEqual(immediate.frosts.first(where: { $0.id == "f2" })?.isCancelled, false)
        // After a few animation frames (~0.3s), f1 finishes fading out while f2 stays live.
        var snap = immediate
        for step in 1...4 { snap = ctrl.overlayEngine.tick(nowSec: now + 0.05 + Double(step) * 0.1) }
        XCTAssertEqual(snap.frosts.map(\.id), ["f2"])

        // Global Stop clears every remaining helper
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        XCTAssertTrue(ctrl.activeHelpers.isEmpty)
    }

    func testTheMainAgentAsksBeforeWaitingHelpersWhoKeepTheirOrder() async {
        let turn = ConfirmTurn()
        let gotFirst = await turn.acquire(ownerID: "helper-1", isMain: false)
        XCTAssertTrue(gotFirst)

        var order: [String] = []
        let orderLock = NSLock()
        func record(_ who: String) { orderLock.withLock { order.append(who) } }

        let tHelper2 = Task {
            let ok = await turn.acquire(ownerID: "helper-2", isMain: false)
            XCTAssertTrue(ok)
            record("helper-2")
            await turn.release(ownerID: "helper-2")
        }
        let queued1 = await waitUntilAsync(2) { await turn.waitingCount == 1 }
        XCTAssertTrue(queued1)

        let tHelper3 = Task {
            let ok = await turn.acquire(ownerID: "helper-3", isMain: false)
            XCTAssertTrue(ok)
            record("helper-3")
            await turn.release(ownerID: "helper-3")
        }
        let queued2 = await waitUntilAsync(2) { await turn.waitingCount == 2 }
        XCTAssertTrue(queued2)

        let tMain = Task {
            let ok = await turn.acquire(ownerID: "main", isMain: true)
            XCTAssertTrue(ok)
            record("main")
            await turn.release(ownerID: "main")
        }
        let queued3 = await waitUntilAsync(2) { await turn.waitingCount == 3 }
        XCTAssertTrue(queued3)

        await turn.release(ownerID: "helper-1")
        _ = await (tHelper2.value, tHelper3.value, tMain.value)

        // Main jumps ahead of queued helpers; helpers stay FIFO behind main.
        XCTAssertEqual(order, ["main", "helper-2", "helper-3"])

        // Same-owner concurrent acquire must queue (no re-entry) and stale tokens cannot unlock a newer lease.
        let tok1 = await turn.acquireToken(ownerID: "main", isMain: true)
        XCTAssertNotNil(tok1)
        let enteredSecond = TestBox(false)
        let tSecondMain = Task { () -> UUID? in
            let tok = await turn.acquireToken(ownerID: "main", isMain: true)
            enteredSecond.set(tok != nil)
            return tok
        }
        let mainQueued = await waitUntilAsync(2) { await turn.waitingCount == 1 }
        XCTAssertTrue(mainQueued)
        XCTAssertFalse(enteredSecond.get(), "second main confirm must wait rather than re-enter")
        if let tok1 { await turn.release(token: tok1) }
        let tok2 = await tSecondMain.value
        XCTAssertNotNil(tok2)
        // Releasing stale tok1 again must not revoke tok2.
        if let tok1 { await turn.release(token: tok1) }
        let tThird = Task { await turn.acquireToken(ownerID: "helper-after", isMain: false) }
        let thirdQueued = await waitUntilAsync(2) { await turn.waitingCount == 1 }
        XCTAssertTrue(thirdQueued)
        if let tok2 { await turn.release(token: tok2) }
        let tok3 = await tThird.value
        XCTAssertNotNil(tok3)
        if let tok3 { await turn.release(token: tok3) }
    }

    // MARK: - Passive Overlay Filter, Luna Pill Summarizer, Anti-Stacking & Draggable Labels

    func testPassiveOverlayWindowSkipsUnfocusedAccessoryOverlaysLikeAquaVoiceButKeepsFocusedPanels() {
        // Aqua Voice floating HUD at layer 3 (accessory app, not focused) must be skipped so ChatGPT underneath receives typing.
        XCTAssertTrue(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "Aqua Voice", isRegularApp: false, isFocusedApp: false))
        // Focused accessory panels (Spotlight, Raycast) remain clickable.
        XCTAssertFalse(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "Raycast", isRegularApp: false, isFocusedApp: true))
        // Regular app floating sheets/palettes remain clickable.
        XCTAssertFalse(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "ChatGPT", isRegularApp: true, isFocusedApp: false))
        // System pass-through chrome is always skipped.
        XCTAssertTrue(LiveCompanionController.isPassiveOverlayWindow(layer: 0, ownerName: "Dock", isRegularApp: false, isFocusedApp: false))
    }

    func testPillSummarizerUsesGPT6LunaAndSanitizesToShortLabel() async {
        let capturedModel = TestBox<String?>(nil)
        let summarizer = PillSummarizer { req in
            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            let model = body?["model"] as? String
            capturedModel.mutate { $0 = model }
            let respJSON = #"{"output_text":"  \"Checking ChatGPT.\"  "}"#
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(respJSON.utf8), resp)
        }
        let summary = await summarizer.summarizeTask("Hey um can you check my ChatGPT conversation for the summary", apiKey: "sk-test")
        XCTAssertEqual(summary, "Checking ChatGPT")
        XCTAssertEqual(capturedModel.get(), "gpt-6-luna")
        XCTAssertEqual(PillSummarizer.localTaskLabel(for: "hey um can you open safari please"), "Open safari please")
        XCTAssertEqual(PillSummarizer.localTaskLabel(for: "Clanker, add bananas to the list"), "Add bananas")
        XCTAssertEqual(PillSummarizer.localTaskLabel(for: "Turn this into a numbered list"), "Turn this")
        XCTAssertEqual(PillSummarizer.sanitize("Status: finding_cheap_flights_now!", maxWords: 3, maxChars: 26), "Finding cheap flights")
    }

    @MainActor
    func testSubmittingPromptClearsStaleLiveTranscriptImmediately() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        ctrl.liveTranscript = "previous spoken turn"
        ctrl.isUserSpeaking = false
        ctrl.submitOrSteerPrompt("Open Safari")
        XCTAssertEqual(ctrl.liveTranscript, "")
        XCTAssertEqual(ctrl.taskLabel, "Open Safari")
    }

    @MainActor
    func testWidgetsReplaceSameTitleAndCascadeDistinctCardsWithoutStacking() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let obs = ctrl.publishFreshFixtureObservation()
        ctrl.overlayEngine.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1600, height: 1000)]

        func makeWidgetCmd(id: String, title: String) -> ActivePreviewCommand {
            var p = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])
            p.widgetTitle = title
            p.widgetBlocks = [.text(body: "Hello", icon: nil)]
            return ActivePreviewCommand(
                commandID: id, kind: .showWidget,
                sourceObservation: obs, payload: p
            )
        }

        let firstID = ctrl.commitWidget(from: makeWidgetCmd(id: "c1", title: "Project Progress"))
        let updatedID = ctrl.commitWidget(from: makeWidgetCmd(id: "c2", title: "Project Progress"))
        XCTAssertEqual(ctrl.activeWidgets.count, 1, "Same-title widget without explicit id updates in place")
        XCTAssertEqual(firstID, updatedID)

        _ = ctrl.commitWidget(from: makeWidgetCmd(id: "c3", title: "Budget Summary"))
        XCTAssertEqual(ctrl.activeWidgets.count, 2)
        let a = ctrl.activeWidgets[0].anchorCG
        let b = ctrl.activeWidgets[1].anchorCG
        XCTAssertGreaterThan(hypot(a.x - b.x, a.y - b.y), 200, "Distinct widgets cascade cleanly instead of stacking")
    }

    @MainActor
    func testMoveLabelDragsExistingLabelToNewAnchor() {
        let engine = OverlayStageEngine()
        engine.upsertLabel(id: "lbl-1", anchorCG: CGPoint(x: 200, y: 200), text: "Drag me", reduceMotion: true)
        engine.moveLabel(id: "lbl-1", toCG: CGPoint(x: 420, y: 310))
        XCTAssertEqual(engine.label(id: "lbl-1")?.anchorCG, CGPoint(x: 420, y: 310))
    }

    @MainActor
    func testHelpersDisabledByDefaultAndHelperResultReportsAtIdle() async {
        let prefs = CompanionPreferences()
        XCTAssertFalse(prefs.enableHelpers, "Helpers must be off by default until enabled in Settings")

        let ws = MockLiveWebSocketTransport()
        var livePrefs = prefs
        livePrefs.model = .preferredTerraFast
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, runtimeAPIKey: "sk-test", transport: ws, allowHelpers: true)
        try? await adapter.ensureConnected()
        let ctrl = LiveCompanionController(preferences: livePrefs, modelAdapter: adapter)
        ctrl.helperTransportFactory = { MockLiveWebSocketTransport() }
        ctrl.publishFreshFixtureObservation()

        // While user is speaking, helper report queues instead of interrupting.
        ctrl.isUserSpeaking = true
        ctrl.enqueueHelperReport(name: "Flights", summary: "Found 3 nonstop options")
        XCTAssertEqual(ctrl.pendingHelperReports.count, 1)
        XCTAssertTrue(ws.sentJSONObjects().isEmpty)

        // Once user finishes speaking and main session is idle, report flushes cleanly.
        ctrl.isUserSpeaking = false
        ctrl.flushHelperReportsIfIdle()
        let flushed = await waitUntil(2) { !ws.sentJSONObjects().isEmpty }
        XCTAssertTrue(flushed)
        XCTAssertTrue(ctrl.pendingHelperReports.isEmpty)
        await adapter.disconnect()
    }

    @MainActor
    func testStaleSpokenAnswerNeverSteersAfterCardResolvedAndHelperConfirmRestoresLabel() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, runtimeAPIKey: "sk-test", transport: ws)
        try await adapter.ensureConnected()
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        let obs = ctrl.publishFreshFixtureObservation()

        // 1. Stale async readAnswer returning .unclear after card resolution must not submit a steering turn.
        let releaseRead = TestBox<CheckedContinuation<SpokenAnswer?, Never>?>(nil)
        ctrl.readAnswerOverride = { _, _ in
            await withCheckedContinuation { cont in releaseRead.set(cont) }
        }
        ctrl.taskLabel = "Editing report"
        let helperConfirm = Task {
            await ctrl.awaitOverlayConfirm(id: "h-conf", target: CGPoint(x: 400, y: 300), on: obs,
                                           label: "Send message", startEpoch: ctrl.coordinator.stateEpoch,
                                           ownerID: "helper-1", accentColor: .teal)
        }
        let shown = await waitUntil(2) { ctrl.activeConfirm?.id == "h-conf" }
        XCTAssertTrue(shown)
        XCTAssertEqual(ctrl.taskLabel, "Confirm: Send message")

        let now = LiveClock.monotonicNanoseconds()
        let handled = ctrl.answerCard(with: TranscriptUtterance(itemID: "u1", text: "hmm wait a sec", words: [], isFinal: true, speechOnsetNS: now + 10_000_000, completedNS: now + 20_000_000))
        XCTAssertTrue(handled)
        let waitingRead = await waitUntil(2) { releaseRead.get() != nil }
        XCTAssertTrue(waitingRead)

        // User approves via Tab before readAnswer returns; helper confirm exits and restores main's taskLabel.
        XCTAssertTrue(ctrl.handleConfirmTabKey())
        let outcome = await helperConfirm.value
        XCTAssertEqual(outcome, .approved)
        XCTAssertEqual(ctrl.taskLabel, "Editing report", "helper confirm must restore the main agent's taskLabel")

        let sentBefore = ws.sentJSONObjects().count
        releaseRead.get()?.resume(returning: .unclear)
        try? await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ws.sentJSONObjects().count, sentBefore, "stale card readAnswer must never steer after card dismissal")

        // Also verify direct overlayEngine resolution (without handleConfirmTabKey cancelling cardReading) blocks stale steering.
        let releaseRead2 = TestBox<CheckedContinuation<SpokenAnswer?, Never>?>(nil)
        ctrl.readAnswerOverride = { _, _ in
            await withCheckedContinuation { cont in releaseRead2.set(cont) }
        }
        let directConfirm = Task {
            await ctrl.awaitOverlayConfirm(id: "h-conf-direct", target: CGPoint(x: 400, y: 300), on: obs,
                                           label: "Post update", startEpoch: ctrl.coordinator.stateEpoch,
                                           ownerID: "helper-1", accentColor: .teal)
        }
        let shown2 = await waitUntil(2) { ctrl.activeConfirm?.id == "h-conf-direct" }
        XCTAssertTrue(shown2)
        let now2 = LiveClock.monotonicNanoseconds()
        XCTAssertTrue(ctrl.answerCard(with: TranscriptUtterance(itemID: "u2", text: "wait maybe", words: [], isFinal: true, speechOnsetNS: now2 + 10_000_000, completedNS: now2 + 20_000_000)))
        let waitingRead2 = await waitUntil(2) { releaseRead2.get() != nil }
        XCTAssertTrue(waitingRead2)
        // Resolve directly in overlayEngine BEFORE awaitOverlayConfirm unwinds; cardReading is NOT cancelled yet.
        XCTAssertEqual(ctrl.overlayEngine.resolveConfirm(id: "h-conf-direct", approved: true), .approved)
        releaseRead2.get()?.resume(returning: .unclear)
        let outcome2 = await directConfirm.value
        XCTAssertEqual(outcome2, .approved)
        try? await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ws.sentJSONObjects().count, sentBefore, "resolved overlay card must block stale readAnswer before awaitOverlayConfirm unwinds")

        // Stopping an active helper holding ConfirmTurn while a second confirm is queued must keep mutex exclusivity,
        // preserve the queued confirm's instant onConfirmResolved callback, and restore main's original taskLabel.
        ctrl.taskLabel = "Editing report"
        ctrl.activeHelpers = [HelperSummary(id: "helper-stop", name: "Mail", task: "Send mail", color: .teal, phase: .waitingForConfirm)]
        let c1 = Task {
            await ctrl.awaitOverlayConfirm(id: "h-stop-1", target: CGPoint(x: 400, y: 300), on: obs,
                                           label: "Send mail", startEpoch: ctrl.coordinator.stateEpoch,
                                           ownerID: "helper-stop", accentColor: .teal)
        }
        let shownStop1 = await waitUntil(2) { ctrl.activeConfirm?.id == "h-stop-1" }
        XCTAssertTrue(shownStop1)
        let c2 = Task {
            await ctrl.awaitOverlayConfirm(id: "h-queued-2", target: CGPoint(x: 420, y: 320), on: obs,
                                           label: "Save file", startEpoch: ctrl.coordinator.stateEpoch,
                                           ownerID: "helper-2", accentColor: .amber)
        }
        let queued2 = await waitUntilAsync(2) { await ctrl.confirmTurn.waitingCount == 1 }
        XCTAssertTrue(queued2)
        ctrl.stopHelper(id: "helper-stop")
        let shownQueued2 = await waitUntil(2) { ctrl.activeConfirm?.id == "h-queued-2" }
        XCTAssertTrue(shownQueued2)
        XCTAssertEqual(ctrl.taskLabel, "Confirm: Save file")
        XCTAssertTrue(ctrl.handleConfirmTabKey())
        let res1 = await c1.value
        let res2 = await c2.value
        XCTAssertEqual(res1, .cancelled)
        XCTAssertEqual(res2, .approved)
        XCTAssertEqual(ctrl.taskLabel, "Editing report", "stopping a helper mid-confirm must not poison queued confirm's saved taskLabel")

        // 2. clearDrawings by display prunes stale aliases so a later explicitly named drawing keeps named- persistence.
        ctrl.cachedDisplays = [ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(x: 0, y: 0, width: 1440, height: 900), scale: 2, isMain: true)]
        let circle = ActivePreviewCommand(
            commandID: "cmd-unnamed", kind: .circle, sourceObservation: obs,
            payload: CommandPayload(points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.4, y: 0.4)], inkKind: .circle)
        )
        ctrl.renderPreviewOnOverlay(circle, isFinalized: true)
        XCTAssertEqual(ctrl.drawingsSummary()?.contains("d1"), true)
        _ = ctrl.clearDrawings(CommandPayload(targetDisplayID: 1))
        var namedPayload = CommandPayload(points: [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.5, y: 0.5)], inkKind: .circle)
        namedPayload.drawingID = "d1"
        let namedAgain = ActivePreviewCommand(commandID: "cmd-named", kind: .circle, sourceObservation: obs, payload: namedPayload)
        ctrl.renderPreviewOnOverlay(namedAgain, isFinalized: true)
        XCTAssertTrue(ctrl.overlayEngine.annotationSummaries().contains { $0.id == "named-d1" },
                      "pruned alias must not shadow a later explicitly named d1 with a transient command ID")
        await adapter.disconnect()
    }

    func testAppRoleClassificationIdentifiesCustomBrowsersAndSkipsLinkRouters() {
        // Custom browser like Aside is classified as .browser even without an App Store category.
        XCTAssertEqual(
            AppLaunch.classifyAppRole(bundleID: "at.studio.AsideBrowser", name: "Aside", category: nil, urlSchemes: ["http", "https"]),
            .browser
        )
        // Developer tools that happen to register http/https stay .editor, not .browser.
        XCTAssertEqual(
            AppLaunch.classifyAppRole(bundleID: "com.t3tools.t3code", name: "T3 Code", category: "public.app-category.developer-tools", urlSchemes: ["http", "https"]),
            .editor
        )
        // URL-router helpers like OpenIn are ignored so they never mask the real browser.
        XCTAssertNil(
            AppLaunch.classifyAppRole(bundleID: "app.loshadki.OpenIn", name: "OpenIn", category: "public.app-category.utilities", urlSchemes: ["http", "https"])
        )
        XCTAssertEqual(AppLaunch.roleQuery(from: "my browser"), .browser)
        XCTAssertEqual(AppLaunch.roleQuery(from: "web browser"), .browser)
        XCTAssertEqual(AppLaunch.roleQuery(from: "terminal"), .terminal)
    }
}

extension GlassToolsAndWidgetsTests {
    func testWidgetHeightFitsRowsAndPickerSupportsNumericSelection() {
        let chart = WidgetBlock.chart(style: "horizontal", points: (1...3).map {
            WidgetChartPoint(x: String($0), y: Double($0))
        }, formula: nil, height: nil)
        XCTAssertLessThan(OverlayWidgetState.fittedSize(.init(width: 300, height: 400), blocks: [chart]).height, 180)
        let slider = WidgetBlock.slider(id: "n", label: "Units", min: 1, max: 10, step: 1, value: 1, format: nil)
        XCTAssertGreaterThan(OverlayWidgetState.fittedSize(.init(width: 300, height: 150), blocks: [chart, slider]).height, 200)
        let picker = WidgetBlock.decode(from: ["kind": "picker", "id": "route", "options": ["A", "B"], "value": 1])
        XCTAssertEqual(picker, .picker(id: "route", label: nil, options: ["A", "B"], value: "B"))
    }

    @MainActor
    func testWidgetStreamingUsesOneIdentityAndPreservesReadyCard() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let obs = ctrl.publishFreshFixtureObservation()
        func command(_ call: String, title: String) -> ActivePreviewCommand {
            var p = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])
            p.widgetBlocks = [.text(body: title, icon: nil)]
            p.drawingID = "comparison"
            p.widgetTitle = title
            return ActivePreviewCommand(commandID: call, kind: .showWidget,
                sourceObservation: obs, payload: p)
        }
        let original = command("one", title: "Prices")
        ctrl.previewWidgetBuilding(from: original)
        XCTAssertEqual(ctrl.activeWidgets.map(\.id), ["comparison"])
        let created = ctrl.activeWidgets.first?.createdAtSec
        ctrl.commitWidget(from: original)
        let next = command("two", title: "Times")
        ctrl.previewWidgetBuilding(from: next)
        XCTAssertEqual(ctrl.activeWidgets.map(\.title), ["Prices"])
        ctrl.commitWidget(from: next)
        XCTAssertEqual(ctrl.activeWidgets.map(\.title), ["Times"])
        XCTAssertEqual(ctrl.activeWidgets.first?.createdAtSec, created)
    }

    @MainActor
    func testWidgetIDArrivingAfterContentReplacesPreview() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let obs = ctrl.publishFreshFixtureObservation()
        func command(_ id: String?) -> ActivePreviewCommand {
            var p = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])
            p.widgetBlocks = [.text(body: "Price", icon: nil)]
            p.drawingID = id
            if id != nil { p.widgetTitle = "Breakdown" }
            return ActivePreviewCommand(commandID: "one", kind: .showWidget,
                sourceObservation: obs, payload: p)
        }
        ctrl.previewWidgetBuilding(from: command(nil))
        ctrl.previewWidgetBuilding(from: command("price"))
        XCTAssertEqual(ctrl.activeWidgets.count, 1)
        ctrl.commitWidget(from: command("price"))
        XCTAssertEqual(ctrl.activeWidgets.map(\.id), ["price"])
        XCTAssertEqual(ctrl.activeWidgets.first?.phase, .ready)
    }

    @MainActor
    func testHandleServerErrorClearsBuildingWidgets() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let obs = ctrl.publishFreshFixtureObservation()
        var p = CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)])
        p.widgetBlocks = [.text(body: "Loading…", icon: nil)]
        p.drawingID = "stuck-card"
        p.widgetTitle = "Summary"
        let cmd = ActivePreviewCommand(
            commandID: "w_err", kind: .showWidget,
            sourceObservation: obs, payload: p
        )
        ctrl.previewWidgetBuilding(from: cmd)
        XCTAssertEqual(ctrl.activeWidgets.filter { $0.phase == .building }.count, 1)

        ctrl.handleServerError(code: "server_error", message: "boom")
        XCTAssertTrue(ctrl.activeWidgets.filter { $0.phase == .building }.isEmpty, "errored stream must not leave a stuck building widget")
    }

    @MainActor
    func testPartialExtractorIgnoresNestedKeysDecodesUnicodeAndUpdatesWidgetAnchor() {
        let partial = #"{"title":"Q4 \u2014 Rocket \uD83D\uDE80","blocks":[{"kind":"chart","points":[{"x":10,"y":20}]}],"x":0.75,"y":0.25}"#
        XCTAssertEqual(PartialToolArgumentExtractor.extractPartialString(named: "title", from: partial)?.value, "Q4 — Rocket 🚀")
        XCTAssertEqual(PartialToolArgumentExtractor.extractNumber(named: "x", from: partial), 0.75)
        XCTAssertEqual(PartialToolArgumentExtractor.extractNumber(named: "y", from: partial), 0.25)
        // Truncated \u escape stops cleanly without emitting raw "u"
        let truncated = #"{"title":"Caf\u00"#
        XCTAssertEqual(PartialToolArgumentExtractor.extractPartialString(named: "title", from: truncated)?.value, "Caf")
        XCTAssertEqual(PartialToolArgumentExtractor.extractPartialString(named: "title", from: truncated)?.isComplete, false)

        // Widget previewed before x/y stream arrives moves to its real anchor on commit
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let obs = ctrl.publishFreshFixtureObservation()
        var previewPayload = CommandPayload()
        previewPayload.drawingID = "w-anchor"
        previewPayload.widgetTitle = "Stats"
        previewPayload.widgetBlocks = [.text(body: "Loading", icon: nil)]
        ctrl.previewWidgetBuilding(from: ActivePreviewCommand(commandID: "c1", kind: .showWidget, sourceObservation: obs, payload: previewPayload))
        let midAnchor = ctrl.activeWidgets.first?.anchorCG

        var finalPayload = previewPayload
        finalPayload.points = [CGPoint(x: 0.8, y: 0.2)]
        ctrl.commitWidget(from: ActivePreviewCommand(commandID: "c1", kind: .showWidget, sourceObservation: obs, payload: finalPayload))
        let finalAnchor = ctrl.activeWidgets.first?.anchorCG
        XCTAssertNotEqual(finalAnchor, midAnchor)
        XCTAssertEqual(finalAnchor?.x ?? 0, obs.windowBoundsCG.minX + 0.8 * obs.windowBoundsCG.width, accuracy: 2.0)

        // Confirm schema units match coordinate mode (pixels for scripted, normalized otherwise)
        func confirmWidthDesc(scripted: Bool) -> String? {
            let schema = TerraToolCatalog.toolSchemas(includeHelpers: false, scripted: scripted)
                .first { ($0["name"] as? String) == "confirm" }
            let props = (schema?["parameters"] as? [String: Any])?["properties"] as? [String: Any]
            return (props?["width"] as? [String: Any])?["description"] as? String
        }
        XCTAssertTrue(confirmWidthDesc(scripted: true)?.contains("pixels") == true)
        XCTAssertTrue(confirmWidthDesc(scripted: false)?.contains("0..1") == true)
    }
}

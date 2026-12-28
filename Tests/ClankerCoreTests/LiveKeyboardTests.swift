import Carbon.HIToolbox
import XCTest
@testable import ClankerCore

/// Where keys go: the window last clicked, the dialog in front of it, or a panel a shortcut opened. Never the person’s own window.
@MainActor
final class LiveKeyboardTests: LiveTestCase {
    func testTypingGoesToTheLastClickedWindowAndOnlySystemChordsTakeTheForeground() async throws {
        let d = driver([Self.notes, Self.mail, Self.search])
        try await live(d)
        let focus = TestBox<UInt32?>(102) // the user is working in Mail
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemWindowAt = { p in [Self.notes, Self.mail, Self.search].first { $0.rect.contains(p) }?.info }

        await start("Write a note")

        // No click yet: typing is refused rather than landing in the user's app.
        let refused = try await call("t_first", "type", ["text": "hello"])
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.refusalCode, "no_focused_window")
        XCTAssertTrue(acts.isEmpty)

        try await call("c_notes", "click", at(400, 350))
        try await call("t_notes", "type", ["text": "hello"])
        try await call("k_save", "key", ["keys": "cmd+s"])
        var a = acts
        XCTAssertEqual(a.map(\.lease), ["lease-10", "lease-10", "lease-10"], "keys follow the click, not the user's focus")
        XCTAssertEqual(a.map(\.action), ["click", "type_text", "press_key"])

        // A system chord goes to the real focus under the foreground lock; keys then follow focus.
        try await call("k_search", "key", ["keys": "cmd+space"])
        XCTAssertEqual(acts.last?.lease, "lease-20")
        focus.set(103) // the search panel now has focus
        try await call("t_search", "type", ["text": "Calendar"])
        try await call("k_return", "key", ["keys": "return"])
        XCTAssertEqual(acts.suffix(2).map(\.lease), ["lease-30", "lease-30"])

        // The next click makes that window the work window again, whatever has focus.
        try await call("c_mail", "click", at(1100, 350))
        try await call("t_mail", "type", ["text": "Hi"])
        XCTAssertEqual(acts.suffix(2).map(\.lease), ["lease-20", "lease-20"])

        // Only the one system chord ran in the foreground, wrapped in foreground / end_foreground.
        a = acts
        XCTAssertEqual(a.filter { $0.mode == "foreground" }.map(\.chord), ["cmd+space"])
        XCTAssertEqual(a.filter { $0.mode == "background" }.map(\.action), ["click", "type_text", "press_key", "type_text", "press_key", "click", "type_text"])
        let m = methods
        XCTAssertEqual(m.filter { $0 == "foreground" }.count, 1)
        XCTAssertEqual(m.filter { $0 == "end_foreground" }.count, 1)
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(m[fgIndex + 1], "act", "the lock is taken right before the chord")
        let fg = try XCTUnwrap(d.sentRequests[fgIndex]["params"] as? [String: Any])
        XCTAssertNil(fg["window_id"], "keys never demand a window take focus")
        assertCleanLabels()
    }

    func testSpotlightSystemOverlayReceivesTypingWithZeroLeakToUnderlyingWindow() async throws {
        try await live(driver([Self.notes, Self.mail]))
        let focus = TestBox<UInt32?>(102)
        ctrl.frontAppPID = { 102 }
        ctrl.systemFocusedPID = { focus.get() }

        var overlayCalls: [(pid: UInt32, kind: CommandKind, text: String?, chord: String?)] = []
        ctrl.deliverOverlayKey = { proposal, pid in
            overlayCalls.append((pid, proposal.kind, proposal.payload.text, proposal.payload.hotkeyChord))
            return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                         method: proposal.kind.rawValue, elapsedMS: 1,
                                         typedTextCommitted: proposal.payload.text)
        }

        await start("Open Spotlight and search Safari")
        try await call("k_spot", "key", ["keys": "cmd+space"])
        let driverActsAfterCmdSpace = acts.count
        XCTAssertEqual(driverActsAfterCmdSpace, 1)

        // Spotlight/Siri takes keyboard focus at layer > 0 (absent from layer-0 driver windows).
        focus.set(769)
        let rType = try await call("t_spot", "type", ["text": "Safari"])
        XCTAssertTrue(rType.ok)
        let rReturn = try await call("k_ret", "key", ["keys": "return"])
        XCTAssertTrue(rReturn.ok)

        XCTAssertEqual(acts.count, driverActsAfterCmdSpace, "zero characters or keys may leak to underlying layer-0 windows")
        XCTAssertEqual(overlayCalls.count, 2)
        XCTAssertEqual(overlayCalls[0].pid, 769)
        XCTAssertEqual(overlayCalls[0].text, "Safari")
        XCTAssertEqual(overlayCalls[1].pid, 769)
        XCTAssertEqual(overlayCalls[1].chord, "return")

        // In one script: Return opens the app, and what was meant for it waits until it can be seen.
        overlayCalls = []
        await script("s_open", "type Notes\nkey down\nkey return\ntype hello")
        XCTAssertEqual(overlayCalls.map { $0.text ?? $0.chord }, ["Notes", "down", "return"])
        XCTAssertTrue(outputItem("s_open")?.text.contains("skipped") == true)
        XCTAssertEqual(acts.count, driverActsAfterCmdSpace)
        assertCleanLabels()
    }

    /// lock, and keys keep going to the work window afterwards.
    func testCmdTabIsAnOrdinaryAppShortcut() async throws {
        XCTAssertFalse(LiveCompanionController.isSystemChord("cmd+tab"))
        XCTAssertFalse(LiveCompanionController.isSystemChord("cmd+shift+tab"))
        XCTAssertTrue(LiveCompanionController.isSystemChord("command + space"))
        try await live(driver([Self.notes, Self.mail]))
        let focus = TestBox<UInt32?>(102)
        ctrl.systemFocusedPID = { focus.get() }
        await start("Switch apps")

        // With no work window yet, it is refused like any other key.
        let early = try await call("k_tab_early", "key", ["keys": "cmd+tab"])
        XCTAssertEqual(early.refusalCode, "no_focused_window")
        XCTAssertTrue(acts.isEmpty)

        try await call("c_notes", "click", at(400, 350))
        try await call("k_tab", "key", ["keys": "cmd+tab"])
        focus.set(101)
        try await call("t_after", "type", ["text": "x"])
        XCTAssertEqual(acts.map(\.lease), ["lease-10", "lease-10", "lease-10"])
        XCTAssertEqual(acts[1].chord, "cmd+tab")
        XCTAssertTrue(acts.allSatisfy { $0.mode == "background" })
        XCTAssertFalse(methods.contains("foreground"))
        assertCleanLabels()
    }

    /// After cmd+space, typing waits until focus actually moved; otherwise it would land in the user's app.
    func testTypingAfterAShortcutThatDidNotMoveFocusIsRefused() async throws {
        try await live(driver([Self.notes, Self.mail, Self.search]))
        let focus = TestBox<UInt32?>(102)
        ctrl.systemFocusedPID = { focus.get() }
        await start("Open Calendar")

        try await call("c_notes", "click", at(400, 350))
        try await call("k_search", "key", ["keys": "cmd+space"])
        let n = acts.count
        for (id, name, args) in [("t_stuck", "type", ["text": "Calendar"]), ("k_stuck", "key", ["keys": "return"])] {
            let r = try await call(id, name, args)
            XCTAssertFalse(r.ok, id)
            XCTAssertEqual(r.refusalCode, "focus_unchanged", id)
            XCTAssertTrue(outputItem(id)?.text.contains("focus_unchanged") ?? false, "Terra is told why")
        }
        XCTAssertEqual(acts.count, n, "nothing is typed into the user's app")

        focus.set(103) // the search panel opened
        let moved = try await call("t_moved", "type", ["text": "Calendar"])
        XCTAssertTrue(moved.ok)
        XCTAssertEqual(acts.last?.lease, "lease-30")
        assertCleanLabels()
    }

    /// cmd+s opens a Save dialog in front of the work window: the next typing goes into the dialog.
    func testKeysGoToTheDialogTheWorkAppOpened() async throws {
        let save = Win(id: 11, pid: 101, title: "Save", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        let hidden = TestBox<Set<Int>>([11])
        try await live(driver([save, Self.notes], offSpace: hidden), on: [Self.notes])
        await start("Save the note as Plan")

        try await call("c_notes", "click", at(650, 550))
        try await call("k_save", "key", ["keys": "cmd+s"])
        XCTAssertEqual(acts.last?.lease, "lease-10")
        hidden.set([]) // the dialog appears
        try await call("t_name", "type", ["text": "Plan"])
        XCTAssertEqual(acts.last?.lease, "lease-11")
    }

    /// Full screen: tabs and toolbar are nameless windows over the page's top edge.
    func testAFullScreenToolbarBelongsToItsPage() async throws {
        let page = Win(id: 60, pid: 101, title: "Page", rect: CGRect(x: 0, y: 127, width: 1728, height: 990))
        let bar = Win(id: 61, pid: 101, title: "", rect: CGRect(x: 0, y: 39, width: 1728, height: 124))
        let tabs = Win(id: 62, pid: 101, title: "", rect: CGRect(x: 0, y: 39, width: 1728, height: 41))
        try await live(driver([tabs, bar, page]))
        ctrl.systemWindowAt = { p in [tabs, bar, page].first { $0.rect.contains(p) }?.info }
        await start("Search")
        try await call("toolbar", "click", at(400, 60))
        try await call("typed", "type", ["text": "hi"])
        try await call("field", "click", at(400, 150))
        XCTAssertEqual(acts.map(\.lease), ["lease-62", "lease-60", "lease-60"], "the button is in the bar; the words and what shows under it are the page's")
        XCTAssertEqual(acts.map(\.mode), ["foreground", "background", "background"], "a bar only takes real clicks")
    }

    /// TextEdit in full screen: its toolbar starts level with the document. Words still go to the document.
    func testWordsPassAToolbarLevelWithItsDocument() async throws {
        let document = Win(id: 60, pid: 101, title: "Untitled", rect: CGRect(x: 0, y: 0, width: 1728, height: 1117))
        let bar = Win(id: 61, pid: 101, title: "", rect: CGRect(x: 0, y: 0, width: 1728, height: 68))
        try await live(driver([bar, document]))
        ctrl.systemWindowAt = { p in [bar, document].first { $0.rect.contains(p) }?.info }
        await start("Write")
        try await call("aim", "click", at(400, 500))
        try await call("typed", "type", ["text": "hi"])
        XCTAssertEqual(acts.map(\.lease), ["lease-60", "lease-60"])
    }

    func testAfterAnsweringAQuestionKeysGoBackToTheDocumentClickedBefore() async throws {
        let question = Win(id: 11, pid: 101, title: "", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        for (clicksDocument, reached) in [(true, ["lease-10", "lease-11", "lease-10"]), (false, ["lease-11"])] {
            let closed = TestBox<Set<Int>>([])
            let d = driver([question, Self.notes], closed: closed) { lease, _ in
                if lease == "lease-11" { closed.set([question.id]) }
                return nil
            }
            try await recovering(d)
            ctrl.systemWindowAt = { p in closed.get().isEmpty && question.rect.contains(p) ? question.info : Self.notes.info }
            await start("Save this document")
            if clicksDocument { try await call("doc", "click", at(650, 550)) }
            try await call("ok", "click", at(400, 300))
            let key = try await call("save", "key", ["keys": "cmd+s"])
            XCTAssertEqual(key.refusalCode, clicksDocument ? nil : "no_focused_window")
            XCTAssertEqual(acts.map(\.lease), reached)
        }
    }

    /// Siri's writing panel and an address bar's suggestions are listed in front of the window they belong to, with
    /// no name and nothing under the click or the keyboard.
    func testAHelperWindowInFrontDoesNotTakeTheClickOrTheTyping() async throws {
        let paper = Win(id: 10, pid: 101, title: "Letter", rect: CGRect(x: 200, y: 120, width: 900, height: 680))
        for name in ["", "Save"] {
            let front = Win(id: 11, pid: 101, title: name, rect: CGRect(x: 25, y: 122, width: 280, height: 168))
            let d = driver([front, paper], displays: TestBox([Self.display(1, Self.page, main: true)])) { lease, _ in
                lease == "lease-11" ? ["effect": "refused", "code": "covered_target", "covering_window_id": 10,
                                       "reason": "covered by another same-app window"] : nil
            }
            try await live(d)
            ctrl.displayScreenshotProvider = { _ in (Self.screen([]), 1440, 900, Self.page) }
            ctrl.systemWindowAt = { p in front.rect.contains(p) ? front.info : paper.info }
            await start("Write hello")
            await script("s1", "click 240 140\ntype hello")
            let landed = acts.filter { $0.lease == "lease-10" }.map(\.action)
            XCTAssertEqual(landed, name.isEmpty ? ["click", "type_text"] : [], "a dialog with a name keeps the click")
            if name.isEmpty { XCTAssertEqual(acts.filter { $0.lease == "lease-11" }.count, 1, "found out once") }
        }
    }

    func testBackgroundShortcutFollowsNewSheetAndWaitsOnRefusal() async throws {
        let sheet = Win(id: 11, pid: 101, title: "Save", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        let hidden = TestBox<Set<Int>>([sheet.id])
        let d = driver([sheet, Self.notes], offSpace: hidden) { lease, _ in
            lease == "lease-11" ? ["effect": "refused", "code": "background_unavailable", "reason": "attached sheet needs foreground keys"] : nil
        }
        try await recovering(d)
        ctrl.preferences.preferForegroundControl = false
        ctrl.movePointer = { _ in XCTFail("A background action moved the pointer") }
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemWindowAt = { _ in Self.notes.info }
        await start("Save this document")
        try await call("notes", "click", at(650, 550))
        try await call("show", "key", ["keys": "cmd+s"])
        hidden.set([])
        let key = try await call("choose", "key", ["keys": "return"])
        XCTAssertEqual(key.refusalCode, "background_unavailable")
        XCTAssertEqual(acts.map(\.lease), ["lease-10", "lease-10", "lease-11"])
        adapter.playReply("finished", [])
        await expect { ctrl.waitingForDialog }
        XCTAssertFalse(methods.contains("foreground"))
    }

    /// The app never came to the front, so the person's own window has the keyboard.
    func testNothingIsTypedAfterAnAppThatDidNotOpen() async throws {
        try await scripted()
        ctrl.pollPause = { _ in }
        ctrl.frontAppPID = { 101 }
        ctrl.systemFocusedPID = { 101 }
        ctrl.launchApp = { _ in 888 }
        adapter.playReply("r1", [("o", "open", ["app": "Notes"])])
        await expect(8) { outputItem("o") != nil }
        adapter.playReply("r2", [("t", "type", ["text": "hello"])])
        await expect(3) { outputItem("t") != nil }
        XCTAssertTrue(acts.isEmpty)
        XCTAssertTrue(outputItem("t")?.text.contains("no_focused_window") == true)
    }

    /// The folder box of a Save panel slides in. A path typed before it is there becomes part of the file's name.
    func testWhatIsTypedAfterOpeningAPanelWaitsForItsField() async throws {
        for opens in [true, false] {
            try await scripted()
            ctrl.panelWaitMS = 60
            ctrl.panelPollMS = 3
            let field = TestBox(Self.control("AXTextField", "Save As", value: "Untitled")), typedInto = TestBox<[String]>([])
            ctrl.keyboardTarget = Self.window.info
            ctrl.focusedField = { _ in field.get() }
            var openedAt: Date?
            adapter.playReply("r", [("s", "act", ["script": "key cmd+shift+g\ntype ~/Desktop"])])
            let began = Date()
            await expect(4) {
                if opens, openedAt == nil, acts.count == 1 {
                    openedAt = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.010) { field.set(Self.control("AXTextField", "Go to")) }
                }
                if acts.count == 2, typedInto.get().isEmpty { typedInto.set([field.get().name]) }
                return outputItem("s") != nil
            }
            XCTAssertEqual(acts.map(\.action), ["press_key", "type_text"])
            if opens { XCTAssertEqual(typedInto.get(), ["Go to"]) } else { XCTAssertLessThan(Date().timeIntervalSince(began), 3, "nothing opened: it goes on") }
        }
    }

    func testAKeyRunPlaysBackToBackWithOneScreenshot() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        await start("Play")
        try await call("c1", "click", at(400, 350))
        let shots = TestBox(0)
        let provider = ctrl.displayScreenshotProvider
        ctrl.displayScreenshotProvider = { id in shots.mutate { $0 += 1 }; return try await provider!(id) }

        XCTAssertEqual(ComputahProcessClient.keyRunGapNS, 40_000_000, "a steady, visible pace")
        XCTAssertEqual(ComputahProcessClient(transport: driver([])).keyRunGapNS, 40_000_000)
        ctrl.computahClient?.keyRunGapNS = 0
        let r = try await call("k1", "key", ["keys": "left, down,left,up"])
        XCTAssertTrue(r.ok, "\(r.refusalCode ?? "") \(r.message ?? "")")
        XCTAssertEqual(acts.suffix(4).map(\.chord), ["left", "down", "left", "up"])
        XCTAssertEqual(Set(acts.suffix(4).map(\.lease)), ["lease-10"])
        XCTAssertEqual(shots.get(), 1)
        XCTAssertEqual(outputItem("k1")?.image, true)

        let long = Array(repeating: "up", count: 40).joined(separator: ",")
        let before = acts.count
        _ = try await call("k2", "key", ["keys": long])
        XCTAssertEqual(acts.count - before, 30, "runs are capped")
        XCTAssertEqual(ComputahProcessClient.keyRun("cmd+,"), ["cmd+,"], "a chord with the comma key stays whole")
        XCTAssertEqual(ComputahProcessClient.keyRun("return"), ["return"])
    }

    func testTypeAtAPointWithSubmitClicksTypesAndPressesReturnInOneCall() async throws {
        try await live(driver([Self.notes, Self.mail]), on: [Self.notes, Self.mail])
        await start("Search mail for invoices")

        var args = at(1100, 350)
        args["text"] = "invoices"
        args["submit"] = true
        let r = try await call("t1", "type", args)
        XCTAssertTrue(r.ok)
        let a = acts
        XCTAssertEqual(a.map(\.action), ["click", "type_text", "press_key"])
        XCTAssertEqual(Set(a.map(\.lease)), ["lease-20"], "all on the window under the point, not the last clicked one")
        XCTAssertEqual(a.last?.chord, "return")
        XCTAssertEqual(outputItem("t1")?.image, true, "one result with one screenshot")

        // Without submit, nothing is pressed after typing; typing then follows that window.
        try await call("t2", "type", ["text": " 2024"])
        XCTAssertEqual(acts.suffix(1).map(\.action), ["type_text"])
        XCTAssertEqual(acts.last?.lease, "lease-20")
    }

    func testARestrictedSessionCannotUseAnOldLeaseOrKeyboardTarget() async throws {
        try await live(driver([Self.notes, Self.mail]), on: [Self.notes, Self.mail])
        await start("Write a note")
        try await call("select", "click", at(400, 350))
        ctrl.allowsInputToPID = { $0 == 102 }
        let blocked = try await call("write", "type", ["text": "Hello"])
        XCTAssertFalse(blocked.ok)
        try await call("other", "click", at(1100, 350))
        XCTAssertEqual(acts.map(\.lease), ["lease-10", "lease-20"])
    }

    func testFillDoesNotGuessBetweenOverlappingApps() async throws {
        let other = Win(id: 11, pid: 102, title: "Chat", rect: Self.page)
        for hit in [nil, other.info, Self.window.info] {
            try await scripted(driver: driver([Self.window, other], displays: TestBox([Self.display(1, Self.page, main: true)])))
            ctrl.systemWindowAt = { _ in hit }
            await script("s1", "fill 360 225 Hello")
            XCTAssertEqual(acts.map(\.lease), hit?.windowID == 10 ? ["lease-10", "lease-10"] : [])
        }
    }

    /// "4" typed into a number box that says 1 must not make it 14.
    func testFillingAFieldThatHoldsSomethingReplacesIt() async throws {
        for (role, value, replaces) in [("AXTextField", "old", true), ("AXIncrementor", "1", true), ("AXTextField", "", false), ("AXTextArea", "a page of text", false)] {
            try await scripted()
            ctrl.controlAt = { _, _ in Self.control(role, "People", CGRect(x: 300, y: 200, width: 200, height: 40), value: value) }
            await script("s1", "fill 360 225 4")
            XCTAssertEqual(acts.map(\.action), replaces ? ["click", "press_key", "type_text"] : ["click", "type_text"], "\(role) \(value)")
            XCTAssertEqual(acts.first { $0.action == "press_key" }?.chord, replaces ? "cmd+a" : nil)
        }
    }

    /// Return on a form whose field stayed empty would send it like that.
    func testNothingFollowsTextThatIsNotInTheField() async throws {
        for (effect, goesOn) in [("suspected_noop", false), ("unverifiable", true)] {
            try await scripted() { _, n in
                n == 2 ? ["effect": effect, "reason": "the field did not change"] : nil
            }
            await script("s1", "fill 360 225 Ada\nkey return")
            XCTAssertEqual(acts.map(\.action), ["click", "type_text"] + (goesOn ? ["press_key"] : []), effect)
            let out = try XCTUnwrap(outputItem("s1"))
            XCTAssertTrue(out.image)
            XCTAssertEqual(out.text.contains("the field did not change"), !goesOn, out.text)
            XCTAssertEqual(out.text.contains("skipped"), !goesOn, out.text)
        }
    }

    /// Half a message, then Return, is half a message sent.
    func testReturnIsNotPressedAfterTextThatOnlyPartlyLanded() async throws {
        try await scripted() { _, n in
            n == 2 ? ["effect": "partial", "delivered_count": 3, "reason": "cut short"] : nil
        }
        adapter.playReply("r", [("t", "type", ["x": 0.25, "y": 0.25, "text": "invoices", "submit": true])])
        await expect(4) { outputItem("t") != nil }
        XCTAssertEqual(acts.map(\.action), ["click", "type_text"])
        XCTAssertTrue(outputItem("t")?.text.contains("return was not pressed") == true)
    }

    /// The driver won't touch the clipboard from the background, so copying takes the front for that one key.
    func testCopyingTakesTheFrontForOneKey() async throws {
        let d = driver([Self.notes]) { _, n in
            n == 2 ? ["effect": "refused", "code": "blocked_key_chord", "reason": "clipboard key chord \"cmd+c\" is refused in background mode"]
                : n == 4 ? ["effect": "refused", "code": "blocked_key_chord", "reason": "system key chord is refused during automated control"] : nil
        }
        try await live(d)
        await start("Copy this")
        try await call("aim", "click", at(400, 350))
        let copied = try await call("copy", "key", ["keys": "cmd+c"])
        XCTAssertTrue(copied.ok)
        XCTAssertEqual(acts.map(\.mode), ["background", "background", "foreground"])
        let blocked = try await call("quit", "key", ["keys": "ctrl+cmd+q"])
        XCTAssertFalse(blocked.ok)
        XCTAssertEqual(acts.count, 4, "a key that is blocked everywhere is not tried in front")
    }

    /// In a chat box plain Return sends. A message of two paragraphs must not go out after the first.
    func testLineBreaksInAChatDoNotSendWhatIsTypedSoFar() async throws {
        try await scripted()
        let field = TestBox(Self.control("AXTextArea", "Message #general"))
        ctrl.focusedField = { _ in field.get() }
        for (n, (name, soft)) in [("Message #general", true), ("Document body", false)].enumerated() {
            field.set(Self.control("AXTextArea", name))
            await script("t\(n)", "click 360 225\ntype Hi all,\\nlunch at one")
            let typed = d.sentRequests.compactMap { ($0["params"] as? [String: Any])?["kind"] as? [String: Any] }.last { $0["action"] as? String == "type_text" }
            XCTAssertEqual(typed?["text"] as? String, "Hi all,\nlunch at one")
            XCTAssertEqual(typed?["soft_line_breaks"] as? Bool, soft, name)
        }
    }

    /// When a multi-step action (click+type+return or a key run) fails partway through with a retryable
    /// code like stale_snapshot or user_active, automatic retry must NEVER replay already-delivered input.
    /// First-step refusals (zero delivery) still retry normally.
    func testPartialDeliveryNeverReplaysAlreadyTypedTextOrPressedKeys() async throws {
        // 1. Focus click + type succeed, then Return fails with stale_snapshot: must NOT replay click or type.
        do {
            let d = driver([Self.notes]) { _, n in
                n == 3 ? ["effect": "refused", "code": "stale_snapshot", "reason": "snapshot superseded before return"] : nil
            }
            try await live(d)
            await start("Type hello and submit")
            let r = try await call("t_sub", "type", ["x": 0.25, "y": 0.25, "text": "hello", "submit": true])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.partialDelivery)
            XCTAssertEqual(r.typedTextCommitted, "hello")
            XCTAssertTrue(r.message?.contains("already typed") == true)
            XCTAssertEqual(acts.map(\.action), ["click", "type_text", "press_key"], "must never replay click or type_text")
        }

        // 2. Key run "left,down,right": left and down succeed, right fails with user_active: must NOT replay left/down.
        do {
            let d = driver([Self.notes]) { _, n in
                // act 1 = focus click, act 2 = left, act 3 = down, act 4 = right (refused)
                n == 4 ? ["effect": "refused", "code": "user_active", "reason": "user touched keyboard"] : nil
            }
            try await live(d)
            ctrl.computahClient?.keyRunGapNS = 0
            ctrl.userActiveMaxWaitSeconds = 0.05
            await start("Move cursor")
            _ = try await call("aim", "click", at(400, 350))
            let r = try await call("k_run", "key", ["keys": "left,down,right"])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.partialDelivery)
            XCTAssertTrue(r.message?.contains("Already pressed: left,down") == true)
            XCTAssertEqual(acts.map(\.action), ["click", "press_key", "press_key", "press_key"], "must never replay already-pressed keys")
        }

        // 3. First-step refusal (zero delivery) in a key run STILL retries once on a fresh snapshot and succeeds.
        do {
            let d = driver([Self.notes]) { _, n in
                // act 1 = focus click, act 2 = first key refused (stale_snapshot), retry -> act 3 = left, act 4 = down
                n == 2 ? ["effect": "refused", "code": "stale_snapshot", "reason": "stale before first key"] : nil
            }
            try await live(d)
            ctrl.computahClient?.keyRunGapNS = 0
            await start("Move left then down")
            _ = try await call("aim", "click", at(400, 350))
            let r = try await call("k_retry", "key", ["keys": "left,down"])
            XCTAssertTrue(r.ok)
            XCTAssertFalse(r.partialDelivery)
            XCTAssertEqual(acts.map(\.action), ["click", "press_key", "press_key", "press_key"])
        }

        // 4. Focus click + type succeed, then Return fails with covered_target: must NOT raise/replay in foreground.
        do {
            let d = driver([Self.notes]) { _, n in
                n == 3 ? ["effect": "refused", "code": "covered_target", "reason": "window covered before return"] : nil
            }
            try await live(d)
            await start("Type world and submit")
            let r = try await call("t_cov", "type", ["x": 0.25, "y": 0.25, "text": "world", "submit": true])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.partialDelivery)
            XCTAssertEqual(r.typedTextCommitted, "world")
            XCTAssertEqual(acts.map(\.action), ["click", "type_text", "press_key"], "must never replay click/type in foreground after covered_target")
        }

        // 5. Key run on a titleless window partially delivers then hits window_moved: must NOT throw StartOver() and replay on another window.
        do {
            let popup = Win(id: 11, pid: 101, title: "", rect: Self.notes.rect)
            let d = driver([popup, Self.notes]) { _, n in
                // act 1 = focus click, act 2 = left (ok), act 3 = down (window_moved)
                n == 3 ? ["effect": "refused", "code": "window_moved", "reason": "popup vanished mid-run"] : nil
            }
            try await live(d, on: [popup, Self.notes])
            ctrl.computahClient?.keyRunGapNS = 0
            await start("Move cursor")
            _ = try await call("aim_pop", "click", at(400, 350))
            let r = try await call("k_pop", "key", ["keys": "left,down"])
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.partialDelivery)
            XCTAssertEqual(acts.map(\.action), ["click", "press_key", "press_key"], "must never StartOver and replay already-pressed keys onto another window")
        }
    }

    // MARK: - Overlay Key Policy & Keyboard Layout

    func testTheWholeRunIsCheckedBeforeAnyOverlayDelivery() async {
        let observation = LiveCompanionController().publishFreshFixtureObservation()
        var delivered: [String] = []
        let recorder: (ValidatedActionProposal, UInt32) -> ComputahActionReceipt = { action, _ in
            delivered.append(action.payload.hotkeyChord ?? "")
            return ComputahActionReceipt(ok: true, commandID: action.commandID, toolCallID: action.toolCallID,
                                         method: "hotkey", elapsedMS: 0)
        }
        func deliver(_ run: String) async -> ComputahActionReceipt {
            let action = ValidatedActionProposal(commandID: "overlay", toolCallID: "keys", kind: .hotkey,
                sourceObservation: observation,
                payload: CommandPayload(hotkeyChord: run), targetPointCG: nil, approvedByReview: nil)
            return await SystemOverlayKeyboard.deliver(proposal: action, expectedPID: 41,
                                                       startNS: LiveClock.monotonicNanoseconds(), focusedPIDProvider: { 41 },
                                                       deliverOverride: recorder)
        }
        for run in ["cmd+tab", "ctrl+cmd+Q", "shift+command+q", "alt+shift+cmd+q",
                    "command+option+esc", "cmd+space", "control+opt+delete", "ctrl+alt+forwarddelete",
                    "cmd+shift+backspace", "shift+cmd+forwarddelete", "meta+opt+delete",
                    "down,option+shift+command+delete,return"] {
            let result = await deliver(run)
            XCTAssertEqual(result.refusalCode, "blocked_key_chord", run)
        }
        let invalid = await deliver("down,invalidkey")
        XCTAssertEqual(invalid.refusalCode, "invalid_action")
        let allowed = await deliver("cmd+a,backspace,down,return")
        XCTAssertTrue(allowed.ok)
        XCTAssertEqual(delivered, ["cmd+a,backspace,down,return"])
    }

    func testReviewCannotOverrideTheOverlayBlockList() async throws {
        let controller = LiveCompanionController()
        let observation = controller.publishFreshFixtureObservation()
        let session = controller.coordinator
        let outcome = session.ingest(CommandUpdate(sequenceID: 1, commandID: "force-quit",
            op: .ready, kind: .hotkey, sourceFrameID: observation.frameID,
            payload: CommandPayload(hotkeyChord: "cmd+opt+esc")), liveObservation: observation)
        guard case .reviewRequired = outcome else { return XCTFail("Expected a review before delivery") }
        let reviewed = try session.resolvePendingReview(decision: .approved).get()
        let result = await SystemOverlayKeyboard.deliver(proposal: reviewed, expectedPID: 41,
            startNS: LiveClock.monotonicNanoseconds(), focusedPIDProvider: { 41 },
            deliverOverride: { action, _ in
                XCTFail("A blocked shortcut reached the overlay")
                return ComputahActionReceipt(ok: true, commandID: action.commandID, toolCallID: action.toolCallID,
                                             method: "hotkey", elapsedMS: 0)
            })
        XCTAssertEqual(result.refusalCode, "blocked_key_chord")
    }

    private func keyboardLayout(_ id: String) throws -> KeyboardLayout {
        let match = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(id)"] as CFDictionary
        let found = TISCreateInputSourceList(match, true)?.takeRetainedValue() as? [TISInputSource] ?? []
        return try XCTUnwrap(KeyboardLayout(XCTUnwrap(found.first, "\(id) comes with macOS")), id)
    }

    /// The same shortcut is a different key on different keyboards. The numbers are positions, named by what a US keyboard has there.
    func testAShortcutPressesTheKeyThatTypesItsLetter() throws {
        for (id, letter, position) in [("US", "a", kVK_ANSI_A), ("US", ",", kVK_ANSI_Comma), ("French", "a", kVK_ANSI_Q), ("French", "q", kVK_ANSI_A),
                                       ("French", "z", kVK_ANSI_W), ("French", "w", kVK_ANSI_Z), ("German", "z", kVK_ANSI_Y),
                                       ("Dvorak", "c", kVK_ANSI_I), ("DVORAK-QWERTYCMD", "c", kVK_ANSI_C), ("Russian", "c", kVK_ANSI_C)] {
            XCTAssertEqual(try keyboardLayout(id).keyCode(typing: letter).map(Int.init), position, "\(letter) on \(id)")
        }
    }

    func testSystemOverlayKeyboardGuardsBlocklistFailClosedOverlayWindowAndCRLF() async throws {
        // Password managers, system auth agents, and unresolvable identities are blocked fail-closed.
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: "com.1password.1password", processName: "1Password", executablePath: nil))
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: "com.bitwarden.desktop", processName: nil, executablePath: nil))
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: "org.keepassxc.keepassxc", processName: nil, executablePath: nil))
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: nil, processName: nil, executablePath: "/usr/local/bin/pinentry-mac"))
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: nil, processName: "SecurityAgent", executablePath: nil))
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedIdentity(bundleID: nil, processName: nil, executablePath: nil), "missing identity must fail closed")
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedProcess(pid: UInt32.max), "overflowing PID must fail closed without trapping")
        XCTAssertTrue(SystemOverlayKeyboard.isBlockedProcess(pid: 999_999), "unresolvable PID must fail closed")
        XCTAssertFalse(SystemOverlayKeyboard.isBlockedIdentity(bundleID: "com.apple.Spotlight", processName: "Spotlight", executablePath: "/System/Library/CoreServices/Spotlight.app/Contents/MacOS/Spotlight"))
        XCTAssertEqual(SystemOverlayKeyboard.normalizeLineEndings("line1\r\nline2\nline3"), "line1\nline2\nline3")

        // A blocked layer-0 app omitted from listWindows() must NOT route to SystemOverlayKeyboard unless it owns a layer > 0 overlay.
        try await live(driver([Self.notes]))
        ctrl.frontAppPID = { 101 }
        ctrl.systemFocusedPID = { 777 }
        ctrl.hasOverlayWindowForPID = { _ in false }
        XCTAssertNil(ctrl.systemOverlayKeyboardPID(windows: [Self.notes.info], hasWorkWindow: false))
        ctrl.hasOverlayWindowForPID = { $0 == 777 }
        XCTAssertEqual(ctrl.systemOverlayKeyboardPID(windows: [Self.notes.info], hasWorkWindow: false), 777)
    }

    func testMidDispatchLeaseRevocationAndPartialReceiptsHonestAboutCommit() async throws {
        let revDriver = driver([Self.notes], effect: { _, n in
            switch n {
            case 1:
                return ["effect": "refused", "code": "lease_revoked", "reason": "revoked mid-dispatch", "non_replayable_id": "nr-42"]
            case 2:
                return ["effect": "partial", "delivered_count": 2, "reason": "stopped after 2 chars", "non_replayable_id": "nr-43"]
            default:
                return ["effect": "unverifiable", "delivery_uncertain": true, "reason": "interrupted after mouse-down", "non_replayable_id": "nr-44"]
            }
        })
        let client = ComputahProcessClient(transport: revDriver)
        defer { client.terminate() }

        let coord = LiveSessionCoordinator()
        let obs = Observation.fixture(epoch: coord.stateEpoch, windowID: 10, bounds: CGRect(x: 100, y: 100, width: 600, height: 500),
                                      primaryHeight: 1117, leaseID: "lease-10", snapshotID: "snap-10-1")
        let p1 = ValidatedActionProposal(commandID: "c1", toolCallID: "t1", kind: .text, sourceObservation: obs,
                                         payload: CommandPayload(text: "hello world"), targetPointCG: nil, approvedByReview: nil)
        let r1 = await client.execute(proposal: p1, liveObservation: obs, coordinator: coord)
        XCTAssertFalse(r1.ok)
        XCTAssertEqual(r1.refusalCode, "lease_revoked")
        XCTAssertTrue(r1.partialDelivery, "mid-dispatch lease_revoked carrying non_replayable_id must mark partialDelivery so it is never replayed")

        let p2 = ValidatedActionProposal(commandID: "c2", toolCallID: "t2", kind: .text, sourceObservation: obs,
                                         payload: CommandPayload(text: "hello world"), targetPointCG: nil, approvedByReview: nil)
        let r2 = await client.execute(proposal: p2, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(r2.ok)
        XCTAssertEqual(r2.effectKind, "partial")
        XCTAssertNil(r2.typedTextCommitted, "partial text delivery must not report the full text as committed")

        // An uncertain focus click (delivery_uncertain: true) must stop before cmd+a / type_text.
        var payload3 = CommandPayload(text: "should not type")
        payload3.replacesField = true
        let p3 = ValidatedActionProposal(commandID: "c3", toolCallID: "t3", kind: .text, sourceObservation: obs,
                                         payload: payload3,
                                         targetPointCG: CGPoint(x: 200, y: 200), approvedByReview: nil)
        let r3 = await client.execute(proposal: p3, liveObservation: obs, coordinator: coord)
        XCTAssertFalse(r3.ok)
        XCTAssertEqual(r3.refusalCode, "delivery_uncertain")
        XCTAssertTrue(r3.partialDelivery)
        let actCount = revDriver.sentRequests.filter { ($0["method"] as? String) == "act" }.count
        XCTAssertEqual(actCount, 3, "interrupted focus click must abort before cmd+a or type_text")
    }
}

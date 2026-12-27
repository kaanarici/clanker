import XCTest
@testable import ClankerCore

/// What needs the person’s yes, and what their yes is worth.
@MainActor
final class LiveApprovalTests: LiveTestCase {
    /// macOS asks the person for a permission: clicking Allow would let the agent grant itself anything.
    func testAPermissionPromptIsLeftToThePerson() async throws {
        try await live(driver([Self.notes]))
        let prompt = CGRect(x: 300, y: 300, width: 200, height: 200)
        ctrl.systemPrompts = { [prompt] }
        await start("Write a note")
        XCTAssertTrue(ctrl.coordinator.latestObservation?.desktopContext?.contains("Only they may answer") ?? false)
        let allow = try await call("allow", "click", at(400, 400))
        XCTAssertEqual(allow.refusalCode, "system_prompt")
        XCTAssertTrue(acts.isEmpty)
        let beside = try await call("beside", "click", at(150, 150))
        XCTAssertTrue(beside.ok, "the rest of the screen is still there to work with")
    }

    /// Tab said yes, and the driver takes no front so soon after a key. What was approved still happens, once.
    func testTheKeyThatSaysYesDoesNotStandInTheWay() async throws {
        for (busy, goes) in [(3, true), (1_000, false)] {
            let typing = TestBox(busy)
            try await scripted(driver: driver([Self.window], displays: TestBox([Self.display(1, Self.page, main: true)]), typing: typing) { _, n in
                n == 1 ? ["effect": "refused", "code": "background_unavailable", "reason": "only takes clicks in the foreground"] : nil
            })
            XCTAssertEqual(ctrl.computahClient?.foregroundRetryWindowMS, 1_200)
            ctrl.computahClient?.foregroundRetryWindowMS = 60
            ctrl.computahClient?.foregroundRetryPollMS = 5
            adapter.playReply("r", [("s", "click", ["x": 0.4, "y": 0.4, "review": "Replace the old plan"])])
            await expect(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            ctrl.approvePendingReview()
            await expect(5) { outputItem("s") != nil }
            XCTAssertEqual(acts.map(\.mode), goes ? ["background", "foreground"] : ["background"], "someone who goes on typing keeps the keyboard")
        }
    }

    /// Replace in the alert about a name that is taken wipes out a file. In a find bar it is an edit like any other.
    func testReplacingAFileAsksFirst() async throws {
        XCTAssertTrue(ControlUnderPoint.replacesFile(in: "AXSheet", beside: ["AXImage", "AXStaticText", "AXStaticText", "AXButton", "AXButton"]))
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXWindow", beside: ["AXTextField", "AXTextField", "AXButton", "AXButton", "AXButton"]), "find and replace")
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXGroup", beside: ["AXButton", "AXButton"]), "a find bar with its fields elsewhere")
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXSheet", beside: ["AXImage", "AXButton"]), "no way out beside it")
        for (overwrites, line) in [(true, "click 640 315"), (false, "click 640 315"), (true, "key space")] {
            try await scripted()
            var replace = Self.control("AXButton", "Replace", CGRect(x: 600, y: 300, width: 80, height: 30))
            replace.overwrites = overwrites
            let button = replace
            ctrl.keyboardTarget = Self.window.info
            ctrl.controlAt = { _, _ in button }
            ctrl.underKeys = { _ in ControlUnderPoint.UnderKeys(focused: button) }
            await script("s", line)
            XCTAssertEqual(acts.count, overwrites ? 0 : 1, line)
            XCTAssertEqual(outputItem("s")?.text.contains("needs_review"), overwrites, line)
        }
    }

    /// ⇧⌘D sends a mail. In a Save panel it is the Desktop.
    func testTheDesktopShortcutOfASavePanelIsNotTakenForSend() async throws {
        for inPanel in [true, false] {
            try await scripted()
            ctrl.keyboardTarget = Self.window.info
            ctrl.inFilePanel = { pid in inPanel && pid == 101 }
            adapter.playReply("r", [("s", "act", ["script": "key cmd+shift+d"])])
            await expect(4) { ctrl.pendingReview != nil || outputItem("s") != nil }
            XCTAssertEqual(ctrl.pendingReview == nil, inPanel)
            XCTAssertEqual(acts.map(\.chord), inPanel ? ["cmd+shift+d"] : [])
            // The next one is asked about on its own.
            if inPanel {
                adapter.playReply("r2", [("s2", "act", ["script": "key cmd+q"])])
                await expect(3, "quitting still asks") { ctrl.pendingReview != nil }
            }
        }
    }

    func testACardForTheSendShortcutSaysSoWhateverWentBefore() async throws {
        try await scripted()
        ctrl.keyboardTarget = Self.window.info
        adapter.playReply("r", [("a", "act", ["script": "click 360 225"]), ("k", "key", ["keys": "cmd+shift+d", "review": "The weekly report to Ann"])])
        await expect(4) { ctrl.pendingReview != nil }
        XCTAssertEqual(ctrl.pendingReview?.summary, "Send message or email (⇧⌘D)? The weekly report to Ann")
    }

    /// Every key arrives while the panel is as it was. One before may close it, with a mail behind it, or open it.
    func testTheDesktopShortcutIsJudgedWhenItGoes() async throws {
        for (script, before, after, sent) in [("key escape\nkey cmd+shift+d", true, false, ["escape"]), ("key escape,cmd+shift+d", true, false, ["escape"]),
                                              ("key cmd+s\nkey cmd+shift+d", false, true, ["cmd+s", "cmd+shift+d"])] {
            let open = TestBox(before)
            try await scripted() { _, n in if n == 1 { open.set(after) }; return nil }
            ctrl.pollPause = { _ in await Task.yield() }
            ctrl.keyboardTarget = Self.window.info
            ctrl.inFilePanel = { _ in open.get() }
            adapter.playReply("r", [("s", "act", ["script": script])])
            await expect(4) { outputItem("s") != nil || ctrl.pendingReview != nil }
            XCTAssertNil(ctrl.pendingReview, script)
            XCTAssertEqual(acts.map(\.chord), sent, script)
            XCTAssertEqual(outputItem("s")?.text.contains("needs_review"), !after, script)
            XCTAssertFalse(ctrl.coordinator.inFilePanel, "nothing is left over for a helper")
            await ctrl.stopLiveSession()
            XCTAssertEqual(ctrl.actionsAhead, 0)
        }
    }

    /// Return and Space press buttons too: the one Tab led to, or the one a dialog offers.
    func testAKeyThatWouldPressSendAsksFirst() async throws {
        try await scripted()
        func button(_ name: String) -> ControlUnderPoint { Self.control("AXButton", name) }
        let focused = TestBox<ControlUnderPoint?>(nil), byDefault = TestBox<ControlUnderPoint?>(nil)
        let rows = TestBox(false)
        ctrl.underKeys = { _ in ControlUnderPoint.UnderKeys(focused: focused.get(), byDefault: byDefault.get(), hasSelectedRows: rows.get()) }
        await script("s0", "click 360 225")
        let cases: [(String?, String?, String, [String])] = [("Send", nil, "tab,return", ["tab"]), ("Next", nil, "tab,tab,return", ["tab", "tab", "return"]), ("Delete", nil, "space", []),
                                               (nil, "Move to Trash", "return", []), (nil, "Delete", "space", ["space"]), ("Cancel", "Save", "return", ["return"])]
        for (n, (at, offered, keys, sent)) in cases.enumerated() {
            focused.set(at.map(button)); byDefault.set(offered.map(button))
            let before = acts.count
            await script("k\(n)", "key \(keys)")
            XCTAssertEqual(acts.dropFirst(before).map(\.chord), sent, "\(at ?? "-") \(offered ?? "-") \(keys)")
            XCTAssertEqual(outputItem("k\(n)")?.text.contains("needs_review"), sent.last != keys.split(separator: ",").last.map(String.init))
        }
        focused.set(nil); byDefault.set(nil)
        func says(_ id: String, _ script: String) async -> String {
            adapter.playReply("r-\(id)", [(id, "act", ["script": script])])
            _ = await waitUntil(3) { outputItem(id) != nil }
            return outputItem(id)?.text ?? ""
        }
        // The first Return of a run counts too, and what is said afterwards names only the keys that are left.
        ctrl.focusedField = { _ in Self.control("AXTextArea", "Message Ada", value: "Lunch?") }
        var before = acts.count
        let chat = await says("c1", "key return,tab,return")
        XCTAssertTrue(chat.contains("needs_review"), chat)
        XCTAssertEqual(acts.count, before)
        ctrl.focusedField = { _ in nil }
        focused.set(button("Send"))
        let half = await says("c2", "key tab,return")
        XCTAssertTrue(half.contains("Already pressed: tab. Left: return."), half)
        // Delete in a list of mails.
        focused.set(nil); rows.set(true)
        before = acts.count
        let mail = await says("c3", "key delete")
        XCTAssertTrue(mail.contains("needs_review"), mail)
        XCTAssertEqual(acts.count, before)
        let later = await says("c5", "key tab,fwd_delete")
        XCTAssertTrue(later.contains("needs_review") && later.contains("Already pressed: tab."), later)
        rows.set(false)
        XCTAssertEqual(LiveCompanionController.stepsToPress("delete,delete,delete,tab,space,tab,kpenter"), ["delete,delete,delete,tab", "space,tab", "kpenter"])
        before = acts.count
        // An address and Return in a dialog that offers Send.
        focused.set(nil); byDefault.set(button("Send"))
        ctrl.controlAt = { _, _ in Self.control("AXTextField", "Email", Self.page) }
        let form = await says("c4", "fill 360 225 ann@x.org\\n")
        XCTAssertTrue(form.contains("needs_review"), form)
        XCTAssertEqual(acts.count, before)
    }

    /// The model pressed Send without asking. The app's own name for the button is what stops it.
    func testAButtonThatSendsIsNotPressedWithoutAReviewEvenIfTheModelForgets() async throws {
        try await scripted()
        ctrl.controlAt = Self.controls([Self.control("AXButton", "Send", CGRect(x: 600, y: 300, width: 80, height: 30)),
                                        Self.control("AXRow", "Send me the notes", CGRect(x: 100, y: 500, width: 400, height: 40))])
        await script("s1", "click 640 315\nkey return")
        XCTAssertTrue(acts.isEmpty)
        XCTAssertTrue(outputItem("s1")?.text.contains("needs_review") == true)
        adapter.playReply("r2", [("s2", "act", ["script": "click 200 520"])])
        await expect(3, "a message that says send is only a message") { acts.count == 1 }
        _ = await waitUntil(3) { outputItem("s2") != nil }
        adapter.playReply("r3", [("s3", "click", ["x": 640.0 / 1440, "y": 315.0 / 900, "review": "Send the draft to Mira"])])
        let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(acts.count, 1)
        ctrl.approvePendingReview()
        await expect(3, "asked and approved, it goes") { acts.count == 2 }
    }

    /// A browser first repeats what was under the point before the page moved, here a heading, and only then looks.
    func testASendButtonIsNoticedWhenTheBrowserFirstRepeatsWhatWasThereBefore() async throws {
        try await scripted()
        let asked = TestBox(0), button = CGRect(x: 600, y: 300, width: 80, height: 30)
        ctrl.controlAt = { _, _ in
            // Once when the script is written, once when its turn comes.
            let early = asked.mutate { n -> Bool in n += 1; return n <= 2 }
            return early ? ControlUnderPoint(role: "AXHeading", name: "Your message", frame: button, isControl: false, answersLate: true)
                : Self.control("AXButton", "Send", button, answersLate: true)
        }
        await script("s1", "click 640 315")
        XCTAssertTrue(acts.isEmpty)
        XCTAssertTrue(outputItem("s1")?.text.contains("needs_review") == true)
    }

    /// An advert that moves while someone reads the card is not a different page. A different button, answer or page is.
    func testAnApprovedClickSurvivesAMovingAdvertAndNothingElse() async throws {
        let submit = CGRect(x: 600, y: 600, width: 90, height: 36), advert = CGRect(x: 1100, y: 100, width: 200, height: 260)
        enum Change: CaseIterable { case advert, renamed, moved, answer, page }
        for change in Change.allCases {
            let screen = TestBox(Self.screen([submit])), name = TestBox("Submit"), at = TestBox(submit)
            let form = { (answer: String) -> [[String: Any]] in
                [["element_id": 1, "element_token": "t", "role": "AXTextField", "label": "Name", "value": answer, "secure": false]]
            }
            let fields = TestBox(form("Deniz"))
            try await scripted(screen: screen, driver: driver([Self.window], displays: TestBox([Self.display(1, Self.page, main: true)]), fields: fields), task: "Send in the form")
            ctrl.controlAt = { _, p in ControlUnderPoint(role: "AXButton", name: name.get(), frame: at.get(), isControl: at.get().contains(p)) }
            adapter.playReply("r", [("s1", "click", ["x": 640.0 / 1440, "y": 618.0 / 900, "review": "Submit the form for Deniz"])])
            await expect(3) { ctrl.activeConfirm != nil }
            switch change {
            case .advert: screen.set(Self.screen([submit, advert]))
            case .renamed: name.set("Delete account"); screen.set(Self.screen([submit, advert]))
            case .moved: at.set(submit.offsetBy(dx: 8, dy: 0)); screen.set(Self.screen([submit, advert]))
            case .answer: fields.set(form("Somebody else")); screen.set(Self.screen([submit, advert]))
            case .page: screen.set(Self.screen([submit, CGRect(x: 0, y: 0, width: 1440, height: 500)]))
            }
            ctrl.approvePendingReview()
            await expect(4) { outputItem("s1") != nil }
            XCTAssertEqual(acts.count, change == .advert ? 1 : 0, "\(change)")
        }
    }

    func testSendOnAnotherDesktopIsNotPressedWithoutAReview() async throws {
        let away = TestBox<Set<Int>>([])
        let d = driver([Self.notes], offSpace: away,
                       elements: [10: [Self.element(2, "AXButton", "Send", CGRect(x: 150, y: 150, width: 80, height: 30)),
                                       Self.element(4, "AXButton", "Replace", CGRect(x: 300, y: 150, width: 80, height: 30)),
                                       Self.element(3, "AXTextArea", "Reply", CGRect(x: 150, y: 400, width: 300, height: 40), verbs: ["type"])]])
        try await live(d)
        ctrl.systemWindowAt = { p in away.get().isEmpty && Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await start("Write in Notes")
        try await call("c_notes", "click", at(400, 350))
        away.set([10])
        try await call("k_esc", "key", ["keys": "escape"])
        let n = acts.count
        let send = try await call("c_send", "click", at(190, 165, in: Self.notes.rect))
        XCTAssertEqual(send.refusalCode, "needs_review")
        let replace = try await call("c_replace", "click", at(340, 165, in: Self.notes.rect))
        XCTAssertEqual(replace.refusalCode, "needs_review", "it may be about a file")
        var reply = at(190, 415, in: Self.notes.rect)
        reply["text"] = "hello"; reply["submit"] = true
        let typed = try await call("c_reply", "type", reply)
        XCTAssertEqual(typed.refusalCode, "needs_review")
        XCTAssertEqual(acts.count, n)
    }

    /// The model forgets to ask. In a chat, Return is the Send button.
    func testReturnThatWouldSendAsksFirstAndAnyOtherReturnDoesNot() async throws {
        try await scripted()
        let field = TestBox(Self.control("AXTextArea", "Message #general", value: "Lunch?"))
        ctrl.focusedField = { _ in field.get() }
        await script("s0", "click 360 225")
        var pressed = 0
        for (n, (name, value, keys, asks)) in [("Message #general", "Lunch?", "return", true), ("Write a reply", "ok", "cmd+return", true), ("Mesaj yaz", "selam", "enter", true),
                                              ("Message #general", "", "return", false), ("Search messages", "Bob", "return", false), ("Message Body", "Dear Sam,", "return", false),
                                              ("Message Body", "Dear Sam,", "cmd+return", true), ("Subject", "Hi", "cmd+return", true), ("Subject", "Hi", "super+return", true), ("To recipients", "Ann", "enter", false),
                                              ("Address and search bar", "example.com", "enter", false), ("Message #general", "Lunch?", "shift+return", false)].enumerated() {
            field.set(Self.control("AXTextArea", name, value: value))
            await script("k\(n)", "key \(keys)")
            if !asks { pressed += 1 }
            XCTAssertEqual(acts.filter { $0.action == "press_key" }.count, pressed, "\(name) \(keys)")
            XCTAssertEqual(outputItem("k\(n)")?.text.contains("needs_review"), asks, name)
        }
    }

    func testSendButtonsAreKnownInOtherLanguages() {
        for name in ["Gönder", "Enviar mensaje", "Supprimer", "Jetzt kaufen", "发送", "削除", "보내기",
                     "Send", "Send now", "Delete…", "Move to Trash", "Buy", "Post", "Publish site",
                     "Place your order", "Discard", "Don’t Save", "Quit", "Close window"] {
            XCTAssertTrue(LiveSessionCoordinator.isConsequential(label: name), name)
        }
        for name in ["", "Kaydet", "Guardar", "Silver plan", "Öğeler", "下载", "Search", "Save", "Reply",
                     "Sender", "Posters ready", "Paypal", "Order by date", "Close",
                     "How to quit smoking", "How to send a parcel abroad in five steps"] {
            XCTAssertFalse(LiveSessionCoordinator.isConsequential(label: name), name)
        }
    }

    func testCoveredTargetRetargetRequiresReviewOnCoveringWindow() async throws {
        let base = Win(id: 10, pid: 101, title: "Drafts", rect: CGRect(x: 100, y: 100, width: 600, height: 500))
        let cover = Win(id: 11, pid: 202, title: "Confirm Dialog", rect: CGRect(x: 100, y: 100, width: 600, height: 500))
        let front = TestBox(base)
        let d = driver([base, cover], effect: { _, n in
            front.set(cover)
            guard n <= 2 else { return nil }
            return ["effect": "refused", "code": "covered_target", "reason": "covered", "covering_window_id": 11]
        })
        try await live(d)
        ctrl.systemWindowAt = { _ in front.get().info }
        ctrl.controlAt = { pid, pt in
            pid == 202
                ? Self.control("AXButton", "Delete", CGRect(x: pt.x - 20, y: pt.y - 10, width: 40, height: 20))
                : Self.control("AXButton", "Next", CGRect(x: pt.x - 20, y: pt.y - 10, width: 40, height: 20))
        }
        await start("Click Next")
        let receipt = try await call("c1", "click", at(300, 300))
        XCTAssertFalse(receipt.ok)
        XCTAssertEqual(receipt.refusalCode, "needs_review", "retargeting covered_target onto a covering window must re-check needsYes")
        XCTAssertFalse(acts.contains { $0.lease == "lease-11" }, "must not click Delete on covering window without review")
    }
}

import AppKit
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Where clicks land, which window takes them, and who is in front while they do.
@MainActor
final class LivePointerTests: LiveTestCase {
    func testClicksMapThroughTheLastLookedDisplayIncludingRotatedAndNegativeOrigins() async throws {
        let portrait = CGRect(x: -1080, y: -600, width: 1080, height: 1920) // rotated, left of and above main
        let above = CGRect(x: 0, y: -1440, width: 2560, height: 1440)
        let w1 = Win(id: 10, pid: 101, title: "Main doc", rect: CGRect(x: 100, y: 100, width: 800, height: 600))
        let w2 = Win(id: 20, pid: 102, title: "Portrait doc", rect: CGRect(x: -1000, y: -400, width: 900, height: 1500))
        let w3 = Win(id: 30, pid: 103, title: "Top doc", rect: CGRect(x: 200, y: -1300, width: 1200, height: 800))
        try await live(driver([w1, w2, w3], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, portrait), Self.display(3, above)])))
        ctrl.displayDescriptorsOverride = [
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(cgRect: Self.main), scale: 2, isMain: true), name: "Laptop"),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(cgRect: portrait), scale: 2, isMain: false), name: "Portrait", rotationDegrees: 90),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 3, bounds: ComputahRect(cgRect: above), scale: 2, isMain: false), name: "Top")
        ]
        // The user keeps working in the main display's app until a shortcut moves focus.
        let focus = TestBox<UInt32?>(101)
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemFrontWindow = { pid in [w1, w2, w3].first { UInt32($0.pid) == pid }?.info }
        func target() -> (Double, Double) { (acts.last?.x ?? .nan, acts.last?.y ?? .nan) }

        await start("Fill in the portrait doc")
        XCTAssertEqual(ctrl.shownDisplayID, 1)

        try await call("look_portrait", "look", ["display": 2])
        XCTAssertTrue(outputItem("look_portrait")?.text.contains("Display \"Portrait\" [id=2") == true)
        try await call("c_mid", "click", ["x": 0.5, "y": 0.5]) // (-540, 360)
        XCTAssertEqual(acts.last?.lease, "lease-20")
        XCTAssertEqual(target().0, 460, accuracy: 0.5)
        XCTAssertEqual(target().1, 760, accuracy: 0.5)
        // A background click doesn't move the user's focus, so Terra keeps seeing its work.
        XCTAssertEqual(ctrl.shownDisplayID, 2)

        try await call("c_upper", "click", ["x": 0.2, "y": 0.2]) // (-864, -216)
        XCTAssertEqual(acts.last?.lease, "lease-20")
        XCTAssertEqual(target().0, 136, accuracy: 0.5)
        XCTAssertEqual(target().1, 184, accuracy: 0.5)

        try await call("look_top", "look", ["display": 3])
        try await call("c_top", "click", ["x": 0.25, "y": 0.5]) // (640, -720)
        XCTAssertEqual(acts.last?.lease, "lease-30")
        XCTAssertEqual(target().0, 440, accuracy: 0.5)
        XCTAssertEqual(target().1, 580, accuracy: 0.5)
        try await call("t_top", "type", ["text": "Q4"])
        XCTAssertEqual(acts.last?.lease, "lease-30")
        XCTAssertEqual(ctrl.shownDisplayID, 3)
        XCTAssertFalse(acts.contains { $0.lease == "lease-10" }, "nothing lands in the user's app")

        // A system chord moves focus (here to the portrait doc), and the view follows it.
        let done = expectation(description: "chord")
        ctrl.onActionReceipt = { if $0.toolCallID == "k_search" { focus.set(102); done.fulfill() } }
        adapter.playReply("resp_k_search", [("k_search", "key", ["keys": "cmd+space"])])
        await fulfillment(of: [done], timeout: 3.0)
        let switched = await waitUntil(3) { ctrl.shownDisplayID == 2 }
        XCTAssertTrue(switched)
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        assertCleanLabels()
    }

    func testOpenBringsTheAppForwardAndTypingFollowsIt() async throws {
        let leftMail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: -1200, y: 100, width: 800, height: 600))
        let d = driver([Self.notes, leftMail], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, Self.left)]))
        try await live(d)
        ctrl.launchApp = { $0.lowercased() == "mail" ? 102 : nil }
        ctrl.systemFocusedPID = { 101 }
        await start("Open Mail and write hello")

        let opened = try await call("o_mail", "open", ["app": "Mail"])
        XCTAssertTrue(opened.ok)
        let m = methods
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(Array(m[fgIndex...].prefix(2)), ["foreground", "end_foreground"])
        XCTAssertEqual(((d.sentRequests[fgIndex]["params"] as? [String: Any])?["window_id"] as? NSNumber)?.uint64Value, 20)

        // Typing goes to the opened app's window, in the background, even though focus reads elsewhere.
        try await call("t_mail", "type", ["text": "hello"])
        XCTAssertEqual(acts.last?.lease, "lease-20")
        XCTAssertEqual(acts.last?.mode, "background")

        let missing = try await call("o_none", "open", ["app": "Nope"])
        XCTAssertFalse(missing.ok)
        assertCleanLabels()
    }

    /// The app's only window is on another desktop (the user swiped away from it): open still finds it and raises it.
    func testOpenFindsAWindowOnAnotherDesktop() async throws {
        let d = driver([Self.notes, Self.mail], offSpace: TestBox([20]))
        try await live(d)
        ctrl.launchApp = { $0.lowercased() == "mail" ? 102 : nil }
        await start("Go to Mail")

        let opened = try await call("o_mail", "open", ["app": "Mail"])
        XCTAssertTrue(opened.ok)
        let fg = try XCTUnwrap(d.sentRequests.first { ($0["method"] as? String) == "foreground" }?["params"] as? [String: Any])
        XCTAssertEqual((fg["window_id"] as? NSNumber)?.uint64Value, 20)
    }

    func testFocusClickTakesTheForegroundLockWithTheWindowIDAndTheViewFollows() async throws {
        let leftMail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: -1200, y: 100, width: 800, height: 600))
        let d = driver([Self.notes, leftMail], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, Self.left)]))
        try await live(d)
        let focus = TestBox<UInt32?>(101)
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemFrontWindow = { pid in [Self.notes, leftMail].first { UInt32($0.pid) == pid }?.info }
        await start("Switch to Mail")
        try await call("look_left", "look", ["display": 2])

        var args = at(-800, 400, in: Self.left)
        args["focus"] = true
        let done = expectation(description: "focus click")
        ctrl.onActionReceipt = { if $0.toolCallID == "c_focus" { focus.set(102); done.fulfill() } }
        adapter.playReply("resp_c_focus", [("c_focus", "click", args)])
        await fulfillment(of: [done], timeout: 3.0)
        let focusAnswered = await waitUntil(3) { answered(ws, "c_focus") }
        XCTAssertTrue(focusAnswered)

        let m = methods
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(Array(m[fgIndex...].prefix(3)), ["foreground", "act", "end_foreground"])
        let fg = try XCTUnwrap(d.sentRequests[fgIndex]["params"] as? [String: Any])
        XCTAssertEqual((fg["window_id"] as? NSNumber)?.uint64Value, 20)
        XCTAssertEqual(fg["lease_id"] as? String, "lease-20")
        XCTAssertEqual(acts.last?.mode, "foreground")
        XCTAssertEqual(ctrl.shownDisplayID, 2, "focus moved to Mail on the left display, and the view is there")

        // Without focus, a click stays in the background, takes no lock, and the view stays put.
        try await call("look_main", "look", ["display": 1])
        try await call("c_plain", "click", at(400, 350))
        XCTAssertEqual(acts.last?.mode, "background")
        XCTAssertEqual(acts.last?.lease, "lease-10")
        XCTAssertEqual(methods.filter { $0 == "foreground" }.count, 1)
        XCTAssertEqual(ctrl.shownDisplayID, 1)
        assertCleanLabels()
    }

    func testModalFallbackKeepsItsWindowAndReleasesFocusForEachInput() async throws {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 420, height: 280))
        let d = driver([sheet, Self.notes]) { _, n in
            n.isMultiple(of: 2) ? nil : ["effect": "refused", "code": "background_unavailable", "reason": "modal"]
        }
        try await live(d)
        ctrl.systemWindowAt = { _ in sheet.info }
        await start("Close the dialog")
        try await call("modal-click", "click", at(400, 350))
        try await call("modal-key", "key", ["keys": "escape"])
        XCTAssertEqual(acts.map(\.mode), ["background", "foreground", "background", "foreground"])
        XCTAssertEqual(Set(acts.map(\.lease)), ["lease-31"])
        XCTAssertEqual(methods.filter { $0.contains("foreground") },
                       ["foreground", "end_foreground", "foreground", "end_foreground"])
    }

    func testBackgroundControlDoesNotMovePointerOrRetryInForeground() async throws {
        let left = CGRect(x: -1440, y: -300, width: 1440, height: 900)
        let d = driver([Self.notes], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, left)])) { _, _ in
            ["effect": "refused", "code": "background_unavailable", "reason": "requires focus"]
        }
        try await live(d)
        ctrl.preferences.preferForegroundControl = false
        ctrl.currentPointer = { CGPoint(x: 500, y: 500) }
        ctrl.movePointer = { _ in XCTFail("Background control moved the pointer") }
        await start("Check the other desktop")
        let click = try await call("bg_click", "click", at(350, 350))
        XCTAssertFalse(click.ok)
        var field = at(350, 350)
        field["text"] = "hello"
        let typed = try await call("bg_type", "type", field)
        XCTAssertFalse(typed.ok)
        XCTAssertEqual(acts.map(\.mode), ["background", "background"], "the click into a field stays behind too")
        try await call("look_left", "look", ["display": 2])
        let space = try await call("bg_space", "key", ["keys": "ctrl+right"])
        XCTAssertEqual(space.refusalCode, "foreground_disabled")
        XCTAssertEqual(acts.count, 2)
        XCTAssertFalse(methods.contains("foreground"))
    }

    func testSpacesSwitchMovesThePointerToTheShownDisplayBeforePosting() async throws {
        let left = CGRect(x: -1440, y: -300, width: 1440, height: 900)
        try await live(driver([Self.notes], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, left)])))
        let pointer = TestBox(CGPoint(x: 500, y: 500))
        let warps = TestBox<[(point: CGPoint, actsBefore: Int)]>([])
        ctrl.currentPointer = { pointer.get() }
        ctrl.movePointer = { [unowned self] p in
            warps.mutate { $0.append((p, self.acts.count)) }
            pointer.set(p)
        }
        await start("Go to the next Space on the left screen")

        try await call("look_left", "look", ["display": 2])
        let before = acts.count
        try await call("k_space", "key", ["keys": "ctrl+right"])
        XCTAssertEqual(warps.get().count, 1)
        XCTAssertEqual(warps.get().first?.point, CGPoint(x: left.midX, y: left.midY))
        XCTAssertEqual(warps.get().first?.actsBefore, before, "the pointer moves before the chord is posted")
        XCTAssertEqual(acts.count, before + 1)
        XCTAssertEqual(acts.last?.mode, "foreground")

        // Already on the shown display: no move. Other chords never move it.
        try await call("k_space_back", "key", ["keys": "control+left"])
        try await call("k_search", "key", ["keys": "cmd+space"])
        XCTAssertEqual(warps.get().count, 1)

        try await call("look_main", "look", ["display": 1])
        try await call("k_space_main", "key", ["keys": "ctrl+left"])
        XCTAssertEqual(warps.get().count, 2)
        XCTAssertEqual(warps.get().last?.point, CGPoint(x: Self.main.midX, y: Self.main.midY))
        assertCleanLabels()
    }

    func testCoveredTargetRetriesOnceOnTheCoveringWindowAndTypingFollowsIt() async throws {
        let back = Win(id: 10, pid: 101, title: "Back", rect: CGRect(x: 100, y: 100, width: 800, height: 600))
        let front = Win(id: 20, pid: 102, title: "Front", rect: CGRect(x: 300, y: 200, width: 400, height: 300))
        let bothCovered = TestBox(false)
        let covered: @Sendable (Int) -> [String: Any] = { id in
            ["effect": "refused", "code": "covered_target", "covering_window_id": id,
             "reason": "covered by another window"]
        }
        let d = driver([back, front]) { lease, n in
            // The back window is covered for clicks only: typing there would succeed, which is the bug to catch.
            if lease == "lease-10", n == 1 || bothCovered.get() { return covered(20) }
            return bothCovered.get() ? covered(10) : nil
        }
        try await live(d)
        await start("Click the dialog")

        // Our window list says Back is on top; the driver names Front, so the click retries there.
        let r = try await call("c_dialog", "click", at(500, 350))
        XCTAssertTrue(r.ok)
        XCTAssertEqual(acts.map(\.lease), ["lease-10", "lease-20"])
        XCTAssertTrue(outputItem("c_dialog")?.text.contains("\"ok\":true") ?? false)

        // The window that took the click is where typing goes.
        try await call("t_dialog", "type", ["text": "yes"])
        XCTAssertEqual(acts.last?.lease, "lease-20")

        // Still covered after that: one last try brings the target's app forward for the click, then it stops.
        bothCovered.set(true)
        let n = acts.count
        let again = try await call("c_again", "click", at(500, 350))
        XCTAssertFalse(again.ok)
        XCTAssertEqual(again.refusalCode, "covered_target")
        XCTAssertEqual(acts.count, n + 3)
        XCTAssertEqual(acts.last?.mode, "foreground")
        assertCleanLabels()
    }

    func testUserActiveAndStaleSnapshotReobserveAndRetryOnce() async throws {
        let other = Win(id: 20, pid: 102, title: "Other", rect: CGRect(x: 800, y: 100, width: 600, height: 500))
        let queue = TestBox<[[String: Any]]>([])
        let d = driver([Self.notes, other]) { _, _ in
            queue.mutate { q -> [String: Any]? in q.isEmpty ? nil : q.removeFirst() }
        }
        try await live(d)
        await start("Click around")
        let point = at(400, 350)
        let observes = { self.methods.filter { $0 == "observe" }.count }
        func refusal(_ code: String) -> [String: Any] { ["effect": "refused", "code": code, "reason": "\(code) test"] }

        // The first action in a window: observe, refused, observe fresh once, retry once.
        queue.set([refusal("user_active")])
        var r = try await call("c_first", "click", point)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(observes(), 2)
        XCTAssertEqual(acts.count, 2)
        XCTAssertNotEqual(acts.first?.snapshot, acts.last?.snapshot)

        // Later actions reuse the snapshot; a refusal re-observes once and retries once.
        for code in ["user_active", "stale_snapshot"] {
            queue.set([refusal(code)])
            let (o, n) = (observes(), acts.count)
            r = try await call("c_\(code)", "click", point)
            XCTAssertTrue(r.ok, code)
            XCTAssertEqual(observes(), o + 1, "\(code) re-observes once")
            let tail = acts.suffix(2)
            XCTAssertEqual(acts.count, n + 2, code)
            XCTAssertNotEqual(tail.first?.snapshot, tail.last?.snapshot, "\(code) retries on the fresh snapshot")
        }

        // A first action in another window that is refused twice: reported after one retry.
        queue.set([refusal("stale_snapshot"), refusal("stale_snapshot")])
        let (o, n) = (observes(), acts.count)
        r = try await call("c_twice", "click", at(1100, 350))
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.refusalCode, "stale_snapshot")
        XCTAssertEqual(observes(), o + 2)
        XCTAssertEqual(acts.count, n + 2)
        XCTAssertEqual(Set(acts.suffix(2).map(\.lease)), ["lease-20"])
        assertCleanLabels()
    }

    func testUserActiveRefusalWaitsForQuietWindowBeforeRetrying() async throws {
        let idle = TestBox<Double>(0.05)
        let queue = TestBox<[[String: Any]]>([
            ["effect": "refused", "code": "user_active", "reason": "human interacted with target"]
        ])
        let actCount = TestBox(0)
        let polls = TestBox(0)
        let d = driver([Self.notes]) { _, _ in
            actCount.mutate { $0 += 1 }
            return queue.mutate { q -> [String: Any]? in q.isEmpty ? nil : q.removeFirst() }
        }
        try await live(d)
        ctrl.userIdleSeconds = { idle.get() }
        ctrl.pollPause = { _ in
            let tick = polls.mutate { $0 += 1; return $0 }
            if tick == 4 { idle.set(0.8) }
            await Task.yield()
        }
        await start("Click Notes")

        let r = try await call("c_quiet", "click", at(400, 350))
        XCTAssertTrue(r.ok)
        XCTAssertEqual(actCount.get(), 2, "must retry once after quiet window")
        XCTAssertEqual(polls.get(), 4, "must wait for user quiet instead of retrying immediately")

        // If the user keeps moving the mouse past the max backoff wait, back off without slamming a retry.
        ctrl.userActiveMaxWaitSeconds = 0.2
        idle.set(0.05)
        polls.set(0)
        ctrl.pollPause = { _ in
            polls.mutate { $0 += 1 }
            await Task.yield()
        }
        queue.set([["effect": "refused", "code": "user_active", "reason": "human still moving mouse"]])
        let beforeCount = actCount.get()
        let rBusy = try await call("c_busy", "click", at(400, 350))
        XCTAssertFalse(rBusy.ok)
        XCTAssertEqual(rBusy.refusalCode, "user_active")
        XCTAssertEqual(actCount.get(), beforeCount + 1, "must not retry while the user is still actively moving the mouse")
        XCTAssertEqual(polls.get(), 4, "must wait through full 200 ms budget (4 x 50 ms ticks) before giving up")
        assertCleanLabels()
    }

    func testUnverifiedInputCountsAsDoneAndIsNotRetried() async throws {
        let noop: [String: Any] = ["effect": "suspected_noop", "reason": "no visible change"]
        try await live(driver([Self.notes]) { _, _ in noop })
        await start("Type in Notes")
        let observes = { self.methods.filter { $0 == "observe" }.count }

        for (id, name, args) in [("c_noop", "click", at(400, 350)), ("t_noop", "type", ["text": "hello"] as [String: Any]),
                                 ("c_noop2", "click", at(400, 350))] {
            let (o, n) = (observes(), acts.count)
            let r = try await call(id, name, args)
            XCTAssertTrue(r.ok, id)
            XCTAssertEqual(r.effectKind, "suspected_noop")
            XCTAssertEqual(acts.count, n + 1, "\(id) is not retried")
            XCTAssertLessThanOrEqual(observes() - o, 1, "\(id) is not re-observed for a retry")
            XCTAssertTrue(outputItem(id)?.text.contains("\"ok\":true") ?? false, id)
        }
        XCTAssertEqual(acts.map(\.lease), ["lease-10", "lease-10", "lease-10"])
        assertCleanLabels()
    }

    /// Typing at a point clicks it first, whether the focus click is confirmed or unverified (`suspected_noop`).
    func testUnverifiedFocusClickStillTypes() async throws {
        for clickEffect in ["confirmed", "suspected_noop"] {
            let transport = MockComputahNDJSONTransport { req in
                let reqID = (req["request_id"] as? String) ?? "req"
                let action = (((req["params"] as? [String: Any])?["kind"] as? [String: Any])?["action"] as? String) ?? ""
                var result: [String: Any] = ["snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                                             "delivery_mode": "background", "effect": "confirmed", "evidence": [], "elapsed_ms": 1]
                if action == "click" {
                    result["effect"] = clickEffect
                    if clickEffect == "suspected_noop" { result["reason"] = "no focus change seen" }
                }
                return [["type": "result", "request_id": reqID, "ok": true, "result": result]]
            }
            let client = ComputahProcessClient(transport: transport)
            let coord = LiveSessionCoordinator()
            let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
            let obs = Observation.fixture(windowID: 77, title: "Web form", bounds: bounds, leaseID: "lease-1", snapshotID: "snap-1")
            coord.registerObservation(obs)
            let prop = ValidatedActionProposal(
                commandID: "c-type-\(clickEffect)", toolCallID: "t-type-\(clickEffect)", kind: .text, sourceObservation: obs,
                payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)], text: "hi"),
                targetPointCG: CGPoint(x: 500, y: 400), approvedByReview: nil
            )
            let receipt = await client.execute(proposal: prop, liveObservation: obs, coordinator: coord)
            XCTAssertTrue(receipt.ok, clickEffect)
            let actions = transport.sentRequests.compactMap { (($0["params"] as? [String: Any])?["kind"] as? [String: Any])?["action"] as? String }
            XCTAssertEqual(actions, ["click", "type_text"], "the text really is typed, so typedTextCommitted is honest (\(clickEffect))")
            XCTAssertEqual(receipt.typedTextCommitted, "hi", clickEffect)
            client.terminate()
        }
    }

    /// The user swipes to another desktop while the agent works in Notes. Terra then sees Notes' own
    /// screenshot, the desk map says where it is, clicks become element actions on Notes (never the app
    /// now at those coordinates), everything stays in the background, and pointer-only actions are refused.
    func testWorkWindowOnAnotherSpaceIsShownAndDrivenThroughItsElements() async throws {
        let notes = Self.notes
        let cover = Win(id: 20, pid: 102, title: "Mail", rect: notes.rect) // what the user sees there after the swipe
        let away = TestBox<Set<Int>>([])
        let elements = [10: [
            Self.element(1, "AXGroup", "Body", notes.rect),
            Self.element(2, "AXButton", "Reply", CGRect(x: 150, y: 150, width: 80, height: 30)),
            Self.element(3, "AXTextArea", "Note", CGRect(x: 150, y: 250, width: 400, height: 200), verbs: ["click", "type"]),
            Self.element(4, "AXScrollArea", "Scroller", CGRect(x: 120, y: 200, width: 560, height: 380), flags: ["scrollable"]),
        ]]
        let d = driver([notes, cover], offSpace: away, elements: elements,
                       effect: { _, n in n == 3 ? ["effect": "refused", "code": "background_unavailable", "reason": "needs focus"] : nil })
        try await live(d)
        let displayShots = TestBox(0)
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
        ctrl.displayScreenshotProvider = { _ in displayShots.mutate { $0 += 1 }; return (jpeg, 1440, 900, .zero) }
        ctrl.systemWindowAt = { p in (away.get().isEmpty ? notes : cover).rect.contains(p) ? (away.get().isEmpty ? notes : cover).info : nil }
        ctrl.systemFocusedPID = { 102 }
        await start("Reply in Notes")

        // On screen: an ordinary point click makes Notes the work window.
        try await call("c_notes", "click", at(400, 350))
        XCTAssertEqual(acts.last?.target?["kind"] as? String, "point")
        XCTAssertNil(ctrl.offSpaceWorkWindow)

        // The user swipes away. The next reply shows Notes itself, not the display.
        away.set([10])
        let shotsBefore = displayShots.get()
        try await call("k_save", "key", ["keys": "cmd+s"])
        XCTAssertEqual(acts.last?.lease, "lease-10", "keys keep going to the work window")
        let shown = try XCTUnwrap(ctrl.coordinator.latestObservation)
        XCTAssertTrue(shown.snapshotID.hasPrefix(LiveCompanionController.offSpacePrefix))
        XCTAssertEqual(shown.windowID, 10)
        XCTAssertEqual(shown.transform.targetBoundsCG, notes.rect)
        XCTAssertEqual(displayShots.get(), shotsBefore, "the display isn't captured while working off-Space")
        XCTAssertEqual(ctrl.offSpaceWorkWindow?.windowID, 10)
        XCTAssertTrue(shown.desktopContext?.contains("on another desktop") ?? false, shown.desktopContext ?? "")
        let shotObserve = d.sentRequests.last { ($0["method"] as? String) == "observe" }?["params"] as? [String: Any]
        XCTAssertEqual(shotObserve?["include_screenshot"] as? Bool, true)

        // A click on Reply presses that element in Notes, though Mail is at those coordinates now. The
        // driver asks for focus; off-Space the app never takes the foreground (that would switch desktops).
        let send = try await call("c_send", "click", at(190, 165, in: notes.rect))
        XCTAssertFalse(send.ok)
        XCTAssertEqual(send.refusalCode, "background_unavailable")
        let a = try XCTUnwrap(acts.last)
        XCTAssertEqual(a.lease, "lease-10")
        XCTAssertEqual(a.target?["kind"] as? String, "element")
        XCTAssertEqual(a.element, 2)
        XCTAssertFalse(methods.contains("foreground"))

        // A click on the text area picks the field, not the group around it; scrolling picks the scroller.
        try await call("c_field", "click", at(300, 300, in: notes.rect))
        XCTAssertEqual(acts.last?.element, 3)
        try await call("s_down", "scroll", at(300, 300, in: notes.rect, ["direction": "down"]))
        XCTAssertEqual(acts.last?.action, "scroll")
        XCTAssertEqual(acts.last?.element, 4)
        try await call("t_reply", "type", ["text": "Thanks"])
        XCTAssertEqual(acts.last?.lease, "lease-10")
        XCTAssertTrue(acts.allSatisfy { $0.mode == "background" })
        XCTAssertFalse(acts.contains { $0.lease == "lease-20" }, "nothing lands in the app on the user's desktop")

        // Pointer-only actions and empty spots are refused with a clear reason and send nothing.
        let n = acts.count
        let drag = try await call("d_x", "drag", at(200, 200, in: notes.rect, ["to_x": 0.9, "to_y": 0.9]))
        XCTAssertEqual(drag.refusalCode, "off_space")
        XCTAssertTrue(outputItem("d_x")?.text.contains("another desktop") ?? false)
        let empty = try await call("c_miss", "scroll", at(690, 590, in: notes.rect, ["direction": "down"]))
        XCTAssertEqual(empty.refusalCode, "off_space")
        XCTAssertEqual(acts.count, n)

        // look(display) shows the display again until the next click.
        try await call("look_main", "look", ["display": 1])
        XCTAssertFalse(ctrl.coordinator.latestObservation?.snapshotID.hasPrefix(LiveCompanionController.offSpacePrefix) ?? true)
        XCTAssertNil(ctrl.offSpaceWorkWindow)

        // Back on screen: clicks map through the display again.
        away.set([])
        try await call("c_back", "click", at(400, 350))
        XCTAssertEqual(acts.last?.target?["kind"] as? String, "point")

        // A drag that never says where to let go would be a click where it starts.
        let sent = acts.count, nowhere = try await call("d_nowhere", "drag", at(400, 350))
        XCTAssertEqual(nowhere.refusalCode, "no_end_point")
        XCTAssertEqual(acts.count, sent)
        assertCleanLabels()
    }

    func testAClickBesideEveryControlOfAWindowOnAnotherDesktopIsRefused() async throws {
        let away = TestBox<Set<Int>>([])
        try await live(driver([Self.notes], offSpace: away, elements: [10: [Self.element(2, "AXButton", "Reply", CGRect(x: 150, y: 150, width: 80, height: 30))]]))
        ctrl.systemWindowAt = { p in away.get().isEmpty && Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await start("Work in Notes")
        try await call("c_notes", "click", at(400, 350))
        away.set([10])
        try await call("k_esc", "key", ["keys": "escape"])
        let sent = acts.count, miss = try await call("c_miss", "click", at(600, 500, in: Self.notes.rect))
        XCTAssertEqual(miss.refusalCode, "off_space")
        XCTAssertEqual(acts.count, sent)
    }

    func testOffSpaceElementPrefersControlsThenTheSmallest() {
        func el(_ id: UInt32, _ role: String, _ r: CGRect, verbs: [String] = ["click"], flags: [String] = []) -> ComputahElementSummary {
            ComputahElementSummary(elementID: id, elementToken: "el-\(id)-t", role: role, label: "", bounds: ComputahRect(cgRect: r), flags: flags, verbs: verbs)
        }
        let all = [
            el(1, "AXGroup", CGRect(x: 0, y: 0, width: 100, height: 100)),
            el(2, "AXStaticText", CGRect(x: 10, y: 10, width: 20, height: 10)),
            el(3, "AXLink", CGRect(x: 5, y: 5, width: 60, height: 30)),
            el(4, "AXButton", CGRect(x: 0, y: 0, width: 90, height: 90), verbs: []),
            el(5, "AXScrollArea", CGRect(x: 0, y: 0, width: 100, height: 100), verbs: [], flags: ["scrollable"]),
        ]
        let at = CGPoint(x: 15, y: 15)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: at, kind: .click, in: all)?.elementID, 3)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: CGPoint(x: 95, y: 95), kind: .click, in: all)?.elementID, 1)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: at, kind: .scroll, in: all)?.elementID, 5)
        XCTAssertNil(LiveCompanionController.offSpaceElement(at: CGPoint(x: 500, y: 500), kind: .click, in: all))
        XCTAssertNil(LiveCompanionController.offSpaceElement(at: at, kind: .drag, in: all))
        XCTAssertEqual(LiveCompanionController.imageData(fromDataURL: "data:image/jpeg;base64,AAEC"), Data([0, 1, 2]))
        XCTAssertTrue(LiveCompanionController.offSpaceLine(app: "Notes", title: "Draft").contains("Notes — \"Draft\" on another desktop"))
    }

    /// A web page's list opens as a menu nothing can be clicked in from outside, so it is picked from by name.
    func testAWebDropdownIsPickedFromByNameAndOnlyOpenedWhenAskedTwice() async throws {
        try await scripted()
        ctrl.controlAt = { _, _ in Self.control("AXPopUpButton", "Plan", CGRect(x: 100, y: 100, width: 600, height: 500), value: "Choose…", answersLate: true) }
        let s1 = await script("s1", "click 360 225")
        XCTAssertTrue(s1.contains("choose X Y"))
        XCTAssertTrue(acts.isEmpty)
        await script("s2", "click 360 225")
        XCTAssertEqual(acts.map(\.action), ["click"])
    }

    func testADropdownOptionIsPickedByItsWordsWithoutOpeningTheList() async throws {
        try await scripted()
        ctrl.controlAt = { _, _ in Self.control("AXPopUpButton", "Country", Self.page) }
        await script("s1", "choose 640 315 New Zealand\nchoose 640 415 Large")
        let kinds = self.kinds
        XCTAssertEqual(kinds.map { $0["action"] as? String }, ["choose_option", "choose_option"], "no menu opened, so the script goes on")
        XCTAssertEqual(kinds.map { $0["value"] as? String }, ["New Zealand", "Large"])
        await script("s2", "choose 640 515 Delete account")
        XCTAssertEqual(acts.count, 2)
        XCTAssertTrue(outputItem("s2")?.text.contains("needs_review") == true, "the option does it, whatever the list is called")
        adapter.playReply("r3", [("s3", "click", ["x": 640.0 / 1440, "y": 515.0 / 900, "option": "Delete account", "review": "Delete the account"])])
        let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
        XCTAssertTrue(asked)
        ctrl.approvePendingReview()
        await expect(3, "asked and approved, it is picked") { acts.last?.action == "choose_option" && acts.count == 3 }
        ctrl.controlAt = { _, _ in Self.control("AXPopUpButton", "Send by", Self.page, answersLate: true) }
        let s3Done = await waitUntil(3) { outputItem("s3") != nil }
        XCTAssertTrue(s3Done)
        adapter.playReply("r4", [("s4", "act", ["script": "choose 640 515 Post"])])
        await expect(3, "a web form's list only fills in the form") { acts.count == 4 }
    }

    func testAClickJustBesideTheOnlyControlLandsOnIt() async throws {
        try await scripted()
        ctrl.controlAt = Self.controls([Self.control("AXButton", "CSV", CGRect(x: 600, y: 300, width: 80, height: 30))])
        adapter.playReply("r", [("s1", "act", ["script": "click 596 315"])])
        await expect(3) { !acts.isEmpty }
        XCTAssertEqual(acts.first?.x ?? 0, 604, accuracy: 0.6)
    }

    /// The app that opened covers what the picture showed.
    func testAClickPlannedBeforeAnAppOpenedDoesNotLandInIt() async throws {
        // It was in front already and moved, or it came to the front and is just as white at that point.
        for wasInFront in [true, false] {
            let button = CGRect(x: 600, y: 300, width: 80, height: 30), screen = TestBox(Self.screen([button])), front = TestBox<UInt32>(wasInFront ? 101 : 555)
            try await scripted(screen: screen)
            ctrl.frontAppPID = { front.get() }
            ctrl.systemFrontWindow = { _ in Self.window.info }
            ctrl.launchApp = { _ in
                front.set(101)
                if wasInFront { screen.set(Self.screen([CGRect(x: 100, y: 100, width: 900, height: 600)])) }
                return 101
            }
            await script("s", "open Shop\nclick 640 315")
            XCTAssertTrue(acts.isEmpty)
            XCTAssertTrue(outputItem("s")?.text.contains("screen_moved_on") == true, outputItem("s")?.text ?? "")
        }
    }

    /// The last task was in Shop. A new one from the same place goes on there; from another app it starts there.
    func testANewTaskFromAnotherAppLeavesTheLastOnesWindow() async throws {
        for moved in [false, true] {
            try await scripted()
            ctrl.frontAppPID = { 300 }
            ctrl.keyboardTarget = Self.window.info
            adapter.playReply("end", [])
            await expect(3) { !ctrl.isSessionRunning }
            if moved { ctrl.frontAppPID = { 555 } }
            ctrl.submitOrSteerPrompt("Open a new window")
            XCTAssertEqual(ctrl.keyboardTarget?.windowID, moved ? nil : 10)
        }
    }

    func testWindowPlacementMovesTheWindowItWorksIn() async throws {
        try await scripted()
        let moved = TestBox<[String]>([])
        ctrl.placeWindow = { window, place in moved.mutate { $0.append("\(window.title) \(place)") }; return true }
        await script("s1", "click 360 225\nwindow left")
        XCTAssertEqual(moved.get(), ["Shop left"])
        let area = CGRect(x: 0, y: 39, width: 1800, height: 1060)
        XCTAssertEqual(WindowPlacement.left.frame(in: area, size: .zero), CGRect(x: 0, y: 39, width: 900, height: 1060))
        XCTAssertEqual(WindowPlacement.bottom.frame(in: area, size: .zero), CGRect(x: 0, y: 569, width: 1800, height: 530))
    }

    /// Events the driver posts carry its marker; the input monitor never treats them as the user.
    func testDriverStampedClicksAndKeysAreNotTakeovers() throws {
        let marker: Int64 = 0x434D_5054_4148_5359
        let click = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        for event in [click, key] {
            XCTAssertFalse(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: event))))
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            XCTAssertTrue(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: event))))
        }
    }

    /// Right after the person moves the pointer, the agent waits a moment before acting again.
    func testActionsWaitOutTheQuietPeriodAfterThePersonsInput() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        ctrl.preferences.pointerQuietPeriodMS = 1_500
        let now = TestBox(LiveClock.monotonicNanoseconds())
        ctrl.coordinator.inputClock = { now.get() }
        await start("Click Notes")
        ctrl.triggerPhysicalTakeover(reason: .physicalPointerMoved)

        await start("Click Notes")
        let early = try await call("c_early", "click", at(400, 350))
        XCTAssertEqual(early.refusalCode, "quiet_period_active")
        XCTAssertTrue(acts.isEmpty)

        now.mutate { $0 += 1_400_000_000 }
        let still = try await call("c_still", "click", at(400, 350))
        XCTAssertEqual(still.refusalCode, "quiet_period_active")
        now.mutate { $0 += 200_000_000 }
        let later = try await call("c_later", "click", at(400, 350))
        XCTAssertTrue(later.ok, later.refusalCode ?? "")
        XCTAssertEqual(acts.count, 1)
    }

    func testRetryMustMatchTheCurrentPointerRecipient() {
        let c = LiveCompanionController()
        let frame = ComputahRect(x: 90, y: 30, width: 500, height: 450)
        let point = CGPoint(x: 120, y: 70)
        let back = ComputahWindowInfo(windowID: 1, pid: 45, title: "Draft", bounds: frame)
        let front = ComputahWindowInfo(windowID: 2, pid: 83, title: "Panel", bounds: frame)
        let overlay = ComputahWindowInfo(windowID: 3, pid: 99, title: "", bounds: frame, layer: 3)
        let windows = [back, front, overlay]
        XCTAssertNil(c.coveringPointerWindow(3, at: point, in: windows))
        c.systemWindowAt = { _ in back }
        XCTAssertNil(c.coveringPointerWindow(2, at: point, in: windows))
        XCTAssertNil(c.coveringPointerWindow(3, at: point, in: windows))
        c.systemWindowAt = { _ in front }
        XCTAssertNil(c.coveringPointerWindow(2, at: .zero, in: windows))
        XCTAssertEqual(c.coveringPointerWindow(2, at: point, in: windows), front)
        c.systemWindowAt = { _ in nil }
        XCTAssertNil(c.coveringPointerWindow(2, at: point, in: windows))
    }

    func testFloatingWindowNeedsUnambiguousUnderlyingRecipient() {
        let c = LiveCompanionController()
        let frame = ComputahRect(x: 90, y: 30, width: 500, height: 450)
        func document(_ id: UInt64, _ pid: UInt32) -> ComputahWindowInfo {
            ComputahWindowInfo(windowID: id, pid: pid, title: "Draft", bounds: frame)
        }
        let work = document(3, 45)
        let other = document(4, 88)
        let point = CGPoint(x: 120, y: 70)
        func resolve(_ windows: [ComputahWindowInfo], _ pid: UInt32 = 45, _ rect: CGRect? = frame.cgRect) -> UInt64? {
            c.documentUnderOverlay(at: point, in: windows, hit: .init(pid: pid, frame: rect))?.windowID
        }
        c.systemFocusedPID = { 90 }
        XCTAssertNil(resolve([work]))
        c.keyboardTarget = work
        XCTAssertEqual(resolve([work]), work.windowID)
        XCTAssertNil(resolve([work], 88))
        XCTAssertNil(resolve([work], 45, nil))
        XCTAssertNil(resolve([work], 45, frame.cgRect.offsetBy(dx: 1, dy: 0)))
        XCTAssertNil(resolve([other, work]))
        XCTAssertNil(resolve([work, document(8, 45)]))
        c.keyboardTarget = nil
        c.systemFocusedPID = { 45 }
        XCTAssertEqual(resolve([work, other]), work.windowID)
        // A dictation app keeps an invisible window over the screen, and the request was just typed into our pill.
        c.systemFocusedPID = { UInt32(ProcessInfo.processInfo.processIdentifier) }
        XCTAssertEqual(resolve([work]), work.windowID)
        XCTAssertNil(resolve([other, work]))
    }

    func testNearMissAimAndOversizedCenterClamp() {
        let area = CGRect(x: 0, y: 25, width: 1200, height: 700)
        XCTAssertEqual(WindowPlacement.center.frame(in: area, size: CGSize(width: 1600, height: 900)), area)
        func miss(_ point: CGPoint, _ buttons: [CGRect]) -> CGPoint? {
            ControlUnderPoint.aim(point) { p in
                buttons.first { $0.contains(p) }.map { ControlUnderPoint(role: "AXButton", name: "", frame: $0, isControl: true) }
                    ?? ControlUnderPoint(role: "AXGroup", name: "", frame: .zero, isControl: false)
            }.nudged
        }
        let box = CGRect(x: 100, y: 100, width: 40, height: 20)
        XCTAssertEqual(miss(CGPoint(x: 95, y: 110), [box]), CGPoint(x: 104, y: 110))
        XCTAssertNil(miss(CGPoint(x: 110, y: 110), [box]), "already on it")
        XCTAssertNil(miss(CGPoint(x: 90, y: 110), [box]), "too far to be sure")
        XCTAssertNil(miss(CGPoint(x: 145, y: 110), [box, box.offsetBy(dx: 50, dy: 0)]), "between two, it could be either")
        XCTAssertNil(ControlUnderPoint.aim(CGPoint(x: 95, y: 110)) { _ in nil }.nudged, "an app that says nothing")
    }

    func testWindowSelectionFloatingOrderPassiveOverlaysAndPracticeSurfaces() async throws {
        // Floating windows beat standard windows; minimized windows are skipped; passive accessory overlays are ignored.
        let c = LiveCompanionController(deltaIntervalMS: 0)
        let windows = [
            ComputahWindowInfo(windowID: 1, pid: 300, title: "Doc", bounds: ComputahRect(x: 0, y: 0, width: 800, height: 600), focused: true),
            ComputahWindowInfo(windowID: 2, pid: 301, title: "Behind", bounds: ComputahRect(x: 0, y: 0, width: 900, height: 700)),
            ComputahWindowInfo(windowID: 3, pid: 302, title: "Palette", bounds: ComputahRect(x: 100, y: 100, width: 200, height: 200), layer: 3),
            ComputahWindowInfo(windowID: 4, pid: 303, title: "Minimized", bounds: ComputahRect(x: 0, y: 0, width: 900, height: 700), minimized: true)
        ]
        XCTAssertEqual(c.topmostWindow(at: CGPoint(x: 150, y: 150), in: windows)?.windowID, 3)
        XCTAssertEqual(c.topmostWindow(at: CGPoint(x: 500, y: 500), in: windows)?.windowID, 1)
        XCTAssertEqual(c.topmostWindow(at: CGPoint(x: 850, y: 650), in: windows)?.windowID, 2)
        XCTAssertNil(c.topmostWindow(at: CGPoint(x: 2000, y: 2000), in: windows))
        XCTAssertEqual(c.focusedWindow(in: windows)?.windowID, 1)
        XCTAssertTrue(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "Aqua Voice", isRegularApp: false, isFocusedApp: false))
        XCTAssertFalse(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "Raycast", isRegularApp: false, isFocusedApp: true))
        XCTAssertFalse(LiveCompanionController.isPassiveOverlayWindow(layer: 3, ownerName: "ChatGPT", isRegularApp: true, isFocusedApp: false))
        XCTAssertTrue(LiveCompanionController.isPassiveOverlayWindow(layer: 0, ownerName: "Dock", isRegularApp: false, isFocusedApp: false))

        // Own composer/overlays stay hidden from the model; practice windows stay visible and clickable; 0.5× scale maps accurately.
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        let scaledDriver = FakeComputahRPC.scriptedDriver(
            displays: { [Self.display(1, Self.main, main: true)] },
            windows: { [
                FakeComputahRPC.window(id: 901, pid: me, title: "Composer", bounds: CGRect(x: 400, y: 20, width: 600, height: 80), layer: 3),
                FakeComputahRPC.window(id: 902, pid: me, title: "Practice", bounds: CGRect(x: 100, y: 100, width: 900, height: 600)),
                FakeComputahRPC.window(id: 903, pid: 444, title: "Notes", bounds: CGRect(x: 0, y: 0, width: 1700, height: 1000))
            ] },
            scale: 0.5
        )
        try await live(scaledDriver)
        ctrl.agentVisibleOwnWindowNumbers = { [902] }
        await start("Try the practice window")
        let deskText = sentTexts.joined(separator: "\n")
        XCTAssertTrue(deskText.contains("\"Practice\""), deskText)
        XCTAssertFalse(deskText.contains("Composer"), deskText)
        _ = try await call("on_composer", "click", at(700, 50))
        XCTAssertEqual(acts.last?.lease, "lease-903")
        _ = try await call("on_practice", "click", at(500, 400))
        XCTAssertEqual(acts.last?.lease, "lease-902")
        XCTAssertEqual(acts.last?.x ?? 0, 800, accuracy: 0.5)   // (500 - 100) / 0.5
        XCTAssertEqual(acts.last?.y ?? 0, 600, accuracy: 0.5)   // (400 - 100) / 0.5
        let out = try XCTUnwrap((ws.sentJSONObjects().last?["input"] as? [[String: Any]])?.first)
        XCTAssertTrue(((out["output"] as? [[String: Any]]) ?? []).contains { ($0["type"] as? String) == "input_image" })
        let methods = scaledDriver.sentRequests.compactMap { $0["method"] as? String }
        XCTAssertEqual(methods.filter { $0 == "foreground" }.count, methods.filter { $0 == "end_foreground" }.count)
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        let stopped = await waitUntil(2) { scaledDriver.sentRequests.contains { ($0["method"] as? String) == "stop" } }
        XCTAssertTrue(stopped)
    }
}

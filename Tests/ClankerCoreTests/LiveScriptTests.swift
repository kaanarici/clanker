import XCTest
@testable import ClankerCore

/// Several actions in one reply, and scripts: run as they are written, answered once, stopped where they no longer fit the screen.
@MainActor
final class LiveScriptTests: LiveTestCase {
    func testAReplyWithSeveralActionsRunsThemInOrderWithOneScreenshotAtTheEnd() async throws {
        try await live(driver([Self.notes]), on: [Self.notes])
        let shots = TestBox(0)
        let provider = ctrl.displayScreenshotProvider
        ctrl.displayScreenshotProvider = { id in shots.mutate { $0 += 1 }; return try await provider!(id) }
        await start("Search notes for milk")
        let before = shots.get()

        adapter.playReply("resp_batch", [("c1", "click", at(400, 350)),
                                         ("t1", "type", ["text": "milk"]),
                                         ("k1", "key", ["keys": "return"]),
                                         ("m1", "move", ["x": 0.5, "y": 0.5])])
        await expect(3, "all outputs go back together") { outputItem("k1") != nil }
        XCTAssertEqual(acts.map(\.action), ["click", "type_text", "press_key"], "in the order issued")
        XCTAssertEqual(shots.get() - before, 1, "one capture for the whole reply")
        XCTAssertEqual(outputItem("c1")?.image, false)
        XCTAssertEqual(outputItem("t1")?.image, false)
        XCTAssertEqual(outputItem("k1")?.image, true, "the last action carries the screenshot")
        XCTAssertEqual(ctrl.pendingStep?.actions, 3)
    }

    func testAFailedActionSkipsTheRestOfItsReply() async throws {
        let d = driver([Self.notes],
                       effect: { _, _ in ["effect": "refused", "code": "no_such_element", "reason": "nothing there"] })
        try await live(d, on: [Self.notes])
        await start("Search notes for milk")

        adapter.playReply("resp_batch", [("c1", "click", at(400, 350)),
                                         ("t1", "type", ["text": "milk"]),
                                         ("k1", "key", ["keys": "return"])])
        await expect(3) { outputItem("k1") != nil }
        XCTAssertEqual(Set(acts.map(\.action)), ["click"], "nothing is typed after the click failed")
        XCTAssertEqual(outputItem("c1")?.image, true, "the failure carries the screenshot")
        XCTAssertTrue(outputItem("t1")?.text.contains("skipped") == true)
        XCTAssertTrue(outputItem("k1")?.text.contains("skipped") == true)
    }

    func testAScriptRunsLineByLineAsItIsWrittenAndIsAnsweredOnce() async throws {
        try await scripted()
        let told = turns.last.map { "\($0)" } ?? ""
        XCTAssertTrue(told.contains("Screenshot: 1440 x 900 pixels."), "pixels mean nothing without the size")
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"id":"i","type":"function_call","call_id":"s1","name":"act"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.delta","item_id":"i","delta":"{\"script\":\"fill 360 225 Ada\\nkey ta"}"#)
        // The reply is still being written.
        await expect(3, "the first line runs before the model has finished the second") { acts.contains { $0.action == "type_text" } }
        XCTAssertNil(outputItem("s1"))
        let args = #"{"script":"fill 360 225 Ada\nkey tab\ntype ada@x.org"}"#
        adapter.handleServerEventJSON(String(data: try JSONSerialization.data(withJSONObject:
            ["type": "response.function_call_arguments.done", "item_id": "i", "arguments": args]), encoding: .utf8)!)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"r"}}"#)
        await expect(4) { outputItem("s1") != nil }
        XCTAssertEqual(acts.map(\.action), ["click", "type_text", "press_key", "type_text"], "each line once, in order")
        XCTAssertEqual(acts.first?.x ?? 0, 360, accuracy: 0.6, "pixels, not fractions")
        XCTAssertEqual(acts.first?.y ?? 0, 225, accuracy: 0.6)
        let out = try XCTUnwrap(outputItem("s1"))
        XCTAssertTrue(out.image, "one answer, with the screen as it is now")
        XCTAssertEqual(out.text.components(separatedBy: "\n").filter { $0.contains("\"ok\":true") }.count, 3)
    }

    func testAScriptWithNothingToDoIsAnsweredInsteadOfLeftWaiting() async throws {
        try await scripted()
        let s1 = await script("s1", "I would click the button")
        XCTAssertTrue(s1.contains("is no action"))
        XCTAssertTrue(acts.isEmpty)
    }

    /// The first click moves the toolbar. The second was aimed at where its button used to be.
    func testALaterClickIsNotSentOnceItsTargetHasMoved() async throws {
        let first = CGRect(x: 200, y: 200, width: 90, height: 40), second = CGRect(x: 500, y: 200, width: 90, height: 40)
        for moves in [true, false] {
            let screen = TestBox(Self.screen([first, second]))
            try await scripted(screen: screen) { _, n in
                if n == 1 { screen.set(Self.screen(moves ? [first, second.offsetBy(dx: 160, dy: 0)] : [first, second, CGRect(x: 900, y: 600, width: 90, height: 40)])) }
                return nil
            }
            await script("s1", "click 245 220\nclick 545 220\ntype hello")
            let text = outputItem("s1")?.text ?? ""
            if moves {
                XCTAssertEqual(acts.map(\.action), ["click"], "nothing lands on whatever is there now")
                XCTAssertTrue(text.contains("screen_moved_on") && text.contains("skipped"), text)
                XCTAssertTrue(outputItem("s1")?.image == true)
            } else {
                XCTAssertEqual(acts.map(\.action), ["click", "click", "type_text"], "a change elsewhere doesn't stop it")
            }
        }
    }

    /// Selecting a row lights up the one beside it. The picture changed; the target didn't go anywhere.
    func testAHighlightBesideTheTargetDoesNotStopTheScript() async throws {
        let first = CGRect(x: 200, y: 200, width: 90, height: 40), second = CGRect(x: 500, y: 200, width: 90, height: 40)
        for same in [true, false] {
            let screen = TestBox(Self.screen([first, second])), name = TestBox("two.pdf")
            try await scripted(screen: screen) { _, n in
                if n == 1 { screen.set(Self.screen([first, second.insetBy(dx: 32, dy: 12)])); if !same { name.set("three.pdf") } }
                return nil
            }
            ctrl.controlAt = { _, _ in Self.control("AXRow", name.get(), second) }
            await script("s1", "click 245 220\ncmd+click 545 220")
            XCTAssertEqual(acts.count, same ? 2 : 1, same ? "the same row is still there" : "another row has taken its place")
        }
    }

    func testALineThatIsNoActionStopsTheScriptInsteadOfVanishing() async throws {
        try await scripted()
        await script("s1", "fill 360 225 Hi Ann\nThanks for the notes\nkey return")
        XCTAssertEqual(acts.map(\.action), ["click", "type_text"], "Return would have sent half a message")
        let out = try XCTUnwrap(outputItem("s1"))
        XCTAssertTrue(out.text.contains("Thanks for the notes") && out.text.contains("not done"), out.text)
        XCTAssertTrue(out.image)
    }

    func testTheSecondLineRunsWhileALongThirdIsStillBeingWritten() async throws {
        try await scripted()
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"id":"i","type":"function_call","call_id":"s1","name":"act"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.delta","item_id":"i","delta":"{\"script\":\"click 360 225\\nclick 500 400\\ntype Once upon"}"#)
        await expect(1.5, "ran \(acts.count)") { acts.count == 2 }
        // Guard the 30 s limit directly instead of sleeping 4+ seconds wall-clock, while still exercising a delayed third line.
        XCTAssertGreaterThanOrEqual(ctrl.laterActionsTimeoutMS, 30_000)
        try await Task.sleep(for: .milliseconds(250))
        let args = #"{"script":"click 360 225\nclick 500 400\ntype Once upon a time"}"#
        adapter.handleServerEventJSON(String(data: try JSONSerialization.data(withJSONObject:
            ["type": "response.function_call_arguments.done", "item_id": "i", "arguments": args]), encoding: .utf8)!)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"r"}}"#)
        await expect(4) { outputItem("s1") != nil }
        XCTAssertEqual(acts.map(\.action), ["click", "click", "type_text"], outputItem("s1")?.text ?? "")
    }

    func testCorrectionInterruptsWaitAndSkipsBatchedClick() async throws {
        try await live(driver([Self.notes]))
        await start("Wait and then click")
        adapter.playReply("resp_delay", [("delay", "wait", ["seconds": 3]),
                                         ("obsolete", "click", at(400, 350))])
        try await Task.sleep(for: .milliseconds(150))
        ctrl.submitOrSteerPrompt("Correction. Do not click.")
        await expect(1) { outputItem("obsolete") != nil }
        XCTAssertTrue(outputItem("delay")?.text.contains("interrupted") == true)
        XCTAssertTrue(outputItem("obsolete")?.text.contains("skipped") == true)
        XCTAssertTrue(acts.isEmpty)
    }
}

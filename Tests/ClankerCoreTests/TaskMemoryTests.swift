import XCTest
@testable import ClankerCore

final class TaskMemoryTests: XCTestCase {
    private func route(_ app: String, _ request: String, _ steps: [String] = ["key cmd+a", "type …"], replies: Int = 4) -> LearnedRoute {
        LearnedRoute(app: app, request: request, steps: steps, replies: replies)
    }

    func testRecallNeedsTheSameJobInTheRightApp() {
        let caps = route("TextEdit", "Change the text in the TextEdit document to all capital letters.")
        let tab = route("Safari", "Open a new tab")
        let music = route("Music", "Play some jazz", ["open Music", "click “Play”"])
        let all = [caps, tab, music]
        func recalled(_ r: String, _ front: Set<String> = []) -> [String] { TaskMemory.recall(r, frontApps: front, in: all).map(\.app) }
        XCTAssertEqual(recalled("please change this text to all capital letters", ["TextEdit"]), ["TextEdit"])
        XCTAssertEqual(recalled("in textedit change the document text to capital letters all of it"), ["TextEdit"])
        XCTAssertEqual(recalled("please change this text to all capital letters", ["Notes"]), [], "another app's route is no use here")
        XCTAssertEqual(recalled("Close the new tab", ["Safari"]), [])
        XCTAssertEqual(recalled("play some jazz", ["Safari"]), ["Music"], "a route that opens its own app works from anywhere")
        XCTAssertEqual(recalled("what is this?", ["TextEdit"]), [])
    }

    func testNothingTypedOrPrivateIsKept() {
        XCTAssertEqual(TaskMemory.redact("In Mail, write to ada@x.org saying I'm running late, call 555 123 4567, subject “Lunch plans”", typed: ["I'm running late."]),
                       "In Mail, write to … saying …, call …, subject …")
        var typing = CommandPayload(); typing.text = "secret"; typing.submitAfterTyping = true
        XCTAssertEqual(TaskMemory.describe(.text, payload: typing, control: nil), "type … with submit")
        var keys = CommandPayload(); keys.hotkeyChord = "h,i"
        XCTAssertEqual(TaskMemory.describe(.hotkey, payload: keys, control: nil), "key …", "single letters are typing too")
        keys.hotkeyChord = "cmd+shift+T"
        XCTAssertEqual(TaskMemory.describe(.hotkey, payload: keys, control: nil), "key cmd+shift+t")
    }

    func testAShorterWayReplacesALongerOneAndTheListStaysBounded() {
        var list = TaskMemory.adding(route("Notes", "Make a checklist", ["click “Format”", "click “Checklist”"], replies: 5), to: [])
        let id = list[0].id
        list = TaskMemory.adding(route("Notes", "make a checklist please", ["key cmd+shift+l"], replies: 2), to: list)
        XCTAssertEqual(list.map(\.steps), [["key cmd+shift+l"]])
        XCTAssertEqual(list[0].id, id)
        list = TaskMemory.adding(route("Notes", "Make a checklist", ["scroll down"], replies: 6), to: list)
        XCTAssertEqual(list.map(\.steps), [["key cmd+shift+l"]])
        for i in 0..<100 { list = TaskMemory.adding(route("App", "job " + String(repeating: "x", count: i + 2)), to: list) }
        XCTAssertEqual(list.count, TaskMemory.maxRoutes)
    }

    func testTheFileIsPrivateAndForgettingEverythingRemovesIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("task-memory.json")
        let one = [route("Notes", "Make a checklist")]
        TaskMemory.save(one, to: url)
        TaskMemory.save(one, to: url)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(TaskMemory.load(from: url).map(\.request), ["Make a checklist"])
        TaskMemory.save([], to: url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }
}

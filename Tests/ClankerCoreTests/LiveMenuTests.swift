import XCTest
@testable import ClankerCore

/// Menu commands by name, and the items of a menu that is open.
@MainActor
final class LiveMenuTests: LiveTestCase {
    private final class MenuItem {
        let name: String, enabled: Bool, inside: [MenuItem]
        init(_ name: String, _ inside: [MenuItem] = [], enabled: Bool = true) { (self.name, self.inside, self.enabled) = (name, inside, enabled) }
    }

    func testAMenuPathIsFollowedByNameAndNothingFinalHappensUnasked() {
        let bar = MenuItem("bar", [MenuItem("File", [MenuItem("Export To", [MenuItem("PDF…")]), MenuItem("Close"), MenuItem("Print…", enabled: false), MenuItem("Move to Trash")]),
                                    MenuItem("Safari", [MenuItem("Safari’dan Çık")])])
        func run(_ path: String..., reviewed: Bool = false) -> (MenuCommand.Outcome, [String]) {
            var pressed: [String] = []
            let outcome = MenuCommand.follow(path, from: bar, reviewed: reviewed, items: { $0.inside.map { ($0.name, $0.enabled, $0) } },
                                             shortcut: { $0.name.hasSuffix("Çık") ? "cmd+q" : nil }, press: { pressed.append($0.name); return true })
            return (outcome, pressed)
        }
        XCTAssertTrue(run("file", "export to", "pdf") == (.done, ["PDF…"]))
        XCTAssertTrue(run("File", "Export To") == (.missing("", after: ["File", "Export To"], found: ["PDF…"]), []), "halfway tells what is there")
        XCTAssertTrue(run("File", "Import") == (.missing("Import", after: ["File"], found: ["Export To", "Close", "Print…", "Move to Trash"]), []))
        XCTAssertTrue(run("File", "Print") == (.disabled("Print…"), []))
        for name in ["Close", "Move to Trash"] { XCTAssertTrue(run("File", name) == (.needsReview(name), []), name) }
        XCTAssertTrue(run("Safari", "Safari’dan Çık") == (.needsReview("Safari’dan Çık"), []), "a shortcut says it in every language")
        XCTAssertTrue(run("File", "Close", reviewed: true) == (.done, ["Close"]), "the person said yes")
        XCTAssertEqual(MenuCommand.shortcut(key: "Q", code: nil, modifiers: 0), "cmd+q")
        XCTAssertEqual(MenuCommand.shortcut(key: "", code: 51, modifiers: 1), "cmd+shift+backspace")
        XCTAssertNil(MenuCommand.shortcut(key: "D", code: nil, modifiers: 1), "Send in Mail, Desktop in Finder")
        XCTAssertNil(MenuCommand.shortcut(key: "W", code: nil, modifiers: 8), "not with ⌘")
        XCTAssertTrue(MenuCommand.wasSent(.cannotComplete), "a dialog keeps the app from answering; pressing again would open two")
        XCTAssertFalse(MenuCommand.wasSent(.actionUnsupported))
        XCTAssertTrue(MenuCommand.isClipboardCommand("Copy"))
        XCTAssertTrue(MenuCommand.isClipboardCommand("Paste and Match Style…"))
        XCTAssertFalse(MenuCommand.isClipboardCommand("Export"))
    }

    /// An app just opened, or one whose window was minimized, is still the one meant, not whatever else is open.
    func testMenuCommandsAndMovesNeverReachAnotherApp() async throws {
        let mail = Win(id: 55, pid: 555, title: "Mail", rect: Self.page), away = TestBox<Set<Int>>([55])
        try await live(driver([Self.window, mail], displays: TestBox([Self.display(1, Self.page, main: true)]), offSpace: away))
        await start("Tidy up")
        let asked = TestBox<[UInt32]>([]), moved = TestBox<[String]>([])
        ctrl.runMenu = { _, pid, _, _ in asked.mutate { $0.append(pid) }; return .done }
        ctrl.placeWindow = { window, _ in moved.mutate { $0.append(window.title) }; return true }
        func run(_ id: String, _ line: String) async {
            await script(id, line)
        }
        ctrl.frontAppPID = { 555 }
        await run("m1", "menu File > New")
        await run("w1", "window left")
        XCTAssertEqual(asked.get(), [555], "in front, without a window here")
        XCTAssertEqual(moved.get(), [], "the other app's window stays where it is")
        // A password manager: the driver doesn't list it.
        ctrl.frontAppPID = { 777 }
        await run("m2", "menu Item > Copy Password")
        XCTAssertEqual(asked.get(), [555])
        XCTAssertTrue(outputItem("m2")?.text.contains("no_app") == true)
        // The work was in Shop. Its window went away; the person is in Mail.
        away.set([10])
        ctrl.frontAppPID = { 555 }
        ctrl.keyboardTarget = ComputahWindowInfo(windowID: 11, pid: 101, title: "Closed", bounds: ComputahRect(cgRect: Self.page))
        await run("m3", "menu File > New")
        XCTAssertEqual(asked.get(), [555, 101])
    }

    func testAMenuCommandThatClosesRunsAfterAYes() async throws {
        try await scripted()
        let runs = TestBox<[String]>([])
        ctrl.runMenu = { path, _, reviewed, _ in runs.mutate { $0.append("\(path.joined(separator: "/")) \(reviewed)") }; return reviewed ? .done : .needsReview("Close") }
        let s1 = await script("s1", "click 360 225\nmenu File > Close")
        XCTAssertTrue(s1.contains("needs_review"))
        adapter.playReply("r2", [("s2", "act", ["script": "menu File > Close ! closes the draft"])])
        await expect(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
        XCTAssertEqual(ctrl.pendingReview?.title, "File > Close")
        XCTAssertEqual(ctrl.pendingReview?.summary, "closes the draft")
        XCTAssertEqual(runs.get(), ["File/Close false"], "nothing before the yes")
        ctrl.approvePendingReview()
        await expect(3) { runs.get().last == "File/Close true" }
    }

    /// A card waits. Whatever the person does meanwhile, their yes was about the app and the window it asked about.
    func testAYesToAMenuCommandIsOnlyForWhatItAskedAbout() async throws {
        for change in ["app", "content", "video", "nothing"] {
            let screen = TestBox(Self.screen([])), frames = TestBox(0)
            try await scripted(screen: screen)
            ctrl.pollPause = { _ in await Task.yield() }
            let runs = TestBox(0), front = TestBox<UInt32>(101)
            ctrl.frontAppPID = { front.get() }
            ctrl.runMenu = { _, _, _, _ in runs.mutate { $0 += 1 }; return .done }
            adapter.playReply("r", [("s", "act", ["script": "menu File > Close ! closes the draft"])])
            await expect(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            if change == "app" { front.set(555) }
            // Moving by itself is no change to what they said yes to.
            if change == "video" {
                ctrl.displayScreenshotProvider = { _ in
                    let n = frames.mutate { n -> Int in n += 1; return n }
                    return (Self.screen([CGRect(x: 300 + 60 * (n % 5), y: 200, width: 100, height: 90)]), 1440, 900, Self.page)
                }
            }
            if change == "content" { screen.set(Self.screen([CGRect(x: 200, y: 200, width: 500, height: 400)])) }
            ctrl.approvePendingReview()
            await expect(5) { outputItem("s") != nil }
            let goesAhead = ["nothing", "video"].contains(change)
            XCTAssertEqual(runs.get(), goesAhead ? 1 : 0, change)
            XCTAssertEqual(outputItem("s")?.text.contains("target_moved_or_content_changed"), !goesAhead, change)
        }
    }

    /// A dropdown's list or a right click's menu hangs over everything and is no window. Its items are pressed all the same.
    func testAnItemOfAnOpenMenuIsPressedUnlessItIsAnotherAppsOrNeedsAYes() async throws {
        try await scripted()
        let pressed = TestBox<[String]>([]), item = TestBox<OpenMenuItem?>(nil)
        ctrl.openMenuItem = { _ in item.get() }
        func menu(_ name: String, enabled: Bool = true, shortcut: String? = nil, apple: Bool = false, pid: UInt32 = 101) {
            item.set(OpenMenuItem(name: name, isEnabled: enabled, shortcut: shortcut, isInAppleMenu: apple, pid: pid, press: { pressed.mutate { $0.append(name) }; return true }))
        }
        // Each a little further down: the same click over and over is refused for that alone.
        var y = 200
        func click(_ id: String) async -> String {
            y += 40
            adapter.playReply("r\(id)", [(id, "act", ["script": "click 640 \(y)"])])
            _ = await waitUntil(4) { outputItem(id) != nil }
            return outputItem(id)?.text ?? ""
        }
        _ = await click("first")
        XCTAssertEqual(acts.count, 1, "no menu: an ordinary click")
        menu("Desktop")
        let desktop = await click("a")
        XCTAssertTrue(desktop.contains("\"ok\":true"), desktop)
        XCTAssertEqual(pressed.get(), ["Desktop"])
        XCTAssertEqual(acts.count, 1, "nothing is clicked under it")
        for (n, (name, enabled, shortcut, pid, code)) in ([("Move to Trash", true, nil, 101, "needs_review"), ("Uygulamadan Çık", true, "cmd+q", 101, "needs_review"),
                                                          ("Paste", false, nil, 101, "menu_disabled"), ("New", true, nil, 555, "menu_open")] as [(String, Bool, String?, UInt32, String)]).enumerated() {
            menu(name, enabled: enabled, shortcut: shortcut, pid: pid)
            let told = await click("n\(n)")
            XCTAssertTrue(told.contains(code), told)
        }
        XCTAssertEqual(pressed.get(), ["Desktop"])
        menu("Restart…", apple: true)
        let restart = await click("apple")
        XCTAssertTrue(restart.contains("menu_open"), restart)
        // Before any work the app in front counts, unless the driver may not touch it: a password manager.
        let work = ctrl.keyboardTarget
        ctrl.keyboardTarget = nil
        ctrl.frontAppPID = { 777 }
        menu("Copy Password", pid: 777)
        let secret = await click("secret")
        XCTAssertTrue(secret.contains("menu_open"), secret)
        ctrl.keyboardTarget = work
        XCTAssertEqual(pressed.get(), ["Desktop"])
        // Asked and approved, it goes, but not if another item is there by then.
        for (n, now) in ["Move to Trash", "Delete Immediately"].enumerated() {
            menu("Move to Trash")
            adapter.playReply("y\(n)", [("y\(n)", "click", ["x": 640.0 / 1440, "y": Double(700 + 60 * n) / 900, "review": "Move draft.txt to the Trash"])])
            await expect(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            menu(now)
            ctrl.approvePendingReview()
            _ = await waitUntil(4) { outputItem("y\(n)") != nil }
            XCTAssertEqual(outputItem("y\(n)")?.text.contains("The menu closed or changed"), n == 1)
        }
        XCTAssertEqual(pressed.get(), ["Desktop", "Move to Trash"])
    }

    /// Finding the item takes a busy app seconds. Stop counts until the very end, and there is no second try after it.
    func testAMenuCommandEndsWithStop() async throws {
        for slow in [true, false] {
            try await scripted()
            ctrl.pollPause = { _ in await Task.yield() }
            let runs = TestBox(0), pressed = TestBox(false), ctrl = ctrl!
            ctrl.frontAppPID = { 555 }
            ctrl.bringForward = { _ in ctrl.stopSession() }
            ctrl.runMenu = { _, _, _, mayPress in
                runs.mutate { $0 += 1 }
                if slow { DispatchQueue.main.sync { ctrl.stopSession() }; pressed.set(mayPress()) }
                return .disabled("Undo")
            }
            adapter.playReply("r", [("s", "act", ["script": "click 360 225\nmenu Edit > Undo"])])
            await expect(3) { runs.get() == 1 }
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(runs.get(), 1)
            XCTAssertFalse(pressed.get())
        }
    }

    func testAGreyedOutMenuCommandIsTriedAgainWithItsAppInFront() async throws {
        try await scripted()
        ctrl.pollPause = { _ in await Task.yield() }
        let forward = TestBox<[UInt32]>([])
        ctrl.bringForward = { pid in forward.mutate { $0.append(pid) } }
        ctrl.runMenu = { path, _, _, _ in path == ["Edit", "Undo"] && !forward.get().isEmpty ? .done : .disabled("Undo") }
        await script("s1", "click 360 225\nmenu Edit > Undo")
        XCTAssertEqual(forward.get().count, 1)
        XCTAssertFalse(outputItem("s1")?.text.contains("greyed") == true)

        // A security block (Secure Event Input / screen lock) must NEVER steal focus via bringForward.
        forward.set([])
        ctrl.runMenu = { _, _, _, _ in .blocked(code: "secure_input", reason: "OS Secure Event Input is active.") }
        await script("s2", "menu Edit > Undo")
        XCTAssertTrue(forward.get().isEmpty, "blocked menu command must not steal focus from a password prompt")
        XCTAssertTrue(outputItem("s2")?.text.contains("secure_input") == true)
    }
}

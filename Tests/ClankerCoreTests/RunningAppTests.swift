import AppKit
import XCTest
@testable import ClankerCore

/// macOS can say that an app runs and give −1 for its process. Taken at its word, that number crashed Clanker.
final class RunningAppTests: XCTestCase {
    func testAnAppWithoutAProcessNumberIsFoundByItsFile() throws {
        // The suites run side by side, so there may be several of these, all as good.
        let file = try XCTUnwrap(NSRunningApplication.current.executableURL ?? Bundle.main.executableURL).path
        let found = try XCTUnwrap(NSRunningApplication.process(running: file))
        var name = [CChar](repeating: 0, count: 4096)
        XCTAssertGreaterThan(proc_pidpath(pid_t(found), &name, 4096), 0)
        XCTAssertEqual(URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath(), URL(fileURLWithPath: file).resolvingSymlinksInPath())
        XCTAssertNil(NSRunningApplication.process(running: "/Applications/Not There.app/Contents/MacOS/Not There"))
        XCTAssertEqual(NSRunningApplication.process(numbered: 42) { 7 }, 42)
        XCTAssertEqual(NSRunningApplication.process(numbered: -1) { 7 }, 7)
        XCTAssertNil(NSRunningApplication.process(numbered: -1) { nil }, "listed, but nothing runs")
        XCTAssertNil(NSRunningApplication.process(numbered: 0) { nil })
    }

    func testShortcutsThatBringUpAPanelInAnySpelling() {
        for keys in ["cmd+s", "shift+cmd+g", "⌘+⇧+G", "cmd+s,cmd+shift+g", "command+o"] { XCTAssertTrue(LiveSessionCoordinator.opensPanel(keys), keys) }
        for keys in ["s", "cmd+shift+o", "cmd+s,escape", "cmd+a", ""] { XCTAssertFalse(LiveSessionCoordinator.opensPanel(keys), keys) }
    }

    /// Whatever state this Mac is in, asking about every app it lists must not end in a crash.
    @MainActor
    func testEveryAppThisMacListsCanBeAskedAbout() {
        for app in NSWorkspace.shared.runningApplications { XCTAssertNotEqual(app.pid, 0, app.localizedName ?? "") }
        let front = LiveCompanionController().frontAppPID()
        XCTAssertNotEqual(front, 0)
    }
}

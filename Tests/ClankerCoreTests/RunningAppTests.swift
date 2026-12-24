import AppKit
import XCTest
@testable import ClankerCore

/// macOS can say that an app runs and give −1 for its process. Taken at its word, that number crashed Clanker.
final class RunningAppTests: XCTestCase {
    func testAnAppWithoutAProcessNumberIsFoundByItsFile() throws {
        let own = UInt32(ProcessInfo.processInfo.processIdentifier)
        let file = try XCTUnwrap(NSRunningApplication.current.executableURL ?? Bundle.main.executableURL).resolvingSymlinksInPath().path
        XCTAssertEqual(NSRunningApplication.process(running: file), own)
        XCTAssertNil(NSRunningApplication.process(running: "/Applications/Not There.app/Contents/MacOS/Not There"))
        XCTAssertEqual(NSRunningApplication.process(numbered: 42) { 7 }, 42)
        XCTAssertEqual(NSRunningApplication.process(numbered: -1) { 7 }, 7)
        XCTAssertNil(NSRunningApplication.process(numbered: -1) { nil }, "listed, but nothing runs")
        XCTAssertNil(NSRunningApplication.process(numbered: 0) { nil })
    }

    /// Whatever state this Mac is in, asking about every app it lists must not end in a crash.
    @MainActor
    func testEveryAppThisMacListsCanBeAskedAbout() {
        for app in NSWorkspace.shared.runningApplications { XCTAssertNotEqual(app.pid, 0, app.localizedName ?? "") }
        let front = LiveCompanionController().frontAppPID()
        XCTAssertNotEqual(front, 0)
    }
}

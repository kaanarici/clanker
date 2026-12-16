import XCTest
@testable import ComputahLiveCore

final class NavigationTests: XCTestCase {
    @MainActor func testFocusAndVisibleWindowRequired() async {
        let window = ComputahWindowInfo(windowID: 33, pid: 99, title: "", bounds: .init(x: 0,y: 0,width: 900,height: 650))
        var current = true
        var focus: UInt32 = 91
        var visible: ComputahWindowInfo?
        var polls = 0
        func check() async -> ComputahWindowInfo? {
            await Navigation.verify(pid: 99, valid: { current }, focused: { focus }, window: {
                polls += 1
                return visible
            }, attempts: 2)
        }
        visible = window
        let wrongApp = await check()
        XCTAssertNil(wrongApp)
        focus = 99
        visible = nil
        let noWindow = await check()
        XCTAssertNil(noWindow)
        visible = window
        let found = await check()
        XCTAssertEqual(found?.windowID, 33)
        current = false
        let before = polls
        let stopped = await check()
        XCTAssertNil(stopped)
        XCTAssertEqual(polls, before)
    }
}

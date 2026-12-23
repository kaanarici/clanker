import XCTest
@testable import ClankerCore

final class FloatingInputTests: XCTestCase {
    @MainActor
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

    @MainActor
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
}

import AppKit
import XCTest
@testable import ClankerCore

/// Opt-in, real screen: `STEP_CHECK_DEMO=1 COMPUTAH_BINARY=<driver> swift test --filter RealStepCheckDemoTests`
/// under the screen lock. Opens its own Safari window on the laptop display, clicks the same blank spot of a loaded
/// page four times through the real driver, and prints what the model is told after each click.
final class RealStepCheckDemoTests: XCTestCase {
    @MainActor
    func testADeadClickOnARealPageIsReportedAndTheFourthIsRefused() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["STEP_CHECK_DEMO"] == "1", "set STEP_CHECK_DEMO=1 to run on the real screen")
        let bin = try XCTUnwrap(ComputahProcessClient.locateBinary(), "set COMPUTAH_BINARY")
        let url = "data:text/html,<h1>Step check</h1><p>Nothing here reacts to clicks.</p>"
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let laptop = try XCTUnwrap(ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 })
        let b = CGDisplayBounds(laptop)
        let win = CGRect(x: b.minX + 40, y: b.minY + 60, width: b.width * 0.8 - 40, height: b.height * 0.9 - 60)
        let pointer = CGEvent(source: nil)?.location
        let previous = NSWorkspace.shared.frontmostApplication
        func osa(_ s: String) -> String? {
            var error: NSDictionary?
            let out = NSAppleScript(source: s)?.executeAndReturnError(&error)
            return error == nil ? out?.stringValue ?? "" : nil
        }
        let windowID = try XCTUnwrap(osa("""
            tell application "Safari"
            make new document with properties {URL:"\(url)"}
            set w to front window
            set bounds of w to {\(Int(win.minX)), \(Int(win.minY)), \(Int(win.maxX)), \(Int(win.maxY))}
            activate
            return id of w
            end tell
            """))
        defer {
            _ = osa("tell application \"Safari\" to close (window id \(windowID))")
            previous?.activate()
            if let pointer { CGWarpMouseCursorPosition(pointer) }
        }
        try await Task.sleep(for: .seconds(4))

        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.displayForNewTask = { laptop }
        ctrl.systemWindowAt = { LiveCompanionController.windowServerTopmost(at: $0, ownVisible: []) }
        ctrl.systemFocusedPID = LiveCompanionController.accessibilityFocusedPID
        ctrl.systemFrontWindow = LiveCompanionController.windowServerFrontWindow
        let driverClient = ComputahProcessClient(binaryURL: bin)
        await ctrl.startLiveSession(driver: driverClient)
        defer { driverClient.terminate() }
        XCTAssertTrue(ctrl.isLiveCapture)
        try await adapter.ensureConnected()
        await startTask(ctrl, "Press the button", on: ws)

        // Blank page area near the window's lower right corner.
        let spot: [String: Any] = ["x": (win.maxX - 80 - b.minX) / b.width, "y": (win.maxY - 60 - b.minY) / b.height]
        func output(_ id: String) -> String? {
            for msg in ws.sentJSONObjects() {
                for item in (msg["input"] as? [[String: Any]]) ?? [] where (item["call_id"] as? String) == id {
                    return (item["output"] as? String) ?? ((item["output"] as? [[String: Any]])?.first?["text"] as? String)
                }
            }
            return nil
        }
        var outputs: [String] = []
        for id in ["c1", "c2", "c3", "c4"] {
            adapter.playReply("resp_\(id)", [(id, "click", spot)])
            let gotOutput = await waitUntil(8) { output(id) != nil }
            XCTAssertTrue(gotOutput, "expected output for \(id)")
            let out = output(id) ?? "(no output)"
            print("STEP CHECK DEMO \(id): \(out)")
            outputs.append(out)
        }
        await ctrl.stopLiveSession()
        XCTAssertTrue(outputs[0].contains("\"screen_changed\":false"), outputs[0])
        XCTAssertTrue(outputs[2].contains("\"repeat\":3"), outputs[2])
        XCTAssertTrue(outputs[3].contains("repeat_loop"), outputs[3])
    }
}

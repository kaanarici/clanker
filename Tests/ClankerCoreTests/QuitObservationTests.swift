import XCTest
@testable import ClankerCore

@MainActor
final class QuitObservationTests: XCTestCase {
    func testReconfigurationAfterNormalQuitChecksTheOriginalProcessWithoutRepeating() async throws {
        for stopped in [false, true] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            let driver = MockComputahNDJSONTransport { request in
                let health: [String: Any] = ["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1,
                    "active_leases": 0, "idle": true, "permissions": ["accessibility_trusted": true,
                    "screen_recording_trusted": true, "input_monitoring_trusted": true, "screen_locked": false,
                    "secure_input_active": false, "responsible_self": false]]
                return [["type": "result", "request_id": request["request_id"] ?? "missing", "ok": true, "result": health]]
            }
            c.isLiveCapture = true
            // The display changes while it is still waiting to see the app exit.
            let gate = TestBox(false)
            c.pollPause = { _ in while !gate.get(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
            c.computahClient = ComputahProcessClient(transport: driver)
            c.setModelAdapter(OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport()))
            c.preferences.useOfflinePractice = false
            c.displayScreenshotProvider = { _ in XCTFail("A quit must not turn into a screen request"); throw CancellationError() }
            var requests = 0
            c.quitTargets = { [NamedAppQuit(name: "Journal", pid: 42, request: { requests += 1; return true }, exited: { false })] }
            c.submitOrSteerPrompt("Quit Journal")
            for _ in 0..<100 where requests == 0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(requests, 1)
            c.handleDisplayReconfiguration()
            gate.set(true)
            if stopped { c.stopSession() }
            for _ in 0..<240 where c.isSessionRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(c.isSessionRunning)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(c.issue?.kind == .appStillOpen, !stopped)
            XCTAssertEqual(driver.sentRequests.filter { $0["method"] as? String == "health" }.count, 1)
        }
    }
}

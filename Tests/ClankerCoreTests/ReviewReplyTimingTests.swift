import XCTest
@testable import ClankerCore

@MainActor
final class ReviewReplyTimingTests: XCTestCase {
    func testExpiredReviewTimesTheNextReplyWithoutClaimingAnAction() async throws {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(transport: socket)
        let controller = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        let desktop = TestBox(ResilienceDesktop(names: ["Draft", "Player"]))
        controller.defaultConfirmDurationMS = 250
        controller.fixtureDesktopContext = "Draft and player"
        controller.displayDescriptorsOverride = []
        controller.displayForNewTask = { 1 }
        controller.displayScreenshotProvider = { _ in
            let screen = desktop.get()
            return (try XCTUnwrap(screen.image()), screen.width, 540, .zero)
        }
        controller.frontAppPID = { ResilienceDesktop.pid(0) }
        controller.systemFocusedPID = controller.frontAppPID
        controller.userIdleSeconds = { 10 }
        controller.pageState = { _ in nil }
        let driver = MockComputahNDJSONTransport { request in desktop.mutate { $0.respond(request) } }
        await controller.startLiveSession(driver: ComputahProcessClient(transport: driver))
        await startTask(controller, "Update the project", on: socket)
        adapter.playReply("first", [("skip", "key", ["keys": "cmd+w"])])
        let displayed = await waitUntil { controller.activeConfirm != nil }
        XCTAssertTrue(displayed)
        XCTAssertNil(controller.pendingStep, "The decision clock is separate from model time")
        let sent = await waitUntil { answered(socket, "skip") }
        XCTAssertTrue(sent)
        XCTAssertTrue(socket.sentMessages.last?.contains("timeout") == true)
        let stamped = await waitUntil { controller.pendingStep?.sentNS != nil }
        XCTAssertTrue(stamped)
        XCTAssertEqual(controller.pendingStep?.kind, "review_timeout")
        XCTAssertEqual(controller.pendingStep?.actions, 0)
        XCTAssertTrue(desktop.get().attempts.isEmpty)
        adapter.playReply("end", [])
        let finished = await waitUntil { !controller.isSessionRunning }
        XCTAssertTrue(finished)
        XCTAssertNil(controller.pendingStep)
        await controller.stopLiveSession()
        await adapter.disconnect()
    }
}

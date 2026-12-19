import XCTest
@testable import ClankerCore

@MainActor
final class SpokenCancellationTests: XCTestCase {
    func testOnlyAnUnqualifiedCancelWithdrawsHeldSpeech() {
        for text in ["Cancel.", "cancel tomorrow’s meeting", "don't cancel"] {
            let c = LiveCompanionController()
            defer { c.stopSession() }
            c.isSessionRunning = true
            let now = LiveClock.monotonicNanoseconds()
            c.lastVoiceSubmit = ("Check the schedule", now, nil, false)
            c.handleSpeechOnset(atMonotonicNS: now)
            XCTAssertNotNil(c.pendingVoiceContinuation)
            c.handleFinalTranscript(.init(itemID: "follow-up", text: text, words: [], isFinal: true,
                                          speechOnsetNS: now, completedNS: now))
            XCTAssertNil(c.pendingVoiceContinuation)
            if text == "Cancel." {
                XCTAssertTrue(c.stoppedByUser)
                XCTAssertNil(c.lastVoiceSubmit)
            } else {
                XCTAssertEqual(c.lastVoiceSubmit?.text, "Check the schedule \(text)")
            }
        }
    }

    func testStoppingDuringAReviewNeverSendsOrTimesALateDenial() async {
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(transport: socket)
        let c = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        c.defaultConfirmDurationMS = 200
        let screen = TestBox(ResilienceDesktop(names: ["Draft", "Inbox"]))
        let driver = MockComputahNDJSONTransport { request in screen.mutate { $0.respond(request) } }
        c.displayDescriptorsOverride = []
        c.displayForNewTask = { 1 }
        c.fixtureDesktopContext = "Private documents"
        c.displayScreenshotProvider = { _ in (try XCTUnwrap(screen.get().image()), 1000, 540, .zero) }
        c.frontAppPID = { ResilienceDesktop.pid(0) }
        c.systemFocusedPID = c.frontAppPID
        c.userIdleSeconds = { 10 }
        c.pageState = { _ in nil }
        await c.startLiveSession(driver: ComputahProcessClient(transport: driver))
        await startTask(c, "Organize these documents", on: socket)
        adapter.playReply("review", [("close", "key", ["keys": "cmd+w"])])
        let appeared = await waitUntil { c.activeConfirm != nil }
        XCTAssertTrue(appeared)
        c.stopSession()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(c.activeConfirm)
        XCTAssertNil(c.pendingReview)
        XCTAssertNil(c.pendingStep)
        XCTAssertFalse(answered(socket, "close"))
        XCTAssertTrue(screen.get().attempts.isEmpty)
        await c.stopLiveSession()
        await adapter.disconnect()
    }
}

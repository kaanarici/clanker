import AppKit
import AVFoundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class InputMonitorTests: XCTestCase {

    /// When windows overlap, the driver sends the structured covering window ID on the refusal receipt;
    /// changing diagnostic text never changes retargeting, and missing IDs refuse retargeting.
    func testCoveringWindowIsDecodedFromStructuredDriverReceipts() throws {
        let withID = #"{"snapshot_id":"s1","lease_id":"l1","generation":1,"delivery_mode":"background","effect":"refused","code":"covered_target","reason":"arbitrary human text","covering_window_id":10788}"#
        let decoded = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(withID.utf8))
        XCTAssertEqual(decoded.effect.coveringWindowID, 10788)

        let withoutID = #"{"snapshot_id":"s1","lease_id":"l1","generation":1,"delivery_mode":"background","effect":"refused","code":"covered_target","reason":"covered by window Some((1, 8888))"}"#
        let decodedNoID = try JSONDecoder().decode(ComputahDriverActionReceipt.self, from: Data(withoutID.utf8))
        XCTAssertNil(decodedNoID.effect.coveringWindowID, "diagnostic strings must never be regex-parsed for window IDs")
    }

    /// When Terra replies without asking for any action, the task is over: the pill says Done.
    @MainActor
    func testTaskFinishesWhenTerraStopsCallingTools() async throws {
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter)
        try await adapter.ensureConnected()
        ctrl.isSessionRunning = true
        adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}")
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"output\":[]}}")
        _ = await waitUntil(3) { !ctrl.isSessionRunning }
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.taskLabel, "Done")
    }

    /// Working alongside the user: only input that collides with the agent pauses it.
    func testOnlyCollidingInputPausesTheAgent() {
        let collides = LiveCompanionController.inputCollides
        // The user moves the mouse or works in another app while the agent works in the background.
        XCTAssertFalse(collides(.pointerMove, false, 42, nil))
        XCTAssertFalse(collides(.click, false, 42, 7))
        XCTAssertFalse(collides(.keystroke, false, 42, 7))
        XCTAssertFalse(collides(.keystroke, false, nil, 7))
        // The user touches the app the agent is working in.
        XCTAssertTrue(collides(.click, false, 42, 42))
        XCTAssertTrue(collides(.keystroke, false, 42, 42))
        // While the agent holds real control for an action, any input collides.
        XCTAssertTrue(collides(.pointerMove, true, 42, nil))
        XCTAssertTrue(collides(.click, true, nil, 7))
    }

    /// Mic audio at 48 kHz stereo reaches transcription as 24 kHz mono at the same pitch.
    func testMicAudioIsResampledToTwentyFourKilohertzMono() throws {
        let hw = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let converter = try XCTUnwrap(AVAudioConverter(from: hw, to: AudioVoicePipeline.speechFormat))
        var all: [Float] = []
        for block in 0..<10 {  // 200 ms of a 440 Hz tone in 20 ms blocks
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: hw, frameCapacity: 960))
            buffer.frameLength = 960
            for ch in 0..<2 {
                let data = try XCTUnwrap(buffer.floatChannelData?[ch])
                for i in 0..<960 { data[i] = 0.5 * sin(2 * .pi * 440 * Float(block * 960 + i) / 48_000) }
            }
            all += AudioVoicePipeline.convert(buffer, with: converter)
        }
        XCTAssertEqual(Double(all.count), 4_800, accuracy: 120, "200 ms at 24 kHz")
        let crossings = zip(all.dropFirst(), all).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings), 2 * 440 * 0.2, accuracy: 12, "pitch preserved")
    }

    @MainActor
    func testEscWorksEverywhereOnceAccessibilityIsAllowed() async {
        let c = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber()), monitor = PhysicalInputMonitor(controller: c)
        var allowed = false
        monitor.isTrusted = { allowed }
        monitor.start()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.watchesOtherApps)
        allowed = true
        c.refreshPermissions()
        XCTAssertTrue(monitor.watchesOtherApps, "no relaunch needed")
    }

    /// Filling in a form elsewhere while a card is up: Tab goes to the next field, not to "yes, send it".
    @MainActor
    func testTabApprovesOnlyOnceTheTypingHasStopped() async {
        let c = LiveCompanionController()
        let monitor = PhysicalInputMonitor(controller: c)
        XCTAssertEqual(monitor.typingPause, .seconds(1.5))
        monitor.typingPause = .milliseconds(80)
        monitor.start()
        defer { monitor.stop(); c.stopSession() }
        c.overlayEngine.presentConfirm(id: "send", anchorCG: .zero, text: "Send", durationMS: 30_000)
        c.redrawOverlay()
        let armed = await waitUntil { monitor.tabAnswersCard }
        XCTAssertTrue(armed, "Tab answers at once when nobody is typing")
        monitor.personTyped()
        XCTAssertFalse(monitor.tabAnswersCard)
        let again = await waitUntil(3) { monitor.tabAnswersCard }
        XCTAssertTrue(again)
        c.overlayEngine.resolveConfirm(approved: false)
        c.redrawOverlay()
        let released = await waitUntil { !monitor.tabAnswersCard }
        XCTAssertTrue(released)
    }
}

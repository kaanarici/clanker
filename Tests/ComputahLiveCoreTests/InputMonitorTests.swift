import AppKit
import AVFoundation
import XCTest
@testable import ComputahLiveCore
@testable import ComputahLiveUI

final class InputMonitorTests: XCTestCase {
    /// The agent's own clicks and keystrokes must never count as the user taking over.
    func testDriverStampedEventsAreNotTakeovers() throws {
        let stamped = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        stamped.setIntegerValueField(.eventSourceUserData, value: 0x434D_5054_4148_5359)
        XCTAssertTrue(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: stamped))))

        let human = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        XCTAssertFalse(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: human))))
    }

    /// When windows overlap, the driver names the window really on top; the app retries on it.
    func testCoveringWindowIsParsedFromDriverRefusals() {
        XCTAssertEqual(LiveCompanionController.coveringWindowID(
            "live pointer hit-test resolved same-app window 10788 “Untitled”, not leased window 10789"), 10788)
        XCTAssertEqual(LiveCompanionController.coveringWindowID(
            "point (900.0, 584.5) is covered by window Some((80976, 8888)) instead of leased (65892, 10083)"), 8888)
        XCTAssertNil(LiveCompanionController.coveringWindowID("frontmost application changed"))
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
}

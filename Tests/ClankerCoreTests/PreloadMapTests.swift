import XCTest
@testable import ClankerCore

@MainActor
final class PreloadMapTests: XCTestCase {
    func testAppListChangeNeedsFreshContextButNoDuplicateScreenshot() async throws {
        for voice in [true, false] {
            let desktop = TestBox(ResilienceDesktop(names: ["Draft", "Other"]))
            let transport = MockComputahNDJSONTransport { req in desktop.mutate { $0.respond(req) } }
            let socket = MockLiveWebSocketTransport()
            let adapter = OpenAIResponsesWebSocketAdapter(transport: socket)
            let c = LiveCompanionController(modelAdapter: adapter, transcriber: OfflineStubTranscriber())
            let frame = try XCTUnwrap(desktop.get().image())
            c.displayForNewTask = { 1 }
            c.displayScreenshotProvider = { _ in (frame, 1000, 540, .zero) }
            c.fixtureDesktopContext = "Running apps: Draft"
            await c.startLiveSession(driver: ComputahProcessClient(transport: transport))
            try await adapter.ensureConnected()
            c.beginTurn(mode: voice ? "transcribe" : "typed")
            let sent = await c.preload.sending?.value
            let initial = try XCTUnwrap(sent?.observation)
            socket.pushIncomingJSON(["type":"response.created","response":["id":"pre"]])
            socket.pushIncomingJSON(["type":"response.completed","response":["id":"pre","output":[]]])
            let acknowledged = await waitUntil { adapter.preloadedFrameID == initial.frameID }
            XCTAssertTrue(acknowledged)
            c.fixtureDesktopContext = "Running apps: Draft, Other"
            if voice {
                c.refreshPreload()
                _ = await c.preload.checking?.value
            }
            let taken = await c.takePreloadedScreen()
            let current = try XCTUnwrap(taken)
            XCTAssertNotEqual(current.observation.frameID, initial.frameID)
            XCTAssertEqual(c.coordinator.latestObservation?.frameID, current.observation.frameID)
            XCTAssertEqual(socket.sentJSONObjects().filter { $0["generate"] as? Bool == false }.count, 1)
            await adapter.submitInstruction("Read the title", observation: current.observation, frame: current.frame,
                                            deicticCrop: nil, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
            let message = try XCTUnwrap((socket.sentJSONObjects().last?["input"] as? [[String:Any]])?.last)
            let content = try XCTUnwrap(message["content"] as? [[String:Any]])
            XCTAssertEqual(content.compactMap { $0["type"] as? String }, ["input_text"])
            XCTAssertEqual(content.first?["text"] as? String, "Read the title\nScreenshot: 1000 x 540 pixels.\nRunning apps: Draft, Other")

            // A fresh connection has no copy of these pixels, even if the controller remembers the upload.
            let replacement = MockLiveWebSocketTransport()
            let other = OpenAIResponsesWebSocketAdapter(transport: replacement)
            try await other.ensureConnected()
            await other.submitInstruction("Read the title", observation: current.observation, frame: current.frame,
                                          deicticCrop: nil, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 2)
            let fresh = try XCTUnwrap((replacement.sentJSONObjects().last?["input"] as? [[String:Any]])?.last)
            let full = try XCTUnwrap(fresh["content"] as? [[String:Any]])
            XCTAssertEqual(full.compactMap { $0["type"] as? String }, ["input_text", "input_image"])
            await other.disconnect()
            await c.stopLiveSession()
            await adapter.disconnect()
        }
    }
}

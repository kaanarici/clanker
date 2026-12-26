import Foundation
import XCTest
@testable import ClankerCore

@MainActor
final class HelperSessionRunnerCancellationTests: XCTestCase {
    private final class Streams: LiveHTTPStreamTransport, @unchecked Sendable {
        let started = XCTestExpectation(description: "first stream")
        let closed = XCTestExpectation(description: "stream disconnected")
        let unexpected = XCTestExpectation(description: "steer sent after Stop")
        private let lock = NSLock()
        private var opened = false

        func stream(request: URLRequest) async throws -> HTTPStreamResponse {
            let first = lock.withLock { defer { opened = true }; return !opened }
            guard first else { unexpected.fulfill(); throw CancellationError() }
            let lines = AsyncThrowingStream<String, Error> { continuation in
                continuation.onTermination = { [closed] _ in closed.fulfill() }
            }
            started.fulfill()
            return HTTPStreamResponse(statusCode: 200, lines: lines)
        }
    }

    func testStopBeforeSteerRunsDoesNotStartAnotherRequest() async throws {
        let http = Streams()
        http.unexpected.isInverted = true
        var prefs = CompanionPreferences()
        prefs.model = .defaultAnthropic
        let adapter = HTTPStreamingModelAdapter(configuration: prefs.model, runtimeAPIKey: "test",
            transport: MockLiveHTTPStreamTransport(), allowHelpers: true)
        let controller = LiveCompanionController(preferences: prefs, modelAdapter: adapter)
        controller.runtimeAPIKey = "test"
        controller.helperHTTPTransportFactory = { http }
        controller.publishFreshFixtureObservation()
        let helper = try controller.spawnHelper(name: "Docs", task: "Summarize changes").get()
        await fulfillment(of: [http.started], timeout: 2)
        XCTAssertTrue(controller.steerHelper(idOrName: helper.id, instruction: "Include costs"))
        controller.stopHelper(id: helper.id)
        await fulfillment(of: [http.closed], timeout: 2)
        await fulfillment(of: [http.unexpected], timeout: 0.25)
    }

    private final class Driver: ComputahDriverBridge, @unchecked Sendable {
        let started = XCTestExpectation(description: "click started")
        let cancelled = XCTestExpectation(description: "click task cancelled")
        let finished = XCTestExpectation(description: "late receipt")
        let gate = AsyncStream<Void>.makeStream()

        func health() async -> ComputahHealthSummary {
            .init(ok: true, protocolVersion: 1, backend: "test", detail: "")
        }
        func emergencyStop(leaseID: String?, reason: String) async {}

        func execute(proposal: ValidatedActionProposal, liveObservation: Observation,
                     coordinator: LiveSessionCoordinator) async -> ComputahActionReceipt {
            await withTaskCancellationHandler {
                started.fulfill()
                for await _ in gate.stream { break }
            } onCancel: { self.cancelled.fulfill() }
            finished.fulfill()
            return .init(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                         method: "act", elapsedMS: 1, refusalCode: nil, message: "clicked")
        }
    }

    func testStopCancelsSuspendedActionAndIgnoresLateReceipt() async throws {
        let socket = MockLiveWebSocketTransport()
        let driver = Driver()
        defer { driver.gate.continuation.finish() }
        var prefs = CompanionPreferences()
        prefs.model = .preferredTerraFast
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: prefs.model, runtimeAPIKey: "test",
            transport: MockLiveWebSocketTransport(), allowHelpers: true)
        let controller = LiveCompanionController(preferences: prefs, modelAdapter: adapter)
        controller.runtimeAPIKey = "test"
        controller.helperTransportFactory = { socket }
        controller.activeDriver = driver
        controller.publishFreshFixtureObservation()
        let helper = try controller.spawnHelper(name: "Search", task: "Click the result").get()
        let sent = await waitUntil { !socket.sentJSONObjects().isEmpty }
        XCTAssertTrue(sent)
        socket.pushIncomingJSON(["type": "response.created", "response": ["id": "r"]])
        socket.pushIncomingJSON(["type": "response.output_item.added",
            "item": ["id": "i", "type": "function_call", "call_id": "c", "name": "click"]])
        socket.pushIncomingJSON(["type": "response.function_call_arguments.done",
            "item_id": "i", "arguments": #"{"x":0.5,"y":0.5}"#])
        socket.pushIncomingJSON(["type": "response.completed", "response": ["id": "r"]])
        await fulfillment(of: [driver.started], timeout: 2)
        controller.stopHelper(id: helper.id)
        await fulfillment(of: [driver.cancelled], timeout: 1)
        driver.gate.continuation.finish()
        await fulfillment(of: [driver.finished], timeout: 2)
        let snapshot = controller.overlayEngine.tick(nowSec: LiveClock.monotonicSeconds())
        XCTAssertTrue(snapshot.helpers.first { $0.id == helper.id }?.ripples.isEmpty ?? true)
        XCTAssertEqual(socket.sentJSONObjects().count, 1, "A late receipt must not start another turn")
    }

    func testConfirmTurnCancelledBeforeOrDuringAcquireNeverHangs() async {
        let turn = ConfirmTurn()
        let first = await turn.acquire(ownerID: "main", isMain: true)
        XCTAssertTrue(first)

        // Already-cancelled task calling acquire while turn is held must immediately return false.
        let precancelled = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await turn.acquire(ownerID: "helper-pre", isMain: false)
        }
        let preResult = await precancelled.value
        XCTAssertFalse(preResult)

        // Queued waiter cancelled mid-wait must wake with false and never block later waiters.
        let queued = Task { await turn.acquire(ownerID: "helper-wait", isMain: false) }
        try? await Task.sleep(nanoseconds: 10_000_000)
        queued.cancel()
        let queuedResult = await queued.value
        XCTAssertFalse(queuedResult)

        await turn.release(ownerID: "main")
        let next = await turn.acquire(ownerID: "helper-next", isMain: false)
        XCTAssertTrue(next)
        await turn.release(ownerID: "helper-next")
    }
}

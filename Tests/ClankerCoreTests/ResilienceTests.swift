import Foundation
import XCTest
@testable import ClankerCore

final class ResilienceTests: XCTestCase {
    private enum Fault: String { case sheet, switchApp, display, stop, delayedStop }
    private typealias JSON = ResilienceDesktop.JSON

    @MainActor
    func testSheetDuringWorkshopSetup() async throws {
        try await run(.sheet, ["Agenda", "Supplies"], [
            ["Welcome", "Sketch", "Pair review", "Break", "Prototypes", "Wrap up"],
            ["Name tags", "Pencils", "Clips", "Water", "Cardstock", "Feedback cards"]
        ])
    }

    @MainActor
    func testSwitchWhileAssigningRepairs() async throws {
        try await run(.switchApp, ["Repairs", "Roster"], [
            ["Cabinet", "Light", "Shelf", "Desk", "Door", "Chair"],
            ["Rae", "Jin", "Kim", "Max", "Bo", "Ira"]
        ])
    }

    @MainActor
    func testResizeWhilePlanningRoute() async throws {
        try await run(.display, ["Itinerary", "Timetable"], [
            ["Station", "Museum", "Market", "Park", "Library", "Pier"],
            ["08:30", "09:15", "11:45", "13:30", "15:10", "16:50"]
        ])
    }

    @MainActor
    func testStopThenDictateIntoDifferentApp() async throws {
        try await run(.stop, ["Packing", "Groceries"], [
            ["Tent", "Stove", "Lantern", "Matches", "Blanket", "Rope"],
            ["Rice", "Beans", "Limes", "Bread", "Eggs", "Tea"]
        ])
    }

    @MainActor
    func testStopWhileLastClickReceiptIsPending() async throws {
        try await run(.delayedStop, ["Set list", "Credits"], [
            ["Overture", "Waltz", "March", "Fugue", "Rondo", ""],
            ["Piano", "Bass", "Violin", "Flute", "Drums", "Harp"]
        ])
    }

    @MainActor
    private func run(_ fault: Fault, _ names: [String], _ expected: [[String]]) async throws {
        let desktop = TestBox(ResilienceDesktop(names: names))
        let driver = MockComputahNDJSONTransport { req in desktop.mutate { $0.respond(req) } }
        let socket = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(transport: socket)
        var prefs = CompanionPreferences()
        prefs.preferForegroundControl = false
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.autoRecover = true
        ctrl.userIdleSeconds = { 10 }
        ctrl.pageState = { _ in nil }
        ctrl.displayDescriptorsOverride = []
        ctrl.fixtureDesktopContext = names.joined(separator: ", ")
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in
            let d = desktop.get()
            return (try XCTUnwrap(d.image()), d.width, 540, .zero)
        }
        ctrl.systemFocusedPID = { ResilienceDesktop.pid(desktop.get().front) }
        ctrl.frontAppPID = ctrl.systemFocusedPID!
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: driver))
        XCTAssertTrue(ctrl.isLiveCapture)
        let receipts = TestBox([String]())
        ctrl.onActionReceipt = { receipt in
            receipts.mutate { $0.append("\(receipt.toolCallID):\(receipt.ok ? "ok" : receipt.refusalCode ?? "error")") }
        }
        do {
            try await exercise(fault, expected, desktop, ctrl, adapter, socket)
        } catch {
            await ctrl.stopLiveSession()
            await adapter.disconnect()
            throw error
        }
        let d = desktop.get()
        print("RESULT \(fault.rawValue) attempts=\(d.attempts.count) effects=\(d.effects.count) receipts=\(receipts.get())")
        print("DRIVER \(fault.rawValue) \(d.attempts)")
        print("EFFECTS \(fault.rawValue) \(d.effects)")
        print("FIELDS \(fault.rawValue) \(d.fields)")
        let rejects = ctrl.coordinator.recentEvents.filter { $0.category == "reject" }.map(\.summary)
        print("REJECTS \(fault.rawValue) \(rejects)")
        XCTAssertEqual(d.fields, expected)
        let actions = fault == .delayedStop ? 23 : 24
        XCTAssertEqual(d.attempts.count, actions + (fault == .sheet ? 1 : 0))
        XCTAssertEqual(d.effects.count, actions)
        XCTAssertEqual(Set(d.effects).count, actions)
        XCTAssertEqual(receipts.get().count, fault == .switchApp ? 24 : (fault == .delayedStop ? 23 : 25))
        XCTAssertFalse(ctrl.waitingForDialog)
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.taskLabel, "Done")
        var wanted = ResilienceDesktop(names: names)
        wanted.fields = expected
        wanted.selection = [0: 5, 1: 5]
        wanted.width = fault == .display ? 1400 : 1000
        let output = (socket.sentJSONObjects().last?["input"] as? [JSON])?.last?["output"] as? [JSON]
        await ctrl.stopLiveSession()
        await adapter.disconnect()
        let url = try XCTUnwrap(output?.last?["image_url"] as? String)
        let image = try XCTUnwrap(Data(base64Encoded: String(url.split(separator: ",").last ?? "")))
        XCTAssertEqual(image, try XCTUnwrap(wanted.image()), "Last frame returned to the model must show the intended documents")
    }

    @MainActor
    private func exercise(_ fault: Fault, _ expected: [[String]], _ desktop: TestBox<ResilienceDesktop>,
                          _ ctrl: LiveCompanionController, _ adapter: OpenAIResponsesWebSocketAdapter,
                          _ socket: MockLiveWebSocketTransport) async throws {
        func wait(_ description: String, _ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !ready() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timeout: \(description), label=\(ctrl.taskLabel) effects=\(desktop.get().effects)")
                    throw RunError.timeout
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func tool(_ id: String, _ name: String, _ args: JSON, refusal: String? = nil) async throws {
            XCTAssertTrue(ctrl.isSessionRunning, id)
            adapter.playReply("response_\(id)", [(id, name, args)])
            try await wait(id) { answered(socket, id) }
            let r = try XCTUnwrap(ctrl.lastReceipt)
            XCTAssertEqual(r.toolCallID, id)
            XCTAssertEqual(r.ok, refusal == nil, id)
            XCTAssertEqual(r.refusalCode, refusal, id)
        }

        let d = desktop.get()
        var requested = expected
        if fault == .delayedStop { requested[0][5] = "Finale" }
        let prompts = d.names.indices.map { "Fill \(d.names[$0]) in order with " + requested[$0].joined(separator: ", ") }
        let stopping = fault == .stop || fault == .delayedStop
        let goal = stopping ? prompts[0] : prompts.joined(separator: ". ")
        ctrl.submitOrSteerPrompt(goal)
        try await wait("initial turn") { modelTurnCount(socket) == 1 }
        let order = stopping ? (0..<12).map { ($0 / 6, $0 % 6) } : (0..<12).map { ($0 % 2, $0 / 2) }
        for (index, pair) in order.enumerated() {
            let (app, row) = pair
            let value = expected[app][row]
            let coord = ctrl.coordinator
            let rev = coord.steeringRevision
            let prior = try XCTUnwrap(coord.latestObservation)
            let oldAttempts = desktop.get().attempts.count
            if index == 5, fault == .delayedStop {
                desktop.mutate { $0.holdNextAction = true }
                adapter.playReply("lastClick", [("held", "click", ["x": 0.21, "y": 460.0 / 540])])
                try await wait("click delivered, receipt held") { !desktop.get().delayed.isEmpty }
                continue
            }
            if index == 6, fault != .switchApp {
                print("INTERRUPT \(fault.rawValue) effects=\(desktop.get().effects.count) epoch=\(coord.stateEpoch) revision=\(rev)")
                switch fault {
                case .sheet:
                    desktop.mutate { $0.sheet = true }
                    ctrl.systemFrontWindow = { pid in
                        guard desktop.get().sheet else { return nil }
                        return ComputahWindowInfo(windowID: 12, pid: pid, title: "Review",
                                                  bounds: .init(x: 60, y: 120, width: 300, height: 160))
                    }
                    try await tool("blocked", "click", ["x": 0.2, "y": 0.4], refusal: "covered_target")
                    adapter.playReply("pause", [])
                    try await wait("dialog wait") { ctrl.waitingForDialog }
                    let turns = modelTurnCount(socket)
                    ctrl.dialogReturn()
                    desktop.mutate { $0.sheet = false }
                    try await wait("dialog resume") { modelTurnCount(socket) > turns }
                    XCTAssertEqual(modelTurnCount(socket), turns + 1)
                    XCTAssertEqual(ctrl.keyboardTarget?.windowID, 10)
                    XCTAssertFalse(ctrl.waitingForDialog)
                    XCTAssertEqual(desktop.get().attempts.count, oldAttempts + 1)
                case .stop, .delayedStop:
                    if fault == .stop { adapter.playReply("old", [], complete: false) }
                    let oldAction = ctrl.actionTail
                    ctrl.stopSession()
                    XCTAssertFalse(ctrl.isSessionRunning)
                    XCTAssertNil(ctrl.agentWorkPID, "Stop must drop the old work window")
                    let turns = modelTurnCount(socket)
                    ctrl.handleFinalTranscript(.init(itemID: "new", text: prompts[1], words: [], isFinal: true,
                                                     speechOnsetNS: LiveClock.monotonicNanoseconds(), completedNS: LiveClock.monotonicNanoseconds()))
                    try await wait("new voice turn") { modelTurnCount(socket) > turns }
                    XCTAssertEqual(ctrl.taskText, prompts[1])
                    if fault == .stop {
                        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"old"}}"#)
                    } else {
                        await oldAction?.value
                        XCTAssertTrue(desktop.get().delayed.isEmpty)
                        XCTAssertNil(ctrl.agentWorkPID, "The late receipt restored the old work window")
                        XCTAssertNotEqual(ctrl.lastReceipt?.toolCallID, "held")
                    }
                    try await tool("unanchored", "type", ["text": value], refusal: "no_focused_window")
                    XCTAssertEqual(desktop.get().attempts.count, oldAttempts, "Old form received a write before a fresh selection")
                case .display:
                    // Avoid the AppKit notification handler, which reads NSScreen.screens.
                    desktop.mutate { $0.width = 1400 }
                    coord.registerDisplayReconfiguration()
                    await ctrl.refreshDisplays()
                    try await tool("oldLayout", "click", ["x": 0.7, "y": 0.5], refusal: "stale_display_generation")
                    XCTAssertEqual(desktop.get().attempts.count, oldAttempts)
                    XCTAssertEqual(coord.latestObservation?.windowBoundsCG.width, 1400)
                    XCTAssertGreaterThan(coord.displayGeneration, prior.displayGeneration)
                case .switchApp: break
                }
                if stopping || fault == .sheet {
                    XCTAssertGreaterThan(coord.steeringRevision, rev)
                    let stale = coord.telemetry.staleCommandsRejected
                    let label = ctrl.taskLabel
                    ctrl.handleIncomingUpdate(CommandUpdate(connectionNamespace: coord.connectionNamespace,
                        sequenceID: 500, commandID: "oldText", op: .ready, kind: .text, sourceFrameID: prior.frameID,
                        steeringRevision: rev, displayGeneration: prior.displayGeneration,
                        payload: CommandPayload(text: "obsolete", toolCallID: "oldText")))
                    XCTAssertEqual(coord.telemetry.staleCommandsRejected, stale + 1)
                    XCTAssertEqual(label, ctrl.taskLabel)
                    XCTAssertFalse(answered(socket, "oldText"))
                }
            }
            try await tool("select\(index)", "click", ["x": Double(210 + 500 * app) / Double(desktop.get().width),
                                                     "y": Double(60 + 80 * row) / 540])
            if index == 6, fault == .switchApp {
                print("INTERRUPT switchApp effects=\(desktop.get().effects.count) epoch=\(coord.stateEpoch) revision=\(rev)")
                desktop.mutate { $0.front = 1 }
                XCTAssertNotEqual(ctrl.agentWorkPID, ctrl.systemFocusedPID?())
                let duplicates = coord.telemetry.duplicateCompletionsRejected
                ctrl.handleIncomingUpdate(CommandUpdate(connectionNamespace: coord.connectionNamespace,
                    sequenceID: 500, commandID: "select6", op: .ready, kind: .click, sourceFrameID: prior.frameID,
                    steeringRevision: rev, displayGeneration: prior.displayGeneration,
                    payload: CommandPayload(points: [.init(x: 0.21, y: 300.0 / 540)], toolCallID: "select6")))
                XCTAssertEqual(coord.telemetry.duplicateCompletionsRejected, duplicates + 1)
            }
            try await tool("write\(index)", "type", ["text": value])
            XCTAssertEqual(desktop.get().fields[app][row], value)
        }
        adapter.playReply("complete", [])
        try await wait("completion") { !ctrl.isSessionRunning }
    }

    private enum RunError: Error { case timeout }
}

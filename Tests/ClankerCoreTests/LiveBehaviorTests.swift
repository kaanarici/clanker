import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// End-to-end live behaviors on a scripted driver and a mock Terra socket. Nothing touches the real
/// screen, pointer, keyboard or network: displays, windows, focus and pointer moves are all injected.
final class LiveBehaviorTests: XCTestCase {
    private struct Win {
        let id: Int, pid: Int, title: String, rect: CGRect
        var info: ComputahWindowInfo {
            ComputahWindowInfo(windowID: UInt64(id), pid: UInt32(pid), title: title, bounds: ComputahRect(cgRect: rect))
        }
    }

    private struct Act {
        let lease: String, action: String, mode: String, snapshot: String, chord: String?
        let target: [String: Any]?
    }

    private var labels: [String] = []
    /// The Terra socket of the controller under test.
    private var socket: MockLiveWebSocketTransport?
    private var labelWatch: AnyCancellable?

    // MARK: - Harness

    private static func rect(_ r: CGRect) -> [String: Any] {
        ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height]
    }

    private func display(_ id: Int, _ r: CGRect, main: Bool = false) -> [String: Any] {
        ["display_id": id, "bounds": Self.rect(r), "visible_bounds": Self.rect(r), "scale": 2.0, "is_main": main]
    }

    /// A scripted driver: one lease per window, observe reports the window's bounds at 1 pixel per point,
    /// and every act is confirmed unless `effect` overrides it (given the lease and the 1-based act number).
    /// Windows whose ids are in `offSpace` are listed on another Space; observe returns `elements` per
    /// window id, and a window screenshot when asked for one.
    private func driver(displays: [[String: Any]], windows: [Win],
                        offSpace: TestBox<Set<Int>> = TestBox([]), elements: [Int: [[String: Any]]] = [:],
                        displaysBox: TestBox<[[String: Any]]>? = nil, fields: TestBox<[[String: Any]]>? = nil, closed: TestBox<Set<Int>> = TestBox([]), typing: TestBox<Int> = TestBox(0),
                        effect: (@Sendable (String, Int) -> [String: Any]?)? = nil) -> MockComputahNDJSONTransport {
        let actCount = TestBox(0), observeCount = TestBox(0)
        let shot = FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40).flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0) }
        let windowList = { () -> [[String: Any]] in
            let away = offSpace.get()
            return windows.filter { !closed.get().contains($0.id) }.map {
                ["window_id": $0.id, "pid": $0.pid, "title": $0.title, "bounds": Self.rect($0.rect),
                 "focused": false, "selectable": true, "minimized": false, "on_screen": !away.contains($0.id),
                 "off_space": away.contains($0.id), "layer": 0]
            }
        }
        let wins = windowList()
        return MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let params = (req["params"] as? [String: Any]) ?? [:]
            func ok(_ result: Any) -> [[String: Any]] { [["type": "result", "request_id": reqID, "ok": true, "result": result]] }
            let wid = (params["window_id"] as? NSNumber)?.uint64Value ?? 0
            let window = wins.first { ($0["window_id"] as? NSNumber)?.uint64Value == wid }
            let leaseID = (params["lease_id"] as? String) ?? "lease-\(wid)"
            switch (req["method"] as? String) ?? "" {
            case "health":
                return ok(["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                           "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                           "screen_locked": false, "secure_input_active": false, "responsible_self": false]])
            case "displays":
                return ok(displaysBox?.get() ?? displays)
            case "apps":
                let pids = Set(wins.compactMap { ($0["pid"] as? NSNumber)?.uint32Value })
                return ok(pids.map { ["app_id": "app.\($0)", "name": "App\($0)", "pid": $0, "active": true, "hidden": false] })
            case "windows":
                return ok(windowList())
            case "start":
                let pid = (params["pid"] as? NSNumber)?.uint32Value ?? 0
                return ok(["lease_id": "lease-\(wid)", "generation": 1, "window_id": wid, "delivery_mode": "background",
                           "app": ["app_id": "app.\(pid)", "name": "App\(pid)", "pid": pid, "active": true, "hidden": false]])
            case "observe":
                let n = observeCount.mutate { n -> Int in n += 1; return n }
                let bounds = window?["bounds"] ?? Self.rect(CGRect(x: 0, y: 0, width: 10, height: 10))
                var result: [String: Any] = [
                    "snapshot_id": "snap-\(wid)-\(n)", "lease_id": leaseID, "generation": 1, "window_id": wid,
                    "title": window?["title"] ?? "", "bounds": bounds,
                    "scale_x": 1.0, "scale_y": 1.0, "root_kind": "window",
                    "elements": fields?.get() ?? elements[Int(wid)] ?? [], "elapsed_ms": 1]
                if (params["include_screenshot"] as? Bool) == true, let shot {
                    result["screenshot"] = ["data_url": "data:image/jpeg;base64,\(shot.base64EncodedString())", "width": 600, "height": 500,
                                            "scale_x": 1.0, "scale_y": 1.0, "window_id": wid, "captured_bounds": bounds]
                }
                return ok(result)
            case "act":
                let n = actCount.mutate { n -> Int in n += 1; return n }
                var result: [String: Any] = ["snapshot_id": params["snapshot_id"] ?? "", "lease_id": leaseID, "generation": 1,
                                             "delivery_mode": params["delivery_mode"] ?? "background", "effect": "confirmed",
                                             "evidence": [], "elapsed_ms": 1]
                if let override = effect?(leaseID, n) { result.merge(override) { $1 } }
                return ok(result)
            case "foreground" where typing.mutate({ n -> Int in n -= 1; return n }) >= 0:
                return [["type": "result", "request_id": reqID, "ok": false,
                         "error": ["code": "driver_error", "refusal": "user_active", "message": "wait for typing to stop"]]]
            case "foreground":
                return ok(["foreground_id": "fg-\(leaseID)", "lease_id": leaseID, "active": true])
            case "end_foreground":
                return ok(["ended": true, "lease_id": leaseID])
            case "stop":
                return ok(["stopped": true, "lease_id": leaseID, "stop_generation": 2])
            default:
                return ok(["ok": true, "shutdown": true])
            }
        }
    }

    @MainActor
    private func live(_ d: MockComputahNDJSONTransport, composer: UInt32 = 1, config: ModelConfiguration = .preferredTerraFast,
                      shots: TestBox<Data?> = TestBox(nil)) async throws
        -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))))
        let ws = MockLiveWebSocketTransport()
        socket = ws
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, transport: ws)
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        // Never the real mouse and keyboard: someone using this Mac must not change a result.
        ctrl.userIdleSeconds = { 10 }
        ctrl.displayForNewTask = { composer }
        ctrl.displayScreenshotProvider = { _ in (shots.get() ?? jpeg, 1440, 900, .zero) }
        labels = []
        labelWatch = ctrl.$taskLabel.sink { [weak self] in self?.labels.append($0) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
        XCTAssertTrue(ctrl.isLiveCapture)
        try await adapter.ensureConnected()
        return (ctrl, adapter, ws)
    }

    /// Plays one Terra tool call and waits for its action receipt.
    @MainActor
    @discardableResult
    private func call(_ ctrl: LiveCompanionController, _ adapter: OpenAIResponsesWebSocketAdapter,
                      _ id: String, _ name: String, _ args: [String: Any]) async -> ComputahActionReceipt? {
        let box = TestBox<ComputahActionReceipt?>(nil)
        let done = expectation(description: id)
        ctrl.onActionReceipt = { r in if r.toolCallID == id { box.set(r); done.fulfill() } }
        adapter.playReply("resp_\(id)", [(id, name, args)])
        await fulfillment(of: [done], timeout: 3.0)
        // The next call is grounded on the screenshot this one sends back, so wait until it went out.
        _ = await waitUntil(3) { self.socket.map { answered($0, id) } ?? true }
        try? await Task.sleep(nanoseconds: 20_000_000)
        return box.get()
    }


    private struct NoReceipt: Error {}

    @MainActor
    @discardableResult
    private func receipt(_ ctrl: LiveCompanionController, _ adapter: OpenAIResponsesWebSocketAdapter,
                         _ id: String, _ name: String, _ args: [String: Any]) async throws -> ComputahActionReceipt {
        guard let r = await call(ctrl, adapter, id, name, args) else { throw NoReceipt() }
        return r
    }

    /// Plays one drawing call (answered at once, no receipt) and lets the pen finish.
    @MainActor
    private func draw(_ ctrl: LiveCompanionController, _ adapter: OpenAIResponsesWebSocketAdapter,
                      _ id: String, _ name: String, _ args: [String: Any]) async {
        adapter.playReply("resp_\(id)", [(id, name, args)])
        _ = await waitUntil(3) { self.socket.map { answered($0, id) } ?? true }
        playPen(ctrl)
    }

    @MainActor
    private func playPen(_ ctrl: LiveCompanionController) {
        var now = LiveClock.monotonicSeconds()
        for _ in 0..<400 { now += 1.0 / 60; ctrl.stepRenderClock(nowSec: now) }
    }

    private func methods(_ d: MockComputahNDJSONTransport) -> [String] {
        d.sentRequests.compactMap { $0["method"] as? String }
    }

    private func acts(_ d: MockComputahNDJSONTransport) -> [Act] {
        d.sentRequests.filter { ($0["method"] as? String) == "act" }.compactMap { $0["params"] as? [String: Any] }.map { p in
            let kind = p["kind"] as? [String: Any]
            return Act(lease: p["lease_id"] as? String ?? "", action: kind?["action"] as? String ?? "",
                       mode: p["delivery_mode"] as? String ?? "", snapshot: p["snapshot_id"] as? String ?? "",
                       chord: kind?["chord"] as? String, target: kind?["target"] as? [String: Any])
        }
    }

    private func output(_ ws: MockLiveWebSocketTransport, _ callID: String) -> String? {
        for msg in ws.sentJSONObjects().reversed() {
            for item in (msg["input"] as? [[String: Any]]) ?? [] where (item["call_id"] as? String) == callID {
                if let s = item["output"] as? String { return s }
                return (item["output"] as? [[String: Any]])?.first?["text"] as? String
            }
        }
        return nil
    }

    private static func norm(_ x: Double, _ y: Double, in r: CGRect) -> [String: Any] {
        ["x": (x - r.minX) / r.width, "y": (y - r.minY) / r.height]
    }

    private static let refusalCodes = ["no_focused_window", "no_window_at_point", "covered_target", "user_active", "focus_unchanged",
                                       "stale_snapshot", "suspected_noop", "stale_input_context", "driver_error", "refused"]

    /// The status pill shows the task in plain language, never an internal code.
    private func assertCleanLabels(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(labels.isEmpty, file: file, line: line)
        for label in labels {
            XCTAssertFalse(label.contains("_"), "taskLabel \"\(label)\"", file: file, line: line)
            XCTAssertFalse(Self.refusalCodes.contains { label.lowercased().contains($0) }, "taskLabel \"\(label)\"", file: file, line: line)
        }
    }

    private static let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private static let notes = Win(id: 10, pid: 101, title: "Notes", rect: CGRect(x: 100, y: 100, width: 600, height: 500))
    private static let mail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: 800, y: 100, width: 600, height: 500))
    private static let search = Win(id: 30, pid: 103, title: "Search", rect: CGRect(x: 500, y: 700, width: 600, height: 300))

    // MARK: - A slow connection

    /// Said while the wait is going on, not after it; gone the moment something comes back; never said about a quick reply.
    @MainActor
    func testASlowReplyIsMentionedWhileWaitingAndForgottenWhenItComes() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, _) = try await live(d)
        ctrl.systemWindowAt = { p in Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await startTask(ctrl, "Click Notes", on: socket!)
        await call(ctrl, adapter, "quick", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertNil(ctrl.issue)
        ctrl.slowReplyMS = 60
        await call(ctrl, adapter, "next", "click", Self.norm(420, 350, in: Self.main))
        let told = await waitUntil(2) { ctrl.issue?.kind == .slowConnection }
        XCTAssertTrue(told, "nothing has come back yet, and it says so")
        ctrl.slowReplyMS = 4_000
        adapter.playReply("resp_late", [("late", "click", Self.norm(440, 350, in: Self.main))], complete: false)
        let cleared = await waitUntil(1) { ctrl.issue == nil }
        XCTAssertTrue(cleared)
        ctrl.slowReplyMS = 60
        ctrl.awaitAnswer()
        ctrl.stopSession()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(ctrl.issue, "after Stop nobody is waiting")
        await ctrl.stopLiveSession()
    }

    // MARK: - The log

    /// Whatever happens in a turn, the log file never holds the key, the request, what was typed or what came back.
    @MainActor
    func testTheLogNeverHoldsAKeyOrAnyonesWords() async throws {
        let lines = TestBox<[String]>([])
        LiveCompanionController.logWatch = { l in lines.mutate { $0.append(l) } }
        defer { LiveCompanionController.logWatch = nil }
        let refuse = TestBox(false)
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes], effect: { _, _ in
            refuse.get() ? ["effect": "refused", "code": "secure_input", "reason": "field holds SENTINEL-reason"] : nil
        })
        let (ctrl, adapter, _) = try await live(d)
        ctrl.systemWindowAt = { p in Self.notes.rect.contains(p) ? Self.notes.info : nil }
        // The key passes through these on its way to every provider and voice engine. Nothing is connected.
        var settings = CompanionPreferences()
        for provider in ModelProviderKind.configurableLiveProviders {
            settings.model = .defaultConfiguration(for: provider)
            _ = LiveCompanionController.makeAdapter(settings, key: "sk-SENTINEL-key", budget: nil)
        }
        for backend in [TranscriptionBackendKind.gptLiveTranscribe, .appleOnDevice] {
            settings.transcriptionBackend = backend
            _ = LiveCompanionController.makeTranscriber(settings, key: "sk-SENTINEL-key")
        }
        await startTask(ctrl, "Write SENTINEL-request", on: socket!)
        await call(ctrl, adapter, "a1", "click", Self.norm(400, 350, in: Self.main))
        await call(ctrl, adapter, "a2", "type", ["text": "SENTINEL-typed"])
        refuse.set(true)
        await call(ctrl, adapter, "a3", "type", ["text": "SENTINEL-again"])
        for (keys, logged) in [("cmd+shift+s", " cmd+shift+s"), ("return", " return"), ("h,u,n,t,e,r", " 6 keys"), ("shift+h", " 1 key"), ("7", " 1 key"), ("hunter2", " 1 key"), ("cmd+hunter2", " 1 key")] {
            XCTAssertEqual(LiveCompanionController.keysForLog(keys), logged)
        }
        ctrl.handleServerError(code: "server_error", message: "SENTINEL-server")
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "v", text: "and SENTINEL-spoken", words: [], isFinal: true, speechOnsetNS: 1, completedNS: 2))
        await ctrl.stopLiveSession()
        let log = lines.get()
        XCTAssertTrue(log.contains { $0.hasPrefix("click") } && log.contains { $0.contains("secure_input") } && log.contains { $0.hasPrefix("voice: final") },
                      "the turn was logged: \(log)")
        XCTAssertEqual(log.filter { $0.contains("SENTINEL") }, [])
    }

    // MARK: - 1, 2: Where keys go, and who takes the foreground

    @MainActor
    func testTypingGoesToTheLastClickedWindowAndOnlySystemChordsTakeTheForeground() async throws {
        let wins = [Self.notes, Self.mail, Self.search]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, _) = try await live(d)
        let focus = TestBox<UInt32?>(102) // the user is working in Mail
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }

        await startTask(ctrl, "Write a note", on: self.socket!)

        // No click yet: typing is refused rather than landing in the user's app.
        let refused = try await receipt(ctrl, adapter, "t_first", "type", ["text": "hello"])
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.refusalCode, "no_focused_window")
        XCTAssertTrue(acts(d).isEmpty)

        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        await call(ctrl, adapter, "t_notes", "type", ["text": "hello"])
        await call(ctrl, adapter, "k_save", "key", ["keys": "cmd+s"])
        var a = acts(d)
        XCTAssertEqual(a.map(\.lease), ["lease-10", "lease-10", "lease-10"], "keys follow the click, not the user's focus")
        XCTAssertEqual(a.map(\.action), ["click", "type_text", "press_key"])

        // A system chord goes to the real focus under the foreground lock; keys then follow focus.
        await call(ctrl, adapter, "k_search", "key", ["keys": "cmd+space"])
        XCTAssertEqual(acts(d).last?.lease, "lease-20")
        focus.set(103) // the search panel now has focus
        await call(ctrl, adapter, "t_search", "type", ["text": "Calendar"])
        await call(ctrl, adapter, "k_return", "key", ["keys": "return"])
        XCTAssertEqual(acts(d).suffix(2).map(\.lease), ["lease-30", "lease-30"])

        // The next click makes that window the work window again, whatever has focus.
        await call(ctrl, adapter, "c_mail", "click", Self.norm(1100, 350, in: Self.main))
        await call(ctrl, adapter, "t_mail", "type", ["text": "Hi"])
        XCTAssertEqual(acts(d).suffix(2).map(\.lease), ["lease-20", "lease-20"])
        try? await Task.sleep(nanoseconds: 60_000_000)

        // Only the one system chord ran in the foreground, wrapped in foreground / end_foreground.
        a = acts(d)
        XCTAssertEqual(a.filter { $0.mode == "foreground" }.map(\.chord), ["cmd+space"])
        XCTAssertEqual(a.filter { $0.mode == "background" }.map(\.action), ["click", "type_text", "press_key", "type_text", "press_key", "click", "type_text"])
        let m = methods(d)
        XCTAssertEqual(m.filter { $0 == "foreground" }.count, 1)
        XCTAssertEqual(m.filter { $0 == "end_foreground" }.count, 1)
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(m[fgIndex + 1], "act", "the lock is taken right before the chord")
        let fg = try XCTUnwrap(d.sentRequests[fgIndex]["params"] as? [String: Any])
        XCTAssertNil(fg["window_id"], "keys never demand a window take focus")
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSpotlightSystemOverlayReceivesTypingWithZeroLeakToUnderlyingWindow() async throws {
        let wins = [Self.notes, Self.mail]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, _) = try await live(d)
        let focus = TestBox<UInt32?>(102)
        ctrl.frontAppPID = { 102 }
        ctrl.systemFocusedPID = { focus.get() }

        var overlayCalls: [(pid: UInt32, kind: CommandKind, text: String?, chord: String?)] = []
        SystemOverlayKeyboard.testOverride = { proposal, pid in
            overlayCalls.append((pid, proposal.kind, proposal.payload.text, proposal.payload.hotkeyChord))
            return ComputahActionReceipt(ok: true, commandID: proposal.commandID, toolCallID: proposal.toolCallID,
                                         method: proposal.kind.rawValue, elapsedMS: 1,
                                         typedTextCommitted: proposal.payload.text)
        }
        defer { SystemOverlayKeyboard.testOverride = nil }

        await startTask(ctrl, "Open Spotlight and search Safari", on: self.socket!)
        await call(ctrl, adapter, "k_spot", "key", ["keys": "cmd+space"])
        let driverActsAfterCmdSpace = acts(d).count
        XCTAssertEqual(driverActsAfterCmdSpace, 1)

        // Spotlight/Siri takes keyboard focus at layer > 0 (absent from layer-0 driver windows).
        focus.set(769)
        let rType = try await receipt(ctrl, adapter, "t_spot", "type", ["text": "Safari"])
        XCTAssertTrue(rType.ok)
        let rReturn = try await receipt(ctrl, adapter, "k_ret", "key", ["keys": "return"])
        XCTAssertTrue(rReturn.ok)

        XCTAssertEqual(acts(d).count, driverActsAfterCmdSpace, "zero characters or keys may leak to underlying layer-0 windows")
        XCTAssertEqual(overlayCalls.count, 2)
        XCTAssertEqual(overlayCalls[0].pid, 769)
        XCTAssertEqual(overlayCalls[0].text, "Safari")
        XCTAssertEqual(overlayCalls[1].pid, 769)
        XCTAssertEqual(overlayCalls[1].chord, "return")

        // In one script: Return opens the app, and what was meant for it waits until it can be seen.
        overlayCalls = []
        adapter.playReply("r", [("s_open", "act", ["script": "type Notes\nkey down\nkey return\ntype hello"])])
        let answered = await waitUntil(3) { self.outputItem(self.socket!, "s_open") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(overlayCalls.map { $0.text ?? $0.chord }, ["Notes", "down", "return"])
        XCTAssertTrue(outputItem(socket!, "s_open")?.text.contains("skipped") == true)
        XCTAssertEqual(acts(d).count, driverActsAfterCmdSpace)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }
    /// lock, and keys keep going to the work window afterwards.
    @MainActor
    func testCmdTabIsAnOrdinaryAppShortcut() async throws {
        XCTAssertFalse(LiveCompanionController.isSystemChord("cmd+tab"))
        XCTAssertFalse(LiveCompanionController.isSystemChord("cmd+shift+tab"))
        XCTAssertTrue(LiveCompanionController.isSystemChord("command + space"))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes, Self.mail])
        let (ctrl, adapter, _) = try await live(d)
        let focus = TestBox<UInt32?>(102)
        ctrl.systemFocusedPID = { focus.get() }
        await startTask(ctrl, "Switch apps", on: self.socket!)

        // With no work window yet, it is refused like any other key.
        let early = try await receipt(ctrl, adapter, "k_tab_early", "key", ["keys": "cmd+tab"])
        XCTAssertEqual(early.refusalCode, "no_focused_window")
        XCTAssertTrue(acts(d).isEmpty)

        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        await call(ctrl, adapter, "k_tab", "key", ["keys": "cmd+tab"])
        focus.set(101)
        await call(ctrl, adapter, "t_after", "type", ["text": "x"])
        XCTAssertEqual(acts(d).map(\.lease), ["lease-10", "lease-10", "lease-10"])
        XCTAssertEqual(acts(d)[1].chord, "cmd+tab")
        XCTAssertTrue(acts(d).allSatisfy { $0.mode == "background" })
        XCTAssertFalse(methods(d).contains("foreground"))
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    /// After cmd+space, typing waits until focus actually moved; otherwise it would land in the user's app.
    @MainActor
    func testTypingAfterAShortcutThatDidNotMoveFocusIsRefused() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes, Self.mail, Self.search])
        let (ctrl, adapter, ws) = try await live(d)
        let focus = TestBox<UInt32?>(102)
        ctrl.systemFocusedPID = { focus.get() }
        await startTask(ctrl, "Open Calendar", on: self.socket!)

        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        await call(ctrl, adapter, "k_search", "key", ["keys": "cmd+space"])
        let n = acts(d).count
        for (id, name, args) in [("t_stuck", "type", ["text": "Calendar"]), ("k_stuck", "key", ["keys": "return"])] {
            let r = try await receipt(ctrl, adapter, id, name, args)
            XCTAssertFalse(r.ok, id)
            XCTAssertEqual(r.refusalCode, "focus_unchanged", id)
            XCTAssertTrue(output(ws, id)?.contains("focus_unchanged") ?? false, "Terra is told why")
        }
        XCTAssertEqual(acts(d).count, n, "nothing is typed into the user's app")

        focus.set(103) // the search panel opened
        let moved = try await receipt(ctrl, adapter, "t_moved", "type", ["text": "Calendar"])
        XCTAssertTrue(moved.ok)
        XCTAssertEqual(acts(d).last?.lease, "lease-30")
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testOpenBringsTheAppForwardAndTypingFollowsIt() async throws {
        let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let leftMail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: -1200, y: 100, width: 800, height: 600))
        let d = driver(displays: [display(1, Self.main, main: true), display(2, left)], windows: [Self.notes, leftMail])
        let (ctrl, adapter, _) = try await live(d)
        ctrl.launchApp = { $0.lowercased() == "mail" ? 102 : nil }
        ctrl.systemFocusedPID = { 101 }
        await startTask(ctrl, "Open Mail and write hello", on: self.socket!)

        let opened = try await receipt(ctrl, adapter, "o_mail", "open", ["app": "Mail"])
        XCTAssertTrue(opened.ok)
        let m = methods(d)
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(Array(m[fgIndex...].prefix(2)), ["foreground", "end_foreground"])
        XCTAssertEqual(((d.sentRequests[fgIndex]["params"] as? [String: Any])?["window_id"] as? NSNumber)?.uint64Value, 20)

        // Typing goes to the opened app's window, in the background, even though focus reads elsewhere.
        try await receipt(ctrl, adapter, "t_mail", "type", ["text": "hello"])
        XCTAssertEqual(acts(d).last?.lease, "lease-20")
        XCTAssertEqual(acts(d).last?.mode, "background")

        let missing = try await receipt(ctrl, adapter, "o_none", "open", ["app": "Nope"])
        XCTAssertFalse(missing.ok)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    /// The app's only window is on another desktop (the user swiped away from it): open still finds it and raises it.
    @MainActor
    func testOpenFindsAWindowOnAnotherDesktop() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes, Self.mail], offSpace: TestBox([20]))
        let (ctrl, adapter, _) = try await live(d)
        ctrl.launchApp = { $0.lowercased() == "mail" ? 102 : nil }
        await startTask(ctrl, "Go to Mail", on: self.socket!)

        let opened = try await receipt(ctrl, adapter, "o_mail", "open", ["app": "Mail"])
        XCTAssertTrue(opened.ok)
        let fg = try XCTUnwrap(d.sentRequests.first { ($0["method"] as? String) == "foreground" }?["params"] as? [String: Any])
        XCTAssertEqual((fg["window_id"] as? NSNumber)?.uint64Value, 20)
        await ctrl.stopLiveSession()
    }

    /// cmd+s opens a Save dialog in front of the work window: the next typing goes into the dialog.
    @MainActor
    func testKeysGoToTheDialogTheWorkAppOpened() async throws {
        let save = Win(id: 11, pid: 101, title: "Save", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        let hidden = TestBox<Set<Int>>([11])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [save, Self.notes], offSpace: hidden)
        let (ctrl, adapter, _) = try await live(d)
        ctrl.systemWindowAt = { p in Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await startTask(ctrl, "Save the note as Plan", on: self.socket!)

        await call(ctrl, adapter, "c_notes", "click", Self.norm(650, 550, in: Self.main))
        await call(ctrl, adapter, "k_save", "key", ["keys": "cmd+s"])
        XCTAssertEqual(acts(d).last?.lease, "lease-10")
        hidden.set([]) // the dialog appears
        await call(ctrl, adapter, "t_name", "type", ["text": "Plan"])
        XCTAssertEqual(acts(d).last?.lease, "lease-11")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testFocusClickTakesTheForegroundLockWithTheWindowIDAndTheViewFollows() async throws {
        let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let leftMail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: -1200, y: 100, width: 800, height: 600))
        let d = driver(displays: [display(1, Self.main, main: true), display(2, left)], windows: [Self.notes, leftMail])
        let (ctrl, adapter, _) = try await live(d)
        let focus = TestBox<UInt32?>(101)
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemFrontWindow = { pid in [Self.notes, leftMail].first { UInt32($0.pid) == pid }?.info }
        await startTask(ctrl, "Switch to Mail", on: self.socket!)
        await call(ctrl, adapter, "look_left", "look", ["display": 2])

        var args = Self.norm(-800, 400, in: left)
        args["focus"] = true
        let done = expectation(description: "focus click")
        ctrl.onActionReceipt = { if $0.toolCallID == "c_focus" { focus.set(102); done.fulfill() } }
        adapter.playReply("resp_c_focus", [("c_focus", "click", args)])
        await fulfillment(of: [done], timeout: 3.0)
        _ = await waitUntil(3) { answered(self.socket!, "c_focus") }

        let m = methods(d)
        let fgIndex = try XCTUnwrap(m.firstIndex(of: "foreground"))
        XCTAssertEqual(Array(m[fgIndex...].prefix(3)), ["foreground", "act", "end_foreground"])
        let fg = try XCTUnwrap(d.sentRequests[fgIndex]["params"] as? [String: Any])
        XCTAssertEqual((fg["window_id"] as? NSNumber)?.uint64Value, 20)
        XCTAssertEqual(fg["lease_id"] as? String, "lease-20")
        XCTAssertEqual(acts(d).last?.mode, "foreground")
        XCTAssertEqual(ctrl.shownDisplayID, 2, "focus moved to Mail on the left display, and the view is there")

        // Without focus, a click stays in the background, takes no lock, and the view stays put.
        await call(ctrl, adapter, "look_main", "look", ["display": 1])
        await call(ctrl, adapter, "c_plain", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(acts(d).last?.mode, "background")
        XCTAssertEqual(acts(d).last?.lease, "lease-10")
        XCTAssertEqual(methods(d).filter { $0 == "foreground" }.count, 1)
        XCTAssertEqual(ctrl.shownDisplayID, 1)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testModalFallbackKeepsItsWindowAndReleasesFocusForEachInput() async throws {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 420, height: 280))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes]) { _, n in
            n.isMultiple(of: 2) ? nil : ["effect": "refused", "code": "background_unavailable", "reason": "modal"]
        }
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { _ in sheet.info }
        await startTask(ctrl, "Close the dialog", on: ws)
        try await receipt(ctrl, adapter, "modal-click", "click", Self.norm(400, 350, in: Self.main))
        try await receipt(ctrl, adapter, "modal-key", "key", ["keys": "escape"])
        XCTAssertEqual(acts(d).map(\.mode), ["background", "foreground", "background", "foreground"])
        XCTAssertEqual(Set(acts(d).map(\.lease)), ["lease-31"])
        XCTAssertEqual(methods(d).filter { $0.contains("foreground") },
                       ["foreground", "end_foreground", "foreground", "end_foreground"])
        await ctrl.stopLiveSession()
    }

    /// macOS asks the person for a permission: clicking Allow would let the agent grant itself anything.
    @MainActor
    func testAPermissionPromptIsLeftToThePerson() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        let prompt = CGRect(x: 300, y: 300, width: 200, height: 200)
        ctrl.systemPrompts = { [prompt] }
        await startTask(ctrl, "Write a note", on: ws)
        XCTAssertTrue(ctrl.coordinator.latestObservation?.desktopContext?.contains("Only they may answer") ?? false)
        let allow = try await receipt(ctrl, adapter, "allow", "click", Self.norm(400, 400, in: Self.main))
        XCTAssertEqual(allow.refusalCode, "system_prompt")
        XCTAssertTrue(acts(d).isEmpty)
        let beside = try await receipt(ctrl, adapter, "beside", "click", Self.norm(150, 150, in: Self.main))
        XCTAssertTrue(beside.ok, "the rest of the screen is still there to work with")
        await ctrl.stopLiveSession()
    }

    /// The driver won't touch the clipboard from the background, so copying takes the front for that one key.
    @MainActor
    func testCopyingTakesTheFrontForOneKey() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes]) { _, n in
            n == 2 ? ["effect": "refused", "code": "blocked_key_chord", "reason": "clipboard key chord \"cmd+c\" is refused in background mode"]
                : n == 4 ? ["effect": "refused", "code": "blocked_key_chord", "reason": "system key chord is refused during automated control"] : nil
        }
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Copy this", on: ws)
        try await receipt(ctrl, adapter, "aim", "click", Self.norm(400, 350, in: Self.main))
        let copied = try await receipt(ctrl, adapter, "copy", "key", ["keys": "cmd+c"])
        XCTAssertTrue(copied.ok)
        XCTAssertEqual(acts(d).map(\.mode), ["background", "background", "foreground"])
        let blocked = try await receipt(ctrl, adapter, "quit", "key", ["keys": "ctrl+cmd+q"])
        XCTAssertFalse(blocked.ok)
        XCTAssertEqual(acts(d).count, 4, "a key that is blocked everywhere is not tried in front")
        await ctrl.stopLiveSession()
    }

    /// Full screen: tabs and toolbar are nameless windows over the page's top edge.
    @MainActor
    func testAFullScreenToolbarBelongsToItsPage() async throws {
        let page = Win(id: 60, pid: 101, title: "Page", rect: CGRect(x: 0, y: 127, width: 1728, height: 990))
        let bar = Win(id: 61, pid: 101, title: "", rect: CGRect(x: 0, y: 39, width: 1728, height: 124))
        let tabs = Win(id: 62, pid: 101, title: "", rect: CGRect(x: 0, y: 39, width: 1728, height: 41))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [tabs, bar, page])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in [tabs, bar, page].first { $0.rect.contains(p) }?.info }
        await startTask(ctrl, "Search", on: ws)
        try await receipt(ctrl, adapter, "toolbar", "click", Self.norm(400, 60, in: Self.main))
        try await receipt(ctrl, adapter, "typed", "type", ["text": "hi"])
        try await receipt(ctrl, adapter, "field", "click", Self.norm(400, 150, in: Self.main))
        XCTAssertEqual(acts(d).map(\.lease), ["lease-62", "lease-60", "lease-60"], "the button is in the bar; the words and what shows under it are the page's")
        XCTAssertEqual(acts(d).map(\.mode), ["foreground", "background", "background"], "a bar only takes real clicks")
        await ctrl.stopLiveSession()
    }

    /// TextEdit in full screen: its toolbar starts level with the document. Words still go to the document.
    @MainActor
    func testWordsPassAToolbarLevelWithItsDocument() async throws {
        let document = Win(id: 60, pid: 101, title: "Untitled", rect: CGRect(x: 0, y: 0, width: 1728, height: 1117))
        let bar = Win(id: 61, pid: 101, title: "", rect: CGRect(x: 0, y: 0, width: 1728, height: 68))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [bar, document])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in [bar, document].first { $0.rect.contains(p) }?.info }
        await startTask(ctrl, "Write", on: ws)
        try await receipt(ctrl, adapter, "aim", "click", Self.norm(400, 500, in: Self.main))
        try await receipt(ctrl, adapter, "typed", "type", ["text": "hi"])
        XCTAssertEqual(acts(d).map(\.lease), ["lease-60", "lease-60"])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testWindowPlacementMovesTheWindowItWorksIn() async throws {
        let (ctrl, adapter, ws, _) = try await scripted(screen: TestBox(Self.screen([])))
        let moved = TestBox<[String]>([])
        ctrl.placeWindow = { window, place in moved.mutate { $0.append("\(window.title) \(place)") }; return true }
        adapter.playReply("r1", [("s1", "act", ["script": "click 360 225\nwindow left"])])
        let answered = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(moved.get(), ["Shop left"])
        let area = CGRect(x: 0, y: 39, width: 1800, height: 1060)
        XCTAssertEqual(WindowPlacement.left.frame(in: area, size: .zero), CGRect(x: 0, y: 39, width: 900, height: 1060))
        XCTAssertEqual(WindowPlacement.bottom.frame(in: area, size: .zero), CGRect(x: 0, y: 569, width: 1800, height: 530))
        await ctrl.stopLiveSession()
    }

    /// A web page's list opens as a menu nothing can be clicked in from outside, so it is picked from by name.
    @MainActor
    func testAWebDropdownIsPickedFromByNameAndOnlyOpenedWhenAskedTwice() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.controlAt = { _, _ in ControlUnderPoint(role: "AXPopUpButton", name: "Plan", frame: CGRect(x: 100, y: 100, width: 600, height: 500), isControl: true, value: "Choose…", answersLate: true) }
        adapter.playReply("r1", [("s1", "act", ["script": "click 360 225"])])
        let told = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(told)
        XCTAssertTrue(outputItem(ws, "s1")?.text.contains("choose X Y") == true)
        XCTAssertTrue(acts(d).isEmpty)
        adapter.playReply("r2", [("s2", "act", ["script": "click 360 225"])])
        let opened = await waitUntil(3) { self.outputItem(ws, "s2") != nil }
        XCTAssertTrue(opened)
        XCTAssertEqual(acts(d).map(\.action), ["click"])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testBackgroundControlDoesNotMovePointerOrRetryInForeground() async throws {
        let left = CGRect(x: -1440, y: -300, width: 1440, height: 900)
        let d = driver(displays: [display(1, Self.main, main: true), display(2, left)], windows: [Self.notes]) { _, _ in
            ["effect": "refused", "code": "background_unavailable", "reason": "requires focus"]
        }
        let (ctrl, adapter, _) = try await live(d)
        ctrl.preferences.preferForegroundControl = false
        ctrl.currentPointer = { CGPoint(x: 500, y: 500) }
        ctrl.movePointer = { _ in XCTFail("Background control moved the pointer") }
        await startTask(ctrl, "Check the other desktop", on: self.socket!)
        let click = try await receipt(ctrl, adapter, "bg_click", "click", Self.norm(350, 350, in: Self.main))
        XCTAssertFalse(click.ok)
        var field = Self.norm(350, 350, in: Self.main)
        field["text"] = "hello"
        let typed = try await receipt(ctrl, adapter, "bg_type", "type", field)
        XCTAssertFalse(typed.ok)
        XCTAssertEqual(acts(d).map(\.mode), ["background", "background"], "the click into a field stays behind too")
        await call(ctrl, adapter, "look_left", "look", ["display": 2])
        let space = try await receipt(ctrl, adapter, "bg_space", "key", ["keys": "ctrl+right"])
        XCTAssertEqual(space.refusalCode, "foreground_disabled")
        XCTAssertEqual(acts(d).count, 2)
        XCTAssertFalse(d.sentRequests.contains { $0["method"] as? String == "foreground" })
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSpacesSwitchMovesThePointerToTheShownDisplayBeforePosting() async throws {
        let left = CGRect(x: -1440, y: -300, width: 1440, height: 900)
        let d = driver(displays: [display(1, Self.main, main: true), display(2, left)], windows: [Self.notes])
        let (ctrl, adapter, _) = try await live(d)
        let pointer = TestBox(CGPoint(x: 500, y: 500))
        let warps = TestBox<[(point: CGPoint, actsBefore: Int)]>([])
        ctrl.currentPointer = { pointer.get() }
        ctrl.movePointer = { [unowned self] p in
            warps.mutate { $0.append((p, self.acts(d).count)) }
            pointer.set(p)
        }
        await startTask(ctrl, "Go to the next Space on the left screen", on: self.socket!)

        await call(ctrl, adapter, "look_left", "look", ["display": 2])
        let before = acts(d).count
        await call(ctrl, adapter, "k_space", "key", ["keys": "ctrl+right"])
        XCTAssertEqual(warps.get().count, 1)
        XCTAssertEqual(warps.get().first?.point, CGPoint(x: left.midX, y: left.midY))
        XCTAssertEqual(warps.get().first?.actsBefore, before, "the pointer moves before the chord is posted")
        XCTAssertEqual(acts(d).count, before + 1)
        XCTAssertEqual(acts(d).last?.mode, "foreground")

        // Already on the shown display: no move. Other chords never move it.
        await call(ctrl, adapter, "k_space_back", "key", ["keys": "control+left"])
        await call(ctrl, adapter, "k_search", "key", ["keys": "cmd+space"])
        XCTAssertEqual(warps.get().count, 1)

        await call(ctrl, adapter, "look_main", "look", ["display": 1])
        await call(ctrl, adapter, "k_space_main", "key", ["keys": "ctrl+left"])
        XCTAssertEqual(warps.get().count, 2)
        XCTAssertEqual(warps.get().last?.point, CGPoint(x: Self.main.midX, y: Self.main.midY))
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    // MARK: - 3: Refusals that retry

    @MainActor
    func testCoveredTargetRetriesOnceOnTheCoveringWindowAndTypingFollowsIt() async throws {
        let back = Win(id: 10, pid: 101, title: "Back", rect: CGRect(x: 100, y: 100, width: 800, height: 600))
        let front = Win(id: 20, pid: 102, title: "Front", rect: CGRect(x: 300, y: 200, width: 400, height: 300))
        let bothCovered = TestBox(false)
        let covered: @Sendable (Int) -> [String: Any] = { id in
            ["effect": "refused", "code": "covered_target",
             "reason": "point (500.0, 350.0) is covered by window Some((9, \(id))) instead of leased (9, 0)"]
        }
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [back, front]) { lease, n in
            // The back window is covered for clicks only: typing there would succeed, which is the bug to catch.
            if lease == "lease-10", n == 1 || bothCovered.get() { return covered(20) }
            return bothCovered.get() ? covered(10) : nil
        }
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Click the dialog", on: self.socket!)

        // Our window list says Back is on top; the driver names Front, so the click retries there.
        let r = try await receipt(ctrl, adapter, "c_dialog", "click", Self.norm(500, 350, in: Self.main))
        XCTAssertTrue(r.ok)
        XCTAssertEqual(acts(d).map(\.lease), ["lease-10", "lease-20"])
        XCTAssertTrue(output(ws, "c_dialog")?.contains("\"ok\":true") ?? false)

        // The window that took the click is where typing goes.
        await call(ctrl, adapter, "t_dialog", "type", ["text": "yes"])
        XCTAssertEqual(acts(d).last?.lease, "lease-20")

        // Still covered after that: one last try brings the target's app forward for the click, then it stops.
        bothCovered.set(true)
        let n = acts(d).count
        let again = try await receipt(ctrl, adapter, "c_again", "click", Self.norm(500, 350, in: Self.main))
        XCTAssertFalse(again.ok)
        XCTAssertEqual(again.refusalCode, "covered_target")
        XCTAssertEqual(acts(d).count, n + 3)
        XCTAssertEqual(acts(d).last?.mode, "foreground")
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testUserActiveAndStaleSnapshotReobserveAndRetryOnce() async throws {
        let other = Win(id: 20, pid: 102, title: "Other", rect: CGRect(x: 800, y: 100, width: 600, height: 500))
        let queue = TestBox<[[String: Any]]>([])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes, other]) { _, _ in
            queue.mutate { q -> [String: Any]? in q.isEmpty ? nil : q.removeFirst() }
        }
        let (ctrl, adapter, _) = try await live(d)
        await startTask(ctrl, "Click around", on: self.socket!)
        let point = Self.norm(400, 350, in: Self.main)
        let observes = { self.methods(d).filter { $0 == "observe" }.count }
        func refusal(_ code: String) -> [String: Any] { ["effect": "refused", "code": code, "reason": "\(code) test"] }

        // The first action in a window: observe, refused, observe fresh once, retry once.
        queue.set([refusal("user_active")])
        var r = try await receipt(ctrl, adapter, "c_first", "click", point)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(observes(), 2)
        XCTAssertEqual(acts(d).count, 2)
        XCTAssertNotEqual(acts(d).first?.snapshot, acts(d).last?.snapshot)

        // Later actions reuse the snapshot; a refusal re-observes once and retries once.
        for code in ["user_active", "stale_snapshot"] {
            queue.set([refusal(code)])
            let (o, n) = (observes(), acts(d).count)
            r = try await receipt(ctrl, adapter, "c_\(code)", "click", point)
            XCTAssertTrue(r.ok, code)
            XCTAssertEqual(observes(), o + 1, "\(code) re-observes once")
            let tail = acts(d).suffix(2)
            XCTAssertEqual(acts(d).count, n + 2, code)
            XCTAssertNotEqual(tail.first?.snapshot, tail.last?.snapshot, "\(code) retries on the fresh snapshot")
        }

        // A first action in another window that is refused twice: reported after one retry.
        queue.set([refusal("stale_snapshot"), refusal("stale_snapshot")])
        let (o, n) = (observes(), acts(d).count)
        r = try await receipt(ctrl, adapter, "c_twice", "click", Self.norm(1100, 350, in: Self.main))
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.refusalCode, "stale_snapshot")
        XCTAssertEqual(observes(), o + 2)
        XCTAssertEqual(acts(d).count, n + 2)
        XCTAssertEqual(Set(acts(d).suffix(2).map(\.lease)), ["lease-20"])
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testUserActiveRefusalWaitsForQuietWindowBeforeRetrying() async throws {
        let idle = TestBox<Double>(0.05)
        let queue = TestBox<[[String: Any]]>([
            ["effect": "refused", "code": "user_active", "reason": "human interacted with target"]
        ])
        let actTimes = TestBox<[UInt64]>([])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes]) { _, _ in
            actTimes.mutate { $0.append(LiveClock.monotonicNanoseconds()) }
            return queue.mutate { q -> [String: Any]? in q.isEmpty ? nil : q.removeFirst() }
        }
        let (ctrl, adapter, _) = try await live(d)
        ctrl.userIdleSeconds = { idle.get() }
        await startTask(ctrl, "Click Notes", on: self.socket!)

        // Simulate user touching the mouse for 200ms then stopping (idle rises past quiet window).
        Task {
            try? await Task.sleep(for: .milliseconds(220))
            idle.set(0.8)
        }

        let r = try await receipt(ctrl, adapter, "c_quiet", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(r.ok)
        let times = actTimes.get()
        XCTAssertEqual(times.count, 2, "must retry once after quiet window")
        let gapMS = Double(times[1] - times[0]) / 1_000_000.0
        XCTAssertGreaterThanOrEqual(gapMS, 180.0, "must wait for user quiet instead of retrying immediately; got \(gapMS)ms")

        // If the user keeps moving the mouse past the max backoff wait, back off without slamming a retry.
        let prevMax = LiveCompanionController.userActiveMaxWaitSeconds
        LiveCompanionController.userActiveMaxWaitSeconds = 0.2
        defer { LiveCompanionController.userActiveMaxWaitSeconds = prevMax }
        idle.set(0.05)
        queue.set([["effect": "refused", "code": "user_active", "reason": "human still moving mouse"]])
        let beforeCount = actTimes.get().count
        let rBusy = try await receipt(ctrl, adapter, "c_busy", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertFalse(rBusy.ok)
        XCTAssertEqual(rBusy.refusalCode, "user_active")
        XCTAssertEqual(actTimes.get().count, beforeCount + 1, "must not retry while the user is still actively moving the mouse")
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    // MARK: - 4: Clicks map through the display Terra looked at last

    @MainActor
    func testClicksMapThroughTheLastLookedDisplayIncludingRotatedAndNegativeOrigins() async throws {
        let portrait = CGRect(x: -1080, y: -600, width: 1080, height: 1920) // rotated, left of and above main
        let above = CGRect(x: 0, y: -1440, width: 2560, height: 1440)
        let w1 = Win(id: 10, pid: 101, title: "Main doc", rect: CGRect(x: 100, y: 100, width: 800, height: 600))
        let w2 = Win(id: 20, pid: 102, title: "Portrait doc", rect: CGRect(x: -1000, y: -400, width: 900, height: 1500))
        let w3 = Win(id: 30, pid: 103, title: "Top doc", rect: CGRect(x: 200, y: -1300, width: 1200, height: 800))
        let d = driver(displays: [display(1, Self.main, main: true), display(2, portrait), display(3, above)], windows: [w1, w2, w3])
        let (ctrl, adapter, _) = try await live(d)
        ctrl.displayDescriptorsOverride = [
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 1, bounds: ComputahRect(cgRect: Self.main), scale: 2, isMain: true), name: "Laptop"),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 2, bounds: ComputahRect(cgRect: portrait), scale: 2, isMain: false), name: "Portrait", rotationDegrees: 90),
            ComputahDisplayDescriptor(info: ComputahDisplayInfo(displayID: 3, bounds: ComputahRect(cgRect: above), scale: 2, isMain: false), name: "Top")
        ]
        // The user keeps working in the main display's app until a shortcut moves focus.
        let focus = TestBox<UInt32?>(101)
        ctrl.systemFocusedPID = { focus.get() }
        ctrl.systemFrontWindow = { pid in [w1, w2, w3].first { UInt32($0.pid) == pid }?.info }
        func target() -> (Double, Double) {
            let t = acts(d).last?.target
            return (t?["x"] as? Double ?? .nan, t?["y"] as? Double ?? .nan)
        }

        await startTask(ctrl, "Fill in the portrait doc", on: self.socket!)
        XCTAssertEqual(ctrl.shownDisplayID, 1)

        await call(ctrl, adapter, "look_portrait", "look", ["display": 2])
        await call(ctrl, adapter, "c_mid", "click", ["x": 0.5, "y": 0.5]) // (-540, 360)
        XCTAssertEqual(acts(d).last?.lease, "lease-20")
        XCTAssertEqual(target().0, 460, accuracy: 0.5)
        XCTAssertEqual(target().1, 760, accuracy: 0.5)
        // A background click doesn't move the user's focus, so Terra keeps seeing its work.
        XCTAssertEqual(ctrl.shownDisplayID, 2)

        await call(ctrl, adapter, "c_upper", "click", ["x": 0.2, "y": 0.2]) // (-864, -216)
        XCTAssertEqual(acts(d).last?.lease, "lease-20")
        XCTAssertEqual(target().0, 136, accuracy: 0.5)
        XCTAssertEqual(target().1, 184, accuracy: 0.5)

        await call(ctrl, adapter, "look_top", "look", ["display": 3])
        await call(ctrl, adapter, "c_top", "click", ["x": 0.25, "y": 0.5]) // (640, -720)
        XCTAssertEqual(acts(d).last?.lease, "lease-30")
        XCTAssertEqual(target().0, 440, accuracy: 0.5)
        XCTAssertEqual(target().1, 580, accuracy: 0.5)
        await call(ctrl, adapter, "t_top", "type", ["text": "Q4"])
        XCTAssertEqual(acts(d).last?.lease, "lease-30")
        XCTAssertEqual(ctrl.shownDisplayID, 3)
        XCTAssertFalse(acts(d).contains { $0.lease == "lease-10" }, "nothing lands in the user's app")

        // A system chord moves focus (here to the portrait doc), and the view follows it.
        let done = expectation(description: "chord")
        ctrl.onActionReceipt = { if $0.toolCallID == "k_search" { focus.set(102); done.fulfill() } }
        adapter.playReply("resp_k_search", [("k_search", "key", ["keys": "cmd+space"])])
        await fulfillment(of: [done], timeout: 3.0)
        _ = await waitUntil(3) { ctrl.shownDisplayID == 2 }
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    // MARK: - 5: Drawing during steering, and precise clears

    @MainActor
    func testDrawingSurvivesSteeringAndClearRemovesOnlyWhatIsNamed() async throws {
        let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let d = driver(displays: [display(1, Self.main, main: true), display(2, left)], windows: [])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Draw flowers", on: self.socket!)

        let flower: [String: Any] = ["shape": "circle", "points": [[0.2, 0.2], [0.3, 0.3]]]
        let stem: [String: Any] = ["shape": "line", "points": [[0.25, 0.3], [0.25, 0.6]]]
        let leaf: [String: Any] = ["shape": "arrow", "points": [[0.25, 0.45], [0.35, 0.4]]]
        adapter.playReply("resp_draw", [("ink_a", "ink", ["strokes": [flower, stem, leaf]])], complete: false)
        _ = await waitUntil(3) { !ctrl.renderSnapshot.strokes.isEmpty }
        ctrl.submitOrSteerPrompt("also draw a sun")
        _ = await waitUntil(3) { ws.sentJSONObjects().contains { ($0["type"] as? String) == "response.steer" } }
        XCTAssertEqual(ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.steer" }.count, 1)
        playPen(ctrl)
        let ids = { ctrl.renderSnapshot.strokes.map(\.id) }
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/1", "ink_a/2"])
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { !$0.isCancelled && $0.revealedCount == $0.samples.count })
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_draw\"}}")
        _ = await waitUntil(3) { answered(ws, "ink_a") }

        await call(ctrl, adapter, "look_left", "look", ["display": 2])
        await draw(ctrl, adapter, "ink_b", "ink", ["strokes": [["shape": "circle", "points": [[0.4, 0.4], [0.6, 0.6]]]]])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/1", "ink_a/2", "ink_b/0"]) // d1, d2, d3 on main; d4 on the left display

        await draw(ctrl, adapter, "clear_id", "clear", ["ids": ["d2"]])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2", "ink_b/0"])

        await draw(ctrl, adapter, "clear_bare", "clear", [:])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2", "ink_b/0"], "a bare clear removes nothing")
        XCTAssertTrue(output(ws, "clear_bare")?.contains("\"ok\":false") ?? false)

        await draw(ctrl, adapter, "clear_left", "clear", ["display": 2])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2"])

        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        playPen(ctrl)
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2"], "Stop keeps finished drawings")
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { !$0.isCancelled })

        await startTask(ctrl, "Clear everything", on: self.socket!)
        await draw(ctrl, adapter, "clear_all", "clear", ["all": true])
        XCTAssertTrue(ctrl.renderSnapshot.strokes.isEmpty && ctrl.renderSnapshot.labels.isEmpty)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    // MARK: - 6: Stop and takeover

    @MainActor
    func testStopAndTakeoverHaltEverythingWithNoSends() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        let point = Self.norm(400, 350, in: Self.main)
        // Each round starts right after the last halt; the quiet period after the person's input is
        // its own behaviour (and its own test), not this one's.
        ctrl.preferences.pointerQuietPeriodMS = 0
        ctrl.preferences.clickQuietPeriodMS = 0
        ctrl.preferences.keyboardQuietPeriodMS = 0

        for (i, reason) in [InterruptionReason.stopButton, .physicalClick, .physicalPointerMoved, .escapeKey].enumerated() {
            await startTask(ctrl, "Click Notes", on: self.socket!)
            let first = try await receipt(ctrl, adapter, "c_ok_\(i)", "click", point)
            XCTAssertTrue(first.ok, "\(reason): \(first.refusalCode ?? "") \(first.message ?? "")")

            // A click is already streaming when the user stops or takes over; its arguments land after.
            adapter.handleServerEventJSON("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_late_\(i)\"}}")
            adapter.handleServerEventJSON("{\"type\":\"response.output_item.added\",\"item\":{\"id\":\"it_\(i)\",\"type\":\"function_call\",\"call_id\":\"c_late_\(i)\",\"name\":\"click\"}}")
            let stops = { self.methods(d).filter { $0 == "stop" }.count }
            let released = stops()
            ctrl.triggerPhysicalTakeover(reason: reason)
            let (sent, acted) = (ws.sentJSONObjects().count, acts(d).count)
            adapter.handleServerEventJSON("{\"type\":\"response.function_call_arguments.done\",\"item_id\":\"it_\(i)\",\"arguments\":\"{\\\"x\\\":0.2,\\\"y\\\":0.3}\"}")
            adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_late_\(i)\"}}")
            // A complete click issued in the same instant as the halt never runs either.
            adapter.playReply("resp_same_\(i)", [("c_same_\(i)", "click", point)])
            ctrl.triggerPhysicalTakeover(reason: reason)
            try? await Task.sleep(nanoseconds: 200_000_000)

            XCTAssertEqual(acts(d).count, acted, "\(reason): no driver act after the halt")
            XCTAssertEqual(ws.sentJSONObjects().count, sent, "\(reason): nothing goes to Terra after the halt")
            XCTAssertEqual(ctrl.haltState, reason == .stopButton ? .stopped : .pausedByTakeover)
            XCTAssertFalse(ctrl.isSessionRunning)
            let letGo = await waitUntil { stops() > released }
            XCTAssertTrue(letGo, "\(reason): the lease is released")
        }
        XCTAssertEqual(labels.last, "Paused · You have control")
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    /// Events the driver posts carry its marker; the input monitor never treats them as the user.
    func testDriverStampedClicksAndKeysAreNotTakeovers() throws {
        let marker: Int64 = 0x434D_5054_4148_5359
        let click = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true))
        for event in [click, key] {
            XCTAssertFalse(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: event))))
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            XCTAssertTrue(PhysicalInputMonitor.isDriverEvent(try XCTUnwrap(NSEvent(cgEvent: event))))
        }
    }

    // MARK: - 8: Unverified input

    @MainActor
    func testUnverifiedInputCountsAsDoneAndIsNotRetried() async throws {
        let noop: [String: Any] = ["effect": "suspected_noop", "reason": "no visible change"]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes]) { _, _ in noop }
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Type in Notes", on: self.socket!)
        let observes = { self.methods(d).filter { $0 == "observe" }.count }

        for (id, name, args) in [("c_noop", "click", Self.norm(400, 350, in: Self.main)), ("t_noop", "type", ["text": "hello"] as [String: Any]),
                                 ("c_noop2", "click", Self.norm(400, 350, in: Self.main))] {
            let (o, n) = (observes(), acts(d).count)
            let r = try await receipt(ctrl, adapter, id, name, args)
            XCTAssertTrue(r.ok, id)
            XCTAssertEqual(r.effectKind, "suspected_noop")
            XCTAssertEqual(acts(d).count, n + 1, "\(id) is not retried")
            XCTAssertLessThanOrEqual(observes() - o, 1, "\(id) is not re-observed for a retry")
            XCTAssertTrue(output(ws, id)?.contains("\"ok\":true") ?? false, id)
        }
        XCTAssertEqual(acts(d).map(\.lease), ["lease-10", "lease-10", "lease-10"])
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    /// Typing at a point clicks it first; an unverified focus click still counts, so the text is typed.
    func testUnverifiedFocusClickStillTypes() async throws {
        let transport = MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let action = (((req["params"] as? [String: Any])?["kind"] as? [String: Any])?["action"] as? String) ?? ""
            var result: [String: Any] = ["snapshot_id": "snap-1", "lease_id": "lease-1", "generation": 1,
                                         "delivery_mode": "background", "effect": "confirmed", "evidence": [], "elapsed_ms": 1]
            if action == "click" { result["effect"] = "suspected_noop"; result["reason"] = "no focus change seen" }
            return [["type": "result", "request_id": reqID, "ok": true, "result": result]]
        }
        let client = ComputahProcessClient(transport: transport)
        let coord = LiveSessionCoordinator()
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 77, windowTitle: "Web form", windowBoundsCG: bounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 1080, targetBoundsCG: bounds, imagePixelSize: bounds.size),
            leaseID: "lease-1", leaseGeneration: 1, snapshotID: "snap-1", contentID: 1, computahElements: []
        )
        coord.registerObservation(obs)
        let prop = ValidatedActionProposal(
            commandID: "c-type", toolCallID: "t-type", kind: .text, sourceObservation: obs,
            payload: CommandPayload(points: [CGPoint(x: 0.5, y: 0.5)], text: "hi"),
            targetPointCG: CGPoint(x: 500, y: 400), approvedByReview: nil
        )
        let receipt = await client.execute(proposal: prop, liveObservation: obs, coordinator: coord)
        XCTAssertTrue(receipt.ok)
        let actions = transport.sentRequests.compactMap { (($0["params"] as? [String: Any])?["kind"] as? [String: Any])?["action"] as? String }
        XCTAssertEqual(actions, ["click", "type_text"], "the text really is typed, so typedTextCommitted is honest")
        XCTAssertEqual(receipt.typedTextCommitted, "hi")
        client.terminate()
    }

    // MARK: - Off-Space work window

    private static func element(_ id: Int, _ role: String, _ label: String, _ r: CGRect, verbs: [String] = ["click"],
                                flags: [String] = []) -> [String: Any] {
        ["element_id": id, "element_token": "el-\(id)-t", "role": role, "label": label, "bounds": rect(r), "verbs": verbs, "flags": flags]
    }

    /// The user swipes to another desktop while the agent works in Notes. Terra then sees Notes' own
    /// screenshot, the desk map says where it is, clicks become element actions on Notes (never the app
    /// now at those coordinates), everything stays in the background, and pointer-only actions are refused.
    @MainActor
    func testWorkWindowOnAnotherSpaceIsShownAndDrivenThroughItsElements() async throws {
        let notes = Self.notes
        let cover = Win(id: 20, pid: 102, title: "Mail", rect: notes.rect) // what the user sees there after the swipe
        let away = TestBox<Set<Int>>([])
        let elements = [10: [
            Self.element(1, "AXGroup", "Body", notes.rect),
            Self.element(2, "AXButton", "Reply", CGRect(x: 150, y: 150, width: 80, height: 30)),
            Self.element(3, "AXTextArea", "Note", CGRect(x: 150, y: 250, width: 400, height: 200), verbs: ["click", "type"]),
            Self.element(4, "AXScrollArea", "Scroller", CGRect(x: 120, y: 200, width: 560, height: 380), flags: ["scrollable"]),
        ]]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [notes, cover], offSpace: away, elements: elements,
                       effect: { _, n in n == 3 ? ["effect": "refused", "code": "background_unavailable", "reason": "needs focus"] : nil })
        let (ctrl, adapter, ws) = try await live(d)
        let displayShots = TestBox(0)
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))))
        ctrl.displayScreenshotProvider = { _ in displayShots.mutate { $0 += 1 }; return (jpeg, 1440, 900, .zero) }
        ctrl.systemWindowAt = { p in (away.get().isEmpty ? notes : cover).rect.contains(p) ? (away.get().isEmpty ? notes : cover).info : nil }
        ctrl.systemFocusedPID = { 102 }
        await startTask(ctrl, "Reply in Notes", on: self.socket!)

        // On screen: an ordinary point click makes Notes the work window.
        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(acts(d).last?.target?["kind"] as? String, "point")
        XCTAssertNil(ctrl.offSpaceWorkWindow)

        // The user swipes away. The next reply shows Notes itself, not the display.
        away.set([10])
        let shotsBefore = displayShots.get()
        await call(ctrl, adapter, "k_save", "key", ["keys": "cmd+s"])
        XCTAssertEqual(acts(d).last?.lease, "lease-10", "keys keep going to the work window")
        let shown = try XCTUnwrap(ctrl.coordinator.latestObservation)
        XCTAssertTrue(shown.snapshotID.hasPrefix(LiveCompanionController.offSpacePrefix))
        XCTAssertEqual(shown.windowID, 10)
        XCTAssertEqual(shown.transform.targetBoundsCG, notes.rect)
        XCTAssertEqual(displayShots.get(), shotsBefore, "the display isn't captured while working off-Space")
        XCTAssertEqual(ctrl.offSpaceWorkWindow?.windowID, 10)
        XCTAssertTrue(shown.desktopContext?.contains("on another desktop") ?? false, shown.desktopContext ?? "")
        let shotObserve = d.sentRequests.last { ($0["method"] as? String) == "observe" }?["params"] as? [String: Any]
        XCTAssertEqual(shotObserve?["include_screenshot"] as? Bool, true)

        // A click on Reply presses that element in Notes, though Mail is at those coordinates now. The
        // driver asks for focus; off-Space the app never takes the foreground (that would switch desktops).
        let send = try await receipt(ctrl, adapter, "c_send", "click", Self.norm(190, 165, in: notes.rect))
        XCTAssertFalse(send.ok)
        XCTAssertEqual(send.refusalCode, "background_unavailable")
        let a = try XCTUnwrap(acts(d).last)
        XCTAssertEqual(a.lease, "lease-10")
        XCTAssertEqual(a.target?["kind"] as? String, "element")
        XCTAssertEqual((a.target?["element_id"] as? NSNumber)?.intValue, 2)
        XCTAssertFalse(methods(d).contains("foreground"))

        // A click on the text area picks the field, not the group around it; scrolling picks the scroller.
        try await receipt(ctrl, adapter, "c_field", "click", Self.norm(300, 300, in: notes.rect))
        XCTAssertEqual((acts(d).last?.target?["element_id"] as? NSNumber)?.intValue, 3)
        try await receipt(ctrl, adapter, "s_down", "scroll", Self.norm(300, 300, in: notes.rect).merging(["direction": "down"]) { $1 })
        XCTAssertEqual(acts(d).last?.action, "scroll")
        XCTAssertEqual((acts(d).last?.target?["element_id"] as? NSNumber)?.intValue, 4)
        try await receipt(ctrl, adapter, "t_reply", "type", ["text": "Thanks"])
        XCTAssertEqual(acts(d).last?.lease, "lease-10")
        XCTAssertTrue(acts(d).allSatisfy { $0.mode == "background" })
        XCTAssertFalse(acts(d).contains { $0.lease == "lease-20" }, "nothing lands in the app on the user's desktop")

        // Pointer-only actions and empty spots are refused with a clear reason and send nothing.
        let n = acts(d).count
        let drag = try await receipt(ctrl, adapter, "d_x", "drag", Self.norm(200, 200, in: notes.rect).merging(["to_x": 0.9, "to_y": 0.9]) { $1 })
        XCTAssertEqual(drag.refusalCode, "off_space")
        XCTAssertTrue(output(ws, "d_x")?.contains("another desktop") ?? false)
        XCTAssertEqual(acts(d).count, n)

        // look(display) shows the display again until the next click.
        await call(ctrl, adapter, "look_main", "look", ["display": 1])
        XCTAssertFalse(ctrl.coordinator.latestObservation?.snapshotID.hasPrefix(LiveCompanionController.offSpacePrefix) ?? true)
        XCTAssertNil(ctrl.offSpaceWorkWindow)

        // Back on screen: clicks map through the display again.
        away.set([])
        try await receipt(ctrl, adapter, "c_back", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(acts(d).last?.target?["kind"] as? String, "point")

        // A drag that never says where to let go would be a click where it starts.
        let sent = acts(d).count, nowhere = try await receipt(ctrl, adapter, "d_nowhere", "drag", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(nowhere.refusalCode, "no_end_point")
        XCTAssertEqual(acts(d).count, sent)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testOffSpaceClickOnNoControlIsRefused() async throws {
        let away = TestBox<Set<Int>>([])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes], offSpace: away,
                       elements: [10: [Self.element(2, "AXButton", "Reply", CGRect(x: 150, y: 150, width: 80, height: 30))]])
        let (ctrl, adapter, _) = try await live(d)
        ctrl.systemWindowAt = { p in away.get().isEmpty && Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await startTask(ctrl, "Work in Notes", on: self.socket!)
        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        away.set([10])
        await call(ctrl, adapter, "k_esc", "key", ["keys": "escape"])
        let n = acts(d).count
        let miss = try await receipt(ctrl, adapter, "c_miss", "click", Self.norm(600, 500, in: Self.notes.rect))
        XCTAssertEqual(miss.refusalCode, "off_space")
        XCTAssertEqual(acts(d).count, n)
        await ctrl.stopLiveSession()
    }

    func testOffSpaceElementPrefersControlsThenTheSmallest() {
        func el(_ id: UInt32, _ role: String, _ r: CGRect, verbs: [String] = ["click"], flags: [String] = []) -> ComputahElementSummary {
            ComputahElementSummary(elementID: id, elementToken: "el-\(id)-t", role: role, label: "", bounds: ComputahRect(cgRect: r), flags: flags, verbs: verbs)
        }
        let all = [
            el(1, "AXGroup", CGRect(x: 0, y: 0, width: 100, height: 100)),
            el(2, "AXStaticText", CGRect(x: 10, y: 10, width: 20, height: 10)),
            el(3, "AXLink", CGRect(x: 5, y: 5, width: 60, height: 30)),
            el(4, "AXButton", CGRect(x: 0, y: 0, width: 90, height: 90), verbs: []),
            el(5, "AXScrollArea", CGRect(x: 0, y: 0, width: 100, height: 100), verbs: [], flags: ["scrollable"]),
        ]
        let at = CGPoint(x: 15, y: 15)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: at, kind: .click, in: all)?.elementID, 3)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: CGPoint(x: 95, y: 95), kind: .click, in: all)?.elementID, 1)
        XCTAssertEqual(LiveCompanionController.offSpaceElement(at: at, kind: .scroll, in: all)?.elementID, 5)
        XCTAssertNil(LiveCompanionController.offSpaceElement(at: CGPoint(x: 500, y: 500), kind: .click, in: all))
        XCTAssertNil(LiveCompanionController.offSpaceElement(at: at, kind: .drag, in: all))
        XCTAssertEqual(LiveCompanionController.imageData(fromDataURL: "data:image/jpeg;base64,AAEC"), Data([0, 1, 2]))
        XCTAssertTrue(LiveCompanionController.offSpaceLine(app: "Notes", title: "Draft").contains("Notes — \"Draft\" on another desktop"))
    }

    // MARK: - Voice latency: preload, end of speech, native audio

    private func generateFalse(_ ws: MockLiveWebSocketTransport) -> [[String: Any]] {
        ws.sentJSONObjects().filter { ($0["generate"] as? Bool) == false && !(($0["input"] as? [[String: Any]]) ?? []).isEmpty }
    }

    private func turns(_ ws: MockLiveWebSocketTransport) -> [[String: Any]] {
        ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.create" && $0["generate"] == nil }
    }

    private static func contentTypes(_ payload: [String: Any]) -> [String] {
        (((payload["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String }
    }

    /// Feeds `ms` of a voiced tone or of silence through the mic pipeline in 20 ms chunks.
    @MainActor
    private func speak(_ ctrl: LiveCompanionController, ms: Int, voiced: Bool) async {
        for k in 0..<(ms / 20) {
            let samples = (0..<480).map { i in voiced ? Float(0.3 * sin(2 * Double.pi * 220 * Double(k * 480 + i) / 24_000)) : 0 }
            ctrl.audioPipeline.ingestFloatSamples(samples)
            await Task.yield()
        }
    }

    @MainActor
    func testTypingPreloadsTheScreenAndTheTurnSendsOnlyTheWords() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }

        ctrl.promptText = "C"
        let preloaded = await waitUntil { self.generateFalse(ws).count == 1 }
        XCTAssertTrue(preloaded, "the first character sends the screen ahead")
        XCTAssertEqual(Self.contentTypes(generateFalse(ws)[0]), ["input_text", "input_image"])
        ctrl.promptText = "Click Notes"
        XCTAssertEqual(generateFalse(ws).count, 1, "only the first character preloads")
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_pre"]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "resp_pre", "output": []]])

        ctrl.submitOrSteerPrompt()
        let sent = await waitUntil { !self.turns(ws).isEmpty }
        XCTAssertTrue(sent)
        let turn = try XCTUnwrap(turns(ws).first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text"], "the screen went ahead; the turn is just the words")
        XCTAssertEqual(ctrl.timeline.preload, "hit")

        let r = try await receipt(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(r.ok, "actions are grounded on the preloaded screenshot")
        XCTAssertEqual(acts(d).map(\.action), ["click"])
        XCTAssertNotNil(ctrl.timeline.firstToolCallNS)
        XCTAssertNotNil(ctrl.timeline.firstActionDoneNS)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTypingOnAChangedScreenSendsTheNewScreenshotWithTheWords() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let shots = TestBox<Data?>(nil)
        let (ctrl, _, ws) = try await live(d, shots: shots)
        ctrl.promptText = "C"
        _ = await waitUntil { self.generateFalse(ws).count == 1 }
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_pre"]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "resp_pre", "output": []]])
        shots.set(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40, seed: 200).flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0) })

        ctrl.submitOrSteerPrompt("Click Notes")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let turn = try XCTUnwrap(turns(ws).first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text", "input_image"])
        XCTAssertEqual(ctrl.timeline.preload, "miss")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSpeechOnsetPreloadsAndTheFinalTranscriptGoesAloneWithTimings() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, _, ws) = try await live(d)
        await speak(ctrl, ms: 400, voiced: true)
        let preloaded = await waitUntil { self.generateFalse(ws).count == 1 }
        XCTAssertTrue(preloaded, "speech onset sends the screen ahead")
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_pre"]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "resp_pre", "output": []]])
        await speak(ctrl, ms: VoiceActivityMeter.defaultEndSilenceMS + 120, voiced: false)
        let ended = await waitUntil { ctrl.timeline.speechEndNS != nil }
        XCTAssertTrue(ended)
        XCTAssertEqual(ctrl.timeline.endpointMS, VoiceActivityMeter.defaultEndSilenceMS)
        _ = await waitUntil { ctrl.timeline.preload == "hit" }
        XCTAssertEqual(generateFalse(ws).count, 1, "an unchanged screen is not sent again")

        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "u1", text: "click notes", words: [], isFinal: true,
                                                       speechOnsetNS: 0, completedNS: LiveClock.monotonicNanoseconds()))
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let turn = try XCTUnwrap(turns(ws).first)
        XCTAssertEqual(turn["previous_response_id"] as? String, "resp_pre")
        XCTAssertEqual(Self.contentTypes(turn), ["input_text"])
        XCTAssertNotNil(ctrl.timeline.finalTranscriptNS)
        XCTAssertEqual(ctrl.timeline.mode, "transcribe")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testNativeVoiceTurnRunsThroughTheSameExecutor() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d, config: .realtimeNative)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        XCTAssertNotNil(ctrl.nativeAdapter)

        await speak(ctrl, ms: 400, voiced: true)
        await speak(ctrl, ms: VoiceActivityMeter.defaultEndSilenceMS + 120, voiced: false)
        let committed = await waitUntil { ws.sentJSONObjects().contains { ($0["type"] as? String) == "response.create" } }
        XCTAssertTrue(committed)
        let types = ws.sentJSONObjects().compactMap { $0["type"] as? String }
        XCTAssertEqual(types.first, "session.update")
        let screenAt = try XCTUnwrap(types.firstIndex(of: "conversation.item.create"))
        let firstAudio = try XCTUnwrap(types.firstIndex(of: "input_audio_buffer.append"))
        let commit = try XCTUnwrap(types.firstIndex(of: "input_audio_buffer.commit"))
        XCTAssertLessThan(firstAudio, commit)
        XCTAssertLessThan(screenAt, commit, "the screenshot is in the conversation before the audio is committed")
        XCTAssertEqual(types.last, "response.create")
        XCTAssertTrue(ctrl.isSessionRunning)

        let receiptBox = TestBox<ComputahActionReceipt?>(nil)
        ctrl.onActionReceipt = { receiptBox.set($0) }
        let p = Self.norm(400, 350, in: Self.main)
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_rt"]])
        ws.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "it1", "type": "function_call", "call_id": "call_rt", "name": "click"]])
        ws.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "it1", "call_id": "call_rt",
                             "arguments": String(data: try JSONSerialization.data(withJSONObject: p), encoding: .utf8)!])
        ws.pushIncomingJSON(["type": "response.done", "response": ["id": "resp_rt", "status": "completed", "output": [["type": "function_call"]]]])
        let acted = await waitUntil(3) { receiptBox.get() != nil }
        XCTAssertTrue(acted)
        XCTAssertEqual(receiptBox.get()?.ok, true)
        XCTAssertEqual(acts(d).map(\.action), ["click"])
        XCTAssertEqual(acts(d).first?.lease, "lease-10")
        let answered = await waitUntil {
            ws.sentJSONObjects().contains { (($0["item"] as? [String: Any])?["call_id"] as? String) == "call_rt" }
        }
        XCTAssertTrue(answered, "the receipt goes back as a function_call_output item")
        XCTAssertNotNil(ctrl.timeline.firstActionDoneNS)
        XCTAssertEqual(ctrl.timeline.mode, "native")
        _ = adapter
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testEachStepIsTimedFromActionToTheModelsNextCall() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Click Notes")
        _ = await waitUntil { !self.turns(ws).isEmpty }

        let r = try await receipt(ctrl, adapter, "c1", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(r.ok)
        let sent = await waitUntil { ctrl.pendingStep?.sentNS != nil }
        XCTAssertTrue(sent, "the step is stamped when its output goes out")
        let step = try XCTUnwrap(ctrl.pendingStep)
        XCTAssertEqual(step.kind, "click")
        XCTAssertNotNil(step.capturedNS)
        XCTAssertGreaterThan(step.jpegBytes ?? 0, 0)
        XCTAssertGreaterThanOrEqual(step.capturedNS ?? 0, step.doneNS + 25_000_000, "capture follows the post-action settle")

        adapter.playReply("resp_next", [("c2", "move", ["x": 0.5, "y": 0.5])])
        let logged = await waitUntil { ctrl.pendingStep == nil }
        XCTAssertTrue(logged, "the model's next call closes the step")
        await ctrl.stopLiveSession()
    }

    /// Output items for `callID` across everything sent: (text, has a screenshot).
    private func outputItem(_ ws: MockLiveWebSocketTransport, _ callID: String) -> (text: String, image: Bool)? {
        for msg in ws.sentJSONObjects() {
            for item in (msg["input"] as? [[String: Any]]) ?? [] where (item["call_id"] as? String) == callID {
                if let s = item["output"] as? String { return (s, false) }
                let parts = (item["output"] as? [[String: Any]]) ?? []
                return (parts.first?["text"] as? String ?? "", parts.contains { ($0["type"] as? String) == "input_image" })
            }
        }
        return nil
    }

    @MainActor
    func testAReplyWithSeveralActionsRunsThemInOrderWithOneScreenshotAtTheEnd() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        let shots = TestBox(0)
        let provider = ctrl.displayScreenshotProvider
        ctrl.displayScreenshotProvider = { id in shots.mutate { $0 += 1 }; return try await provider!(id) }
        ctrl.submitOrSteerPrompt("Search notes for milk")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let before = shots.get()

        adapter.playReply("resp_batch", [("c1", "click", Self.norm(400, 350, in: Self.main)),
                                         ("t1", "type", ["text": "milk"]),
                                         ("k1", "key", ["keys": "return"]),
                                         ("m1", "move", ["x": 0.5, "y": 0.5])])
        let answered = await waitUntil(3) { self.outputItem(ws, "k1") != nil }
        XCTAssertTrue(answered, "all outputs go back together")
        XCTAssertEqual(acts(d).map(\.action), ["click", "type_text", "press_key"], "in the order issued")
        XCTAssertEqual(shots.get() - before, 1, "one capture for the whole reply")
        XCTAssertEqual(outputItem(ws, "c1")?.image, false)
        XCTAssertEqual(outputItem(ws, "t1")?.image, false)
        XCTAssertEqual(outputItem(ws, "k1")?.image, true, "the last action carries the screenshot")
        XCTAssertEqual(ctrl.pendingStep?.actions, 3)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAFailedActionSkipsTheRestOfItsReply() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins,
                       effect: { _, _ in ["effect": "refused", "code": "no_such_element", "reason": "nothing there"] })
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Search notes for milk")
        _ = await waitUntil { !self.turns(ws).isEmpty }

        adapter.playReply("resp_batch", [("c1", "click", Self.norm(400, 350, in: Self.main)),
                                         ("t1", "type", ["text": "milk"]),
                                         ("k1", "key", ["keys": "return"])])
        let answered = await waitUntil(3) { self.outputItem(ws, "k1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(Set(acts(d).map(\.action)), ["click"], "nothing is typed after the click failed")
        XCTAssertEqual(outputItem(ws, "c1")?.image, true, "the failure carries the screenshot")
        XCTAssertTrue(outputItem(ws, "t1")?.text.contains("skipped") == true)
        XCTAssertTrue(outputItem(ws, "k1")?.text.contains("skipped") == true)
        await ctrl.stopLiveSession()
    }

    // MARK: - Scripts

    /// A screen with a dark box wherever `boxes` says, so a moved control changes the pixels under it.
    private static func screen(_ boxes: [CGRect]) -> Data {
        let ctx = CGContext(data: nil, width: 1440, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.95, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1440, height: 900))
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        for b in boxes { ctx.fill(CGRect(x: b.minX, y: 900 - b.maxY, width: b.width, height: b.height)) }
        return FrameChangeDetector.encodeJPEG(cgImage: ctx.makeImage()!)!
    }
    private static let page = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private static let window = Win(id: 10, pid: 101, title: "Shop", rect: page)

    private static func controls(_ all: [(role: String, name: String, frame: CGRect)]) -> @Sendable (UInt32, CGPoint) -> ControlUnderPoint? {
        { _, p in
            all.first { $0.frame.contains(p) }.map { ControlUnderPoint(role: $0.role, name: $0.name, frame: $0.frame, isControl: true) }
                ?? ControlUnderPoint(role: "AXGroup", name: "", frame: page, isControl: false)
        }
    }

    @MainActor
    private func scripted(screen: TestBox<Data>,
                          effect: (@Sendable (String, Int) -> [String: Any]?)? = nil) async throws
        -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport, MockComputahNDJSONTransport) {
        let d = driver(displays: [display(1, Self.page, main: true)], windows: [Self.window], effect: effect)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.displayScreenshotProvider = { _ in (screen.get(), 1440, 900, Self.page) }
        ctrl.systemWindowAt = { _ in Self.window.info }
        await startTask(ctrl, "Fill in the form", on: ws)
        return (ctrl, adapter, ws, d)
    }

    @MainActor
    func testAScriptRunsLineByLineAsItIsWrittenAndIsAnsweredOnce() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        let told = self.turns(ws).last.map { "\($0)" } ?? ""
        XCTAssertTrue(told.contains("Screenshot: 1440 x 900 pixels."), "pixels mean nothing without the size")
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"id":"i","type":"function_call","call_id":"s1","name":"act"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.delta","item_id":"i","delta":"{\"script\":\"fill 360 225 Ada\\nkey ta"}"#)
        // The reply is still being written.
        let early = await waitUntil(3) { self.acts(d).contains { $0.action == "type_text" } }
        XCTAssertTrue(early, "the first line runs before the model has finished the second")
        XCTAssertNil(outputItem(ws, "s1"))
        let args = #"{"script":"fill 360 225 Ada\nkey tab\ntype ada@x.org"}"#
        adapter.handleServerEventJSON(String(data: try JSONSerialization.data(withJSONObject:
            ["type": "response.function_call_arguments.done", "item_id": "i", "arguments": args]), encoding: .utf8)!)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"r"}}"#)
        let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(acts(d).map(\.action), ["click", "type_text", "press_key", "type_text"], "each line once, in order")
        XCTAssertEqual((acts(d).first?.target?["x"] as? NSNumber)?.doubleValue ?? 0, 360, accuracy: 0.6, "pixels, not fractions")
        XCTAssertEqual((acts(d).first?.target?["y"] as? NSNumber)?.doubleValue ?? 0, 225, accuracy: 0.6)
        let out = try XCTUnwrap(outputItem(ws, "s1"))
        XCTAssertTrue(out.image, "one answer, with the screen as it is now")
        XCTAssertEqual(out.text.components(separatedBy: "\n").filter { $0.contains("\"ok\":true") }.count, 3)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAScriptWithNothingToDoIsAnsweredInsteadOfLeftWaiting() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        adapter.playReply("r", [("s1", "act", ["script": "I would click the button"])])
        let answered = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertTrue(outputItem(ws, "s1")?.text.contains("is no action") == true)
        XCTAssertTrue(acts(d).isEmpty)
        await ctrl.stopLiveSession()
    }

    /// The first click moves the toolbar. The second was aimed at where its button used to be.
    @MainActor
    func testALaterClickIsNotSentOnceItsTargetHasMoved() async throws {
        let first = CGRect(x: 200, y: 200, width: 90, height: 40), second = CGRect(x: 500, y: 200, width: 90, height: 40)
        for moves in [true, false] {
            let screen = TestBox(Self.screen([first, second]))
            let (ctrl, adapter, ws, d) = try await scripted(screen: screen) { _, n in
                if n == 1 { screen.set(Self.screen(moves ? [first, second.offsetBy(dx: 160, dy: 0)] : [first, second, CGRect(x: 900, y: 600, width: 90, height: 40)])) }
                return nil
            }
            adapter.playReply("r", [("s1", "act", ["script": "click 245 220\nclick 545 220\ntype hello"])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            let text = outputItem(ws, "s1")?.text ?? ""
            if moves {
                XCTAssertEqual(acts(d).map(\.action), ["click"], "nothing lands on whatever is there now")
                XCTAssertTrue(text.contains("screen_moved_on") && text.contains("skipped"), text)
                XCTAssertTrue(outputItem(ws, "s1")?.image == true)
            } else {
                XCTAssertEqual(acts(d).map(\.action), ["click", "click", "type_text"], "a change elsewhere doesn't stop it")
            }
            await ctrl.stopLiveSession()
        }
    }

    private final class MenuItem {
        let name: String, enabled: Bool, inside: [MenuItem]
        init(_ name: String, _ inside: [MenuItem] = [], enabled: Bool = true) { (self.name, self.inside, self.enabled) = (name, inside, enabled) }
    }

    func testAMenuPathIsFollowedByNameAndNothingFinalHappensUnasked() {
        let bar = MenuItem("bar", [MenuItem("File", [MenuItem("Export To", [MenuItem("PDF…")]), MenuItem("Close"), MenuItem("Print…", enabled: false), MenuItem("Move to Trash")]),
                                    MenuItem("Safari", [MenuItem("Safari’dan Çık")])])
        func run(_ path: String..., reviewed: Bool = false) -> (MenuCommand.Outcome, [String]) {
            var pressed: [String] = []
            let outcome = MenuCommand.follow(path, from: bar, reviewed: reviewed, items: { $0.inside.map { ($0.name, $0.enabled, $0) } },
                                             shortcut: { $0.name.hasSuffix("Çık") ? "cmd+q" : nil }, press: { pressed.append($0.name); return true })
            return (outcome, pressed)
        }
        XCTAssertTrue(run("file", "export to", "pdf") == (.done, ["PDF…"]))
        XCTAssertTrue(run("File", "Export To") == (.missing("", after: ["File", "Export To"], found: ["PDF…"]), []), "halfway tells what is there")
        XCTAssertTrue(run("File", "Import") == (.missing("Import", after: ["File"], found: ["Export To", "Close", "Print…", "Move to Trash"]), []))
        XCTAssertTrue(run("File", "Print") == (.disabled("Print…"), []))
        for name in ["Close", "Move to Trash"] { XCTAssertTrue(run("File", name) == (.needsReview(name), []), name) }
        XCTAssertTrue(run("Safari", "Safari’dan Çık") == (.needsReview("Safari’dan Çık"), []), "a shortcut says it in every language")
        XCTAssertTrue(run("File", "Close", reviewed: true) == (.done, ["Close"]), "the person said yes")
        XCTAssertEqual(MenuCommand.shortcut(key: "Q", code: nil, modifiers: 0), "cmd+q")
        XCTAssertEqual(MenuCommand.shortcut(key: "", code: 51, modifiers: 1), "cmd+shift+backspace")
        XCTAssertNil(MenuCommand.shortcut(key: "D", code: nil, modifiers: 1), "Send in Mail, Desktop in Finder")
        XCTAssertNil(MenuCommand.shortcut(key: "W", code: nil, modifiers: 8), "not with ⌘")
        XCTAssertTrue(MenuCommand.wasSent(.cannotComplete), "a dialog keeps the app from answering; pressing again would open two")
        XCTAssertFalse(MenuCommand.wasSent(.actionUnsupported))
    }

    /// An app just opened, or one whose window was minimized, is still the one meant, not whatever else is open.
    @MainActor
    func testMenuCommandsAndMovesNeverReachAnotherApp() async throws {
        let mail = Win(id: 55, pid: 555, title: "Mail", rect: Self.page), away = TestBox<Set<Int>>([55])
        let d = driver(displays: [display(1, Self.page, main: true)], windows: [Self.window, mail], offSpace: away)
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Tidy up", on: ws)
        let asked = TestBox<[UInt32]>([]), moved = TestBox<[String]>([])
        ctrl.runMenu = { _, pid, _, _ in asked.mutate { $0.append(pid) }; return .done }
        ctrl.placeWindow = { window, _ in moved.mutate { $0.append(window.title) }; return true }
        func run(_ id: String, _ line: String) async {
            adapter.playReply("r\(id)", [(id, "act", ["script": line])])
            let answered = await waitUntil(4) { self.outputItem(ws, id) != nil }
            XCTAssertTrue(answered, id)
        }
        ctrl.frontAppPID = { 555 }
        await run("m1", "menu File > New")
        await run("w1", "window left")
        XCTAssertEqual(asked.get(), [555], "in front, without a window here")
        XCTAssertEqual(moved.get(), [], "the other app's window stays where it is")
        // A password manager: the driver doesn't list it.
        ctrl.frontAppPID = { 777 }
        await run("m2", "menu Item > Copy Password")
        XCTAssertEqual(asked.get(), [555])
        XCTAssertTrue(outputItem(ws, "m2")?.text.contains("no_app") == true)
        // The work was in Shop. Its window went away; the person is in Mail.
        away.set([10])
        ctrl.frontAppPID = { 555 }
        ctrl.keyboardTarget = ComputahWindowInfo(windowID: 11, pid: 101, title: "Closed", bounds: ComputahRect(cgRect: Self.page))
        await run("m3", "menu File > New")
        XCTAssertEqual(asked.get(), [555, 101])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAMenuCommandThatClosesRunsAfterAYes() async throws {
        let (ctrl, adapter, ws, _) = try await scripted(screen: TestBox(Self.screen([])))
        let runs = TestBox<[String]>([])
        ctrl.runMenu = { path, _, reviewed, _ in runs.mutate { $0.append("\(path.joined(separator: "/")) \(reviewed)") }; return reviewed ? .done : .needsReview("Close") }
        adapter.playReply("r1", [("s1", "act", ["script": "click 360 225\nmenu File > Close"])])
        let told = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(told)
        XCTAssertTrue(outputItem(ws, "s1")?.text.contains("needs_review") == true)
        adapter.playReply("r2", [("s2", "act", ["script": "menu File > Close ! closes the draft"])])
        let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(ctrl.pendingReview?.title, "File > Close")
        XCTAssertEqual(ctrl.pendingReview?.summary, "closes the draft")
        XCTAssertEqual(runs.get(), ["File/Close false"], "nothing before the yes")
        ctrl.approvePendingReview()
        let closed = await waitUntil(3) { runs.get().last == "File/Close true" }
        XCTAssertTrue(closed)
        await ctrl.stopLiveSession()
    }

    /// A card waits. Whatever the person does meanwhile, their yes was about the app and the window it asked about.
    @MainActor
    func testAYesToAMenuCommandIsOnlyForWhatItAskedAbout() async throws {
        for change in ["app", "content", "video", "nothing"] {
            let screen = TestBox(Self.screen([])), frames = TestBox(0)
            let (ctrl, adapter, ws, _) = try await scripted(screen: screen)
            let runs = TestBox(0), front = TestBox<UInt32>(101)
            ctrl.frontAppPID = { front.get() }
            ctrl.runMenu = { _, _, _, _ in runs.mutate { $0 += 1 }; return .done }
            adapter.playReply("r", [("s", "act", ["script": "menu File > Close ! closes the draft"])])
            let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            XCTAssertTrue(asked)
            if change == "app" { front.set(555) }
            // Moving by itself is no change to what they said yes to.
            if change == "video" {
                ctrl.displayScreenshotProvider = { _ in
                    let n = frames.mutate { n -> Int in n += 1; return n }
                    return (Self.screen([CGRect(x: 300 + 60 * (n % 5), y: 200, width: 100, height: 90)]), 1440, 900, Self.page)
                }
            }
            if change == "content" { screen.set(Self.screen([CGRect(x: 200, y: 200, width: 500, height: 400)])) }
            ctrl.approvePendingReview()
            let answered = await waitUntil(5) { self.outputItem(ws, "s") != nil }
            XCTAssertTrue(answered)
            let goesAhead = ["nothing", "video"].contains(change)
            XCTAssertEqual(runs.get(), goesAhead ? 1 : 0, change)
            XCTAssertEqual(outputItem(ws, "s")?.text.contains("target_moved_or_content_changed"), !goesAhead, change)
            await ctrl.stopLiveSession()
        }
    }

    /// A dropdown's list or a right click's menu hangs over everything and is no window. Its items are pressed all the same.
    @MainActor
    func testAnItemOfAnOpenMenuIsPressedUnlessItIsAnotherAppsOrNeedsAYes() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        let pressed = TestBox<[String]>([]), item = TestBox<OpenMenuItem?>(nil)
        ctrl.openMenuItem = { _ in item.get() }
        func menu(_ name: String, enabled: Bool = true, shortcut: String? = nil, apple: Bool = false, pid: UInt32 = 101) {
            item.set(OpenMenuItem(name: name, isEnabled: enabled, shortcut: shortcut, isInAppleMenu: apple, pid: pid, press: { pressed.mutate { $0.append(name) }; return true }))
        }
        // Each a little further down: the same click over and over is refused for that alone.
        var y = 200
        func click(_ id: String) async -> String {
            y += 40
            adapter.playReply("r\(id)", [(id, "act", ["script": "click 640 \(y)"])])
            _ = await waitUntil(4) { self.outputItem(ws, id) != nil }
            return outputItem(ws, id)?.text ?? ""
        }
        _ = await click("first")
        XCTAssertEqual(acts(d).count, 1, "no menu: an ordinary click")
        menu("Desktop")
        let desktop = await click("a")
        XCTAssertTrue(desktop.contains("\"ok\":true"), desktop)
        XCTAssertEqual(pressed.get(), ["Desktop"])
        XCTAssertEqual(acts(d).count, 1, "nothing is clicked under it")
        for (n, (name, enabled, shortcut, pid, code)) in ([("Move to Trash", true, nil, 101, "needs_review"), ("Uygulamadan Çık", true, "cmd+q", 101, "needs_review"),
                                                          ("Paste", false, nil, 101, "menu_disabled"), ("New", true, nil, 555, "menu_open")] as [(String, Bool, String?, UInt32, String)]).enumerated() {
            menu(name, enabled: enabled, shortcut: shortcut, pid: pid)
            let told = await click("n\(n)")
            XCTAssertTrue(told.contains(code), told)
        }
        XCTAssertEqual(pressed.get(), ["Desktop"])
        menu("Restart…", apple: true)
        let restart = await click("apple")
        XCTAssertTrue(restart.contains("menu_open"), restart)
        // Before any work the app in front counts, unless the driver may not touch it: a password manager.
        let work = ctrl.keyboardTarget
        ctrl.keyboardTarget = nil
        ctrl.frontAppPID = { 777 }
        menu("Copy Password", pid: 777)
        let secret = await click("secret")
        XCTAssertTrue(secret.contains("menu_open"), secret)
        ctrl.keyboardTarget = work
        XCTAssertEqual(pressed.get(), ["Desktop"])
        // Asked and approved, it goes, but not if another item is there by then.
        for (n, now) in ["Move to Trash", "Delete Immediately"].enumerated() {
            menu("Move to Trash")
            adapter.playReply("y\(n)", [("y\(n)", "click", ["x": 640.0 / 1440, "y": Double(700 + 60 * n) / 900, "review": "Move draft.txt to the Trash"])])
            let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            XCTAssertTrue(asked)
            menu(now)
            ctrl.approvePendingReview()
            _ = await waitUntil(4) { self.outputItem(ws, "y\(n)") != nil }
            XCTAssertEqual(outputItem(ws, "y\(n)")?.text.contains("The menu closed or changed"), n == 1)
        }
        XCTAssertEqual(pressed.get(), ["Desktop", "Move to Trash"])
        await ctrl.stopLiveSession()
    }

    /// The folder box of a Save panel slides in. A path typed before it is there becomes part of the file's name.
    @MainActor
    func testWhatIsTypedAfterOpeningAPanelWaitsForItsField() async throws {
        for opens in [true, false] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
            let field = TestBox(ControlUnderPoint(role: "AXTextField", name: "Save As", frame: .zero, isControl: true, value: "Untitled")), typedInto = TestBox<[String]>([])
            ctrl.keyboardTarget = Self.window.info
            ctrl.focusedField = { _ in field.get() }
            var openedAt: Date?
            adapter.playReply("r", [("s", "act", ["script": "key cmd+shift+g\ntype ~/Desktop"])])
            let began = Date()
            let answered = await waitUntil(4) {
                if opens, openedAt == nil, self.acts(d).count == 1 {
                    openedAt = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { field.set(ControlUnderPoint(role: "AXTextField", name: "Go to", frame: .zero, isControl: true)) }
                }
                if self.acts(d).count == 2, typedInto.get().isEmpty { typedInto.set([field.get().name]) }
                return self.outputItem(ws, "s") != nil
            }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).map(\.action), ["press_key", "type_text"])
            if opens { XCTAssertEqual(typedInto.get(), ["Go to"]) } else { XCTAssertLessThan(Date().timeIntervalSince(began), 3, "nothing opened: it goes on") }
            await ctrl.stopLiveSession()
        }
    }

    /// Tab said yes, and the driver takes no front so soon after a key. What was approved still happens, once.
    @MainActor
    func testTheKeyThatSaysYesDoesNotStandInTheWay() async throws {
        for (busy, goes) in [(3, true), (1_000, false)] {
            let typing = TestBox(busy)
            let d = driver(displays: [display(1, Self.page, main: true)], windows: [Self.window], typing: typing) { _, n in
                n == 1 ? ["effect": "refused", "code": "background_unavailable", "reason": "only takes clicks in the foreground"] : nil
            }
            let (ctrl, adapter, ws) = try await live(d)
            ctrl.displayScreenshotProvider = { _ in (Self.screen([]), 1440, 900, Self.page) }
            ctrl.systemWindowAt = { _ in Self.window.info }
            await startTask(ctrl, "Save it", on: ws)
            adapter.playReply("r", [("s", "click", ["x": 0.4, "y": 0.4, "review": "Replace the old plan"])])
            let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
            XCTAssertTrue(asked)
            ctrl.approvePendingReview()
            let answered = await waitUntil(5) { self.outputItem(ws, "s") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).map(\.mode), goes ? ["background", "foreground"] : ["background"], "someone who goes on typing keeps the keyboard")
            await ctrl.stopLiveSession()
        }
    }

    /// Replace in the alert about a name that is taken wipes out a file. In a find bar it is an edit like any other.
    @MainActor
    func testReplacingAFileAsksFirst() async throws {
        XCTAssertTrue(ControlUnderPoint.replacesFile(in: "AXSheet", beside: ["AXImage", "AXStaticText", "AXStaticText", "AXButton", "AXButton"]))
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXWindow", beside: ["AXTextField", "AXTextField", "AXButton", "AXButton", "AXButton"]), "find and replace")
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXGroup", beside: ["AXButton", "AXButton"]), "a find bar with its fields elsewhere")
        XCTAssertFalse(ControlUnderPoint.replacesFile(in: "AXSheet", beside: ["AXImage", "AXButton"]), "no way out beside it")
        for (overwrites, script) in [(true, "click 640 315"), (false, "click 640 315"), (true, "key space")] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
            var replace = ControlUnderPoint(role: "AXButton", name: "Replace", frame: CGRect(x: 600, y: 300, width: 80, height: 30), isControl: true)
            replace.overwrites = overwrites
            let button = replace
            ctrl.keyboardTarget = Self.window.info
            ctrl.controlAt = { _, _ in button }
            ctrl.underKeys = { _ in ControlUnderPoint.UnderKeys(focused: button) }
            adapter.playReply("r", [("s", "act", ["script": script])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).count, overwrites ? 0 : 1, script)
            XCTAssertEqual(outputItem(ws, "s")?.text.contains("needs_review"), overwrites, script)
            await ctrl.stopLiveSession()
        }
    }

    /// ⇧⌘D sends a mail. In a Save panel it is the Desktop.
    @MainActor
    func testTheDesktopShortcutOfASavePanelIsNotTakenForSend() async throws {
        for inPanel in [true, false] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
            ctrl.keyboardTarget = Self.window.info
            ctrl.inFilePanel = { pid in inPanel && pid == 101 }
            adapter.playReply("r", [("s", "act", ["script": "key cmd+shift+d"])])
            let settled = await waitUntil(4) { ctrl.pendingReview != nil || self.outputItem(ws, "s") != nil }
            XCTAssertTrue(settled)
            XCTAssertEqual(ctrl.pendingReview == nil, inPanel)
            XCTAssertEqual(acts(d).map(\.chord), inPanel ? ["cmd+shift+d"] : [])
            // The next one is asked about on its own.
            if inPanel {
                adapter.playReply("r2", [("s2", "act", ["script": "key cmd+q"])])
                let asked = await waitUntil(3) { ctrl.pendingReview != nil }
                XCTAssertTrue(asked, "quitting still asks")
            }
            await ctrl.stopLiveSession()
        }
    }

    @MainActor
    func testACardForTheSendShortcutSaysSoWhateverWentBefore() async throws {
        let (ctrl, adapter, _, _) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.keyboardTarget = Self.window.info
        adapter.playReply("r", [("a", "act", ["script": "click 360 225"]), ("k", "key", ["keys": "cmd+shift+d", "review": "The weekly report to Ann"])])
        let asked = await waitUntil(4) { ctrl.pendingReview != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(ctrl.pendingReview?.summary, "Send message or email (⇧⌘D)? The weekly report to Ann")
        await ctrl.stopLiveSession()
    }

    /// Every key arrives while the panel is as it was. One before may close it, with a mail behind it, or open it.
    @MainActor
    func testTheDesktopShortcutIsJudgedWhenItGoes() async throws {
        for (script, before, after, sent) in [("key escape\nkey cmd+shift+d", true, false, ["escape"]), ("key escape,cmd+shift+d", true, false, ["escape"]),
                                              ("key cmd+s\nkey cmd+shift+d", false, true, ["cmd+s", "cmd+shift+d"])] {
            let open = TestBox(before)
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([]))) { _, n in if n == 1 { open.set(after) }; return nil }
            ctrl.keyboardTarget = Self.window.info
            ctrl.inFilePanel = { _ in open.get() }
            adapter.playReply("r", [("s", "act", ["script": script])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s") != nil || ctrl.pendingReview != nil }
            XCTAssertTrue(answered)
            XCTAssertNil(ctrl.pendingReview, script)
            XCTAssertEqual(acts(d).map(\.chord), sent, script)
            XCTAssertEqual(outputItem(ws, "s")?.text.contains("needs_review"), !after, script)
            XCTAssertFalse(ctrl.coordinator.inFilePanel, "nothing is left over for a helper")
            await ctrl.stopLiveSession()
            XCTAssertEqual(ctrl.actionsAhead, 0)
        }
    }

    /// The last task was in Shop. A new one from the same place goes on there; from another app it starts there.
    @MainActor
    func testANewTaskFromAnotherAppLeavesTheLastOnesWindow() async throws {
        for moved in [false, true] {
            let (ctrl, adapter, _, _) = try await scripted(screen: TestBox(Self.screen([])))
            ctrl.frontAppPID = { 300 }
            ctrl.keyboardTarget = Self.window.info
            adapter.playReply("end", [])
            let ended = await waitUntil(3) { !ctrl.isSessionRunning }
            XCTAssertTrue(ended)
            if moved { ctrl.frontAppPID = { 555 } }
            ctrl.submitOrSteerPrompt("Open a new window")
            XCTAssertEqual(ctrl.keyboardTarget?.windowID, moved ? nil : 10)
            await ctrl.stopLiveSession()
        }
    }

    /// Finding the item takes a busy app seconds. Stop counts until the very end, and there is no second try after it.
    @MainActor
    func testAMenuCommandEndsWithStop() async throws {
        for slow in [true, false] {
            let (ctrl, adapter, _, _) = try await scripted(screen: TestBox(Self.screen([])))
            let runs = TestBox(0), pressed = TestBox(false)
            ctrl.frontAppPID = { 555 }
            ctrl.bringForward = { _ in ctrl.stopSession() }
            ctrl.runMenu = { _, _, _, mayPress in
                runs.mutate { $0 += 1 }
                if slow { DispatchQueue.main.sync { ctrl.stopSession() }; pressed.set(mayPress()) }
                return .disabled("Undo")
            }
            adapter.playReply("r", [("s", "act", ["script": "click 360 225\nmenu Edit > Undo"])])
            let tried = await waitUntil(3) { runs.get() == 1 }
            XCTAssertTrue(tried)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(runs.get(), 1)
            XCTAssertFalse(pressed.get())
            await ctrl.stopLiveSession()
        }
    }

    /// Return and Space press buttons too: the one Tab led to, or the one a dialog offers.
    @MainActor
    func testAKeyThatWouldPressSendAsksFirst() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        func button(_ name: String) -> ControlUnderPoint { ControlUnderPoint(role: "AXButton", name: name, frame: .zero, isControl: true) }
        let focused = TestBox<ControlUnderPoint?>(nil), byDefault = TestBox<ControlUnderPoint?>(nil)
        let rows = TestBox(false)
        ctrl.underKeys = { _ in ControlUnderPoint.UnderKeys(focused: focused.get(), byDefault: byDefault.get(), hasSelectedRows: rows.get()) }
        adapter.playReply("r0", [("s0", "act", ["script": "click 360 225"])])
        let clicked = await waitUntil(3) { self.outputItem(ws, "s0") != nil }
        XCTAssertTrue(clicked)
        let cases: [(String?, String?, String, [String])] = [("Send", nil, "tab,return", ["tab"]), ("Next", nil, "tab,tab,return", ["tab", "tab", "return"]), ("Delete", nil, "space", []),
                                               (nil, "Move to Trash", "return", []), (nil, "Delete", "space", ["space"]), ("Cancel", "Save", "return", ["return"])]
        for (n, (at, offered, keys, sent)) in cases.enumerated() {
            focused.set(at.map(button)); byDefault.set(offered.map(button))
            let before = acts(d).count
            adapter.playReply("r\(n + 1)", [("k\(n)", "act", ["script": "key \(keys)"])])
            let answered = await waitUntil(3) { self.outputItem(ws, "k\(n)") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).dropFirst(before).map(\.chord), sent, "\(at ?? "-") \(offered ?? "-") \(keys)")
            XCTAssertEqual(outputItem(ws, "k\(n)")?.text.contains("needs_review"), sent.last != keys.split(separator: ",").last.map(String.init))
        }
        focused.set(nil); byDefault.set(nil)
        func says(_ id: String, _ script: String) async -> String {
            adapter.playReply("r-\(id)", [(id, "act", ["script": script])])
            _ = await waitUntil(3) { self.outputItem(ws, id) != nil }
            return outputItem(ws, id)?.text ?? ""
        }
        // The first Return of a run counts too, and what is said afterwards names only the keys that are left.
        ctrl.focusedField = { _ in ControlUnderPoint(role: "AXTextArea", name: "Message Ada", frame: .zero, isControl: true, value: "Lunch?") }
        var before = acts(d).count
        let chat = await says("c1", "key return,tab,return")
        XCTAssertTrue(chat.contains("needs_review"), chat)
        XCTAssertEqual(acts(d).count, before)
        ctrl.focusedField = { _ in nil }
        focused.set(button("Send"))
        let half = await says("c2", "key tab,return")
        XCTAssertTrue(half.contains("Already pressed: tab. Left: return."), half)
        // Delete in a list of mails.
        focused.set(nil); rows.set(true)
        before = acts(d).count
        let mail = await says("c3", "key delete")
        XCTAssertTrue(mail.contains("needs_review"), mail)
        XCTAssertEqual(acts(d).count, before)
        let later = await says("c5", "key tab,fwd_delete")
        XCTAssertTrue(later.contains("needs_review") && later.contains("Already pressed: tab."), later)
        rows.set(false)
        XCTAssertEqual(LiveCompanionController.stepsToPress("delete,delete,delete,tab,space,tab,kpenter"), ["delete,delete,delete,tab", "space,tab", "kpenter"])
        before = acts(d).count
        // An address and Return in a dialog that offers Send.
        focused.set(nil); byDefault.set(button("Send"))
        ctrl.controlAt = { _, _ in ControlUnderPoint(role: "AXTextField", name: "Email", frame: Self.page, isControl: true) }
        let form = await says("c4", "fill 360 225 ann@x.org\\n")
        XCTAssertTrue(form.contains("needs_review"), form)
        XCTAssertEqual(acts(d).count, before)
        await ctrl.stopLiveSession()
    }

    /// The app never came to the front, so the person's own window has the keyboard.
    @MainActor
    func testNothingIsTypedAfterAnAppThatDidNotOpen() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.pollPause = { _ in }
        ctrl.frontAppPID = { 101 }
        ctrl.systemFocusedPID = { 101 }
        ctrl.launchApp = { _ in 888 }
        adapter.playReply("r1", [("o", "open", ["app": "Notes"])])
        let opened = await waitUntil(8) { self.outputItem(ws, "o") != nil }
        XCTAssertTrue(opened)
        adapter.playReply("r2", [("t", "type", ["text": "hello"])])
        let typed = await waitUntil(3) { self.outputItem(ws, "t") != nil }
        XCTAssertTrue(typed)
        XCTAssertTrue(acts(d).isEmpty)
        XCTAssertTrue(outputItem(ws, "t")?.text.contains("no_focused_window") == true)
        await ctrl.stopLiveSession()
    }

    /// The app that opened covers what the picture showed.
    @MainActor
    func testAClickPlannedBeforeAnAppOpenedDoesNotLandInIt() async throws {
        // It was in front already and moved, or it came to the front and is just as white at that point.
        for wasInFront in [true, false] {
            let button = CGRect(x: 600, y: 300, width: 80, height: 30), screen = TestBox(Self.screen([button])), front = TestBox<UInt32>(wasInFront ? 101 : 555)
            let (ctrl, adapter, ws, d) = try await scripted(screen: screen)
            ctrl.frontAppPID = { front.get() }
            ctrl.systemFrontWindow = { _ in Self.window.info }
            ctrl.launchApp = { _ in
                front.set(101)
                if wasInFront { screen.set(Self.screen([CGRect(x: 100, y: 100, width: 900, height: 600)])) }
                return 101
            }
            adapter.playReply("r", [("s", "act", ["script": "open Shop\nclick 640 315"])])
            let answered = await waitUntil(5) { self.outputItem(ws, "s") != nil }
            XCTAssertTrue(answered)
            XCTAssertTrue(acts(d).isEmpty)
            XCTAssertTrue(outputItem(ws, "s")?.text.contains("screen_moved_on") == true, outputItem(ws, "s")?.text ?? "")
            await ctrl.stopLiveSession()
        }
    }

    /// Half a message, then Return, is half a message sent.
    @MainActor
    func testReturnIsNotPressedAfterTextThatOnlyPartlyLanded() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([]))) { _, n in
            n == 2 ? ["effect": "partial", "delivered_count": 3, "reason": "cut short"] : nil
        }
        adapter.playReply("r", [("t", "type", ["x": 0.25, "y": 0.25, "text": "invoices", "submit": true])])
        let answered = await waitUntil(4) { self.outputItem(ws, "t") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(acts(d).map(\.action), ["click", "type_text"])
        XCTAssertTrue(outputItem(ws, "t")?.text.contains("return was not pressed") == true)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAGreyedOutMenuCommandIsTriedAgainWithItsAppInFront() async throws {
        let (ctrl, adapter, ws, _) = try await scripted(screen: TestBox(Self.screen([])))
        let forward = TestBox<[UInt32]>([])
        ctrl.bringForward = { pid in forward.mutate { $0.append(pid) } }
        ctrl.runMenu = { path, _, _, _ in path == ["Edit", "Undo"] && !forward.get().isEmpty ? .done : .disabled("Undo") }
        adapter.playReply("r1", [("s1", "act", ["script": "click 360 225\nmenu Edit > Undo"])])
        let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(forward.get().count, 1)
        XCTAssertFalse(outputItem(ws, "s1")?.text.contains("greyed") == true)
        await ctrl.stopLiveSession()
    }

    /// "4" typed into a number box that says 1 must not make it 14.
    @MainActor
    func testFillingAFieldThatHoldsSomethingReplacesIt() async throws {
        for (role, value, replaces) in [("AXTextField", "old", true), ("AXIncrementor", "1", true), ("AXTextField", "", false), ("AXTextArea", "a page of text", false)] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
            ctrl.controlAt = { _, _ in ControlUnderPoint(role: role, name: "People", frame: CGRect(x: 300, y: 200, width: 200, height: 40), isControl: true, value: value) }
            adapter.playReply("r", [("s1", "act", ["script": "fill 360 225 4"])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).map(\.action), replaces ? ["click", "press_key", "type_text"] : ["click", "type_text"], "\(role) \(value)")
            await ctrl.stopLiveSession()
        }
    }

    /// Selecting a row lights up the one beside it. The picture changed; the target didn't go anywhere.
    @MainActor
    func testAHighlightBesideTheTargetDoesNotStopTheScript() async throws {
        let first = CGRect(x: 200, y: 200, width: 90, height: 40), second = CGRect(x: 500, y: 200, width: 90, height: 40)
        for same in [true, false] {
            let screen = TestBox(Self.screen([first, second])), name = TestBox("two.pdf")
            let (ctrl, adapter, ws, d) = try await scripted(screen: screen) { _, n in
                if n == 1 { screen.set(Self.screen([first, second.insetBy(dx: 32, dy: 12)])); if !same { name.set("three.pdf") } }
                return nil
            }
            ctrl.controlAt = { _, _ in ControlUnderPoint(role: "AXRow", name: name.get(), frame: second, isControl: true) }
            adapter.playReply("r", [("s1", "act", ["script": "click 245 220\ncmd+click 545 220"])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).count, same ? 2 : 1, same ? "the same row is still there" : "another row has taken its place")
            await ctrl.stopLiveSession()
        }
    }

    /// Return on a form whose field stayed empty would send it like that.
    @MainActor
    func testNothingFollowsTextThatIsNotInTheField() async throws {
        for (effect, goesOn) in [("suspected_noop", false), ("unverifiable", true)] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([]))) { _, n in
                n == 2 ? ["effect": effect, "reason": "the field did not change"] : nil
            }
            adapter.playReply("r", [("s1", "act", ["script": "fill 360 225 Ada\nkey return"])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).map(\.action), ["click", "type_text"] + (goesOn ? ["press_key"] : []), effect)
            let out = try XCTUnwrap(outputItem(ws, "s1"))
            XCTAssertTrue(out.image)
            XCTAssertEqual(out.text.contains("the field did not change"), !goesOn, out.text)
            XCTAssertEqual(out.text.contains("skipped"), !goesOn, out.text)
            await ctrl.stopLiveSession()
        }
    }

    /// Siri's writing panel and an address bar's suggestions are listed in front of the window they belong to, with
    /// no name and nothing under the click or the keyboard.
    @MainActor
    func testAHelperWindowInFrontDoesNotTakeTheClickOrTheTyping() async throws {
        let paper = Win(id: 10, pid: 101, title: "Letter", rect: CGRect(x: 200, y: 120, width: 900, height: 680))
        for name in ["", "Save"] {
            let front = Win(id: 11, pid: 101, title: name, rect: CGRect(x: 25, y: 122, width: 280, height: 168))
            let d = driver(displays: [display(1, Self.page, main: true)], windows: [front, paper]) { lease, _ in
                lease == "lease-11" ? ["effect": "refused", "code": "covered_target",
                                       "reason": "live pointer hit-test resolved same-app window 10 “Letter”, not leased window 11"] : nil
            }
            let (ctrl, adapter, ws) = try await live(d)
            ctrl.displayScreenshotProvider = { _ in (Self.screen([]), 1440, 900, Self.page) }
            ctrl.systemWindowAt = { p in front.rect.contains(p) ? front.info : paper.info }
            await startTask(ctrl, "Write hello", on: ws)
            adapter.playReply("r", [("s1", "act", ["script": "click 240 140\ntype hello"])])
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            let landed = acts(d).filter { $0.lease == "lease-10" }.map(\.action)
            XCTAssertEqual(landed, name.isEmpty ? ["click", "type_text"] : [], "a dialog with a name keeps the click")
            if name.isEmpty { XCTAssertEqual(acts(d).filter { $0.lease == "lease-11" }.count, 1, "found out once") }
            await ctrl.stopLiveSession()
        }
    }

    @MainActor
    func testFillingAOneLineFieldReplacesWhatItHeldAndAPageOfTextIsAddedTo() async throws {
        for (role, value, keys) in [("AXTextField", "Untitled 26", ["click", "press_key", "type_text"]), ("AXTextField", "", ["click", "type_text"]),
                                    ("AXTextArea", "Dear Mira,", ["click", "type_text"])] {
            let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
            ctrl.controlAt = { _, _ in ControlUnderPoint(role: role, name: "Name", frame: Self.page, isControl: true, value: role == "AXTextArea" ? "" : value) }
            adapter.playReply("r", [("s1", "act", ["script": "fill 640 315 clanker plan"])])
            let answered = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).map(\.action), keys, "\(role) \(value)")
            XCTAssertEqual(acts(d).first { $0.action == "press_key" }?.chord, keys.contains("press_key") ? "cmd+a" : nil)
            await ctrl.stopLiveSession()
        }
    }

    @MainActor
    func testADropdownOptionIsPickedByItsWordsWithoutOpeningTheList() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.controlAt = { _, _ in ControlUnderPoint(role: "AXPopUpButton", name: "Country", frame: Self.page, isControl: true) }
        adapter.playReply("r", [("s1", "act", ["script": "choose 640 315 New Zealand\nchoose 640 415 Large"])])
        let answered = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        let kinds = d.sentRequests.filter { ($0["method"] as? String) == "act" }.compactMap { ($0["params"] as? [String: Any])?["kind"] as? [String: Any] }
        XCTAssertEqual(kinds.map { $0["action"] as? String }, ["choose_option", "choose_option"], "no menu opened, so the script goes on")
        XCTAssertEqual(kinds.map { $0["value"] as? String }, ["New Zealand", "Large"])
        adapter.playReply("r2", [("s2", "act", ["script": "choose 640 515 Delete account"])])
        let refused = await waitUntil(3) { self.outputItem(ws, "s2") != nil }
        XCTAssertTrue(refused)
        XCTAssertEqual(acts(d).count, 2)
        XCTAssertTrue(outputItem(ws, "s2")?.text.contains("needs_review") == true, "the option does it, whatever the list is called")
        adapter.playReply("r3", [("s3", "click", ["x": 640.0 / 1440, "y": 515.0 / 900, "option": "Delete account", "review": "Delete the account"])])
        let asked = await waitUntil(3) { ctrl.pendingReview != nil }
        XCTAssertTrue(asked)
        ctrl.approvePendingReview()
        let picked = await waitUntil(3) { self.acts(d).last?.action == "choose_option" && self.acts(d).count == 3 }
        XCTAssertTrue(picked, "asked and approved, it is picked")
        ctrl.controlAt = { _, _ in ControlUnderPoint(role: "AXPopUpButton", name: "Send by", frame: Self.page, isControl: true, answersLate: true) }
        _ = await waitUntil(3) { self.outputItem(ws, "s3") != nil }
        adapter.playReply("r4", [("s4", "act", ["script": "choose 640 515 Post"])])
        let filled = await waitUntil(3) { self.acts(d).count == 4 }
        XCTAssertTrue(filled, "a web form's list only fills in the form")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAClickJustBesideTheOnlyControlLandsOnIt() async throws {
        let (ctrl, adapter, _, d) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.controlAt = Self.controls([("AXButton", "CSV", CGRect(x: 600, y: 300, width: 80, height: 30))])
        adapter.playReply("r", [("s1", "act", ["script": "click 596 315"])])
        let clicked = await waitUntil(3) { !self.acts(d).isEmpty }
        XCTAssertTrue(clicked)
        XCTAssertEqual((acts(d).first?.target?["x"] as? NSNumber)?.doubleValue ?? 0, 604, accuracy: 0.6)
        await ctrl.stopLiveSession()
    }

    /// The model pressed Send without asking. The app's own name for the button is what stops it.
    @MainActor
    func testAButtonThatSendsIsNotPressedWithoutAReviewEvenIfTheModelForgets() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        ctrl.controlAt = Self.controls([("AXButton", "Send", CGRect(x: 600, y: 300, width: 80, height: 30)),
                                        ("AXRow", "Send me the notes", CGRect(x: 100, y: 500, width: 400, height: 40))])
        adapter.playReply("r1", [("s1", "act", ["script": "click 640 315\nkey return"])])
        let refused = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(refused)
        XCTAssertTrue(acts(d).isEmpty)
        XCTAssertTrue(outputItem(ws, "s1")?.text.contains("needs_review") == true)
        adapter.playReply("r2", [("s2", "act", ["script": "click 200 520"])])
        let opened = await waitUntil(3) { self.acts(d).count == 1 }
        XCTAssertTrue(opened, "a message that says send is only a message")
        _ = await waitUntil(3) { self.outputItem(ws, "s2") != nil }
        adapter.playReply("r3", [("s3", "click", ["x": 640.0 / 1440, "y": 315.0 / 900, "review": "Send the draft to Mira"])])
        let asked = await waitUntil(3) { ctrl.pendingReview != nil && ctrl.activeConfirm != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(acts(d).count, 1)
        ctrl.approvePendingReview()
        let sent = await waitUntil(3) { self.acts(d).count == 2 }
        XCTAssertTrue(sent, "asked and approved, it goes")
        await ctrl.stopLiveSession()
    }

    /// A browser first repeats what was under the point before the page moved, here a heading, and only then looks.
    @MainActor
    func testASendButtonIsNoticedWhenTheBrowserFirstRepeatsWhatWasThereBefore() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        let asked = TestBox(0), button = CGRect(x: 600, y: 300, width: 80, height: 30)
        ctrl.controlAt = { _, _ in
            // Once when the script is written, once when its turn comes.
            let early = asked.mutate { n -> Bool in n += 1; return n <= 2 }
            return early ? ControlUnderPoint(role: "AXHeading", name: "Your message", frame: button, isControl: false, answersLate: true)
                : ControlUnderPoint(role: "AXButton", name: "Send", frame: button, isControl: true, answersLate: true)
        }
        adapter.playReply("r1", [("s1", "act", ["script": "click 640 315"])])
        let refused = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(refused)
        XCTAssertTrue(acts(d).isEmpty)
        XCTAssertTrue(outputItem(ws, "s1")?.text.contains("needs_review") == true)
        await ctrl.stopLiveSession()
    }

    /// An advert that moves while someone reads the card is not a different page. A different button, answer or page is.
    @MainActor
    func testAnApprovedClickSurvivesAMovingAdvertAndNothingElse() async throws {
        let submit = CGRect(x: 600, y: 600, width: 90, height: 36), advert = CGRect(x: 1100, y: 100, width: 200, height: 260)
        enum Change: CaseIterable { case advert, renamed, moved, answer, page }
        for change in Change.allCases {
            let screen = TestBox(Self.screen([submit])), name = TestBox("Submit"), at = TestBox(submit)
            let form = { (answer: String) -> [[String: Any]] in
                [["element_id": 1, "element_token": "t", "role": "AXTextField", "label": "Name", "value": answer, "secure": false]]
            }
            let fields = TestBox(form("Deniz"))
            let d = driver(displays: [display(1, Self.page, main: true)], windows: [Self.window],
                           fields: fields)
            let (ctrl, adapter, ws) = try await live(d)
            ctrl.displayScreenshotProvider = { _ in (screen.get(), 1440, 900, Self.page) }
            ctrl.systemWindowAt = { _ in Self.window.info }
            ctrl.controlAt = { _, p in ControlUnderPoint(role: "AXButton", name: name.get(), frame: at.get(), isControl: at.get().contains(p)) }
            await startTask(ctrl, "Send in the form", on: ws)
            adapter.playReply("r", [("s1", "click", ["x": 640.0 / 1440, "y": 618.0 / 900, "review": "Submit the form for Deniz"])])
            let asked = await waitUntil(3) { ctrl.activeConfirm != nil }
            XCTAssertTrue(asked)
            switch change {
            case .advert: screen.set(Self.screen([submit, advert]))
            case .renamed: name.set("Delete account"); screen.set(Self.screen([submit, advert]))
            case .moved: at.set(submit.offsetBy(dx: 8, dy: 0)); screen.set(Self.screen([submit, advert]))
            case .answer: fields.set(form("Somebody else")); screen.set(Self.screen([submit, advert]))
            case .page: screen.set(Self.screen([submit, CGRect(x: 0, y: 0, width: 1440, height: 500)]))
            }
            ctrl.approvePendingReview()
            let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(answered)
            XCTAssertEqual(acts(d).count, change == .advert ? 1 : 0, "\(change)")
            await ctrl.stopLiveSession()
        }
    }

    /// The request went out and nothing ever came back.
    @MainActor
    func testARequestNobodyAnswersGoesOutAgainOnANewConnection() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, _, ws) = try await recovering(d)
        ctrl.lostReplyMS = 150
        ctrl.submitOrSteerPrompt("Keep going")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let before = turns(ws).count, connections = ws.connectCount
        ctrl.lostReplyMS = 60_000
        let again = await waitUntil(4) {
            if ws.connectCount > connections, self.turns(ws).count == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_warm"]])
            }
            return self.turns(ws).count > before
        }
        XCTAssertTrue(again, "waiting longer would not have helped")
        XCTAssertTrue("\(turns(ws).last ?? [:])".contains("Keep going"))
        await ctrl.stopLiveSession()
    }

    // MARK: - Change facts and the loop breaker

    private static func frame(_ seed: UInt8) -> Data {
        FrameChangeDetector.makeSyntheticCGImage(width: 160, height: 100, seed: seed).flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0) }!
    }

    @MainActor
    func testUnchangedScrollDoesNotClaimTheListMoved() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d, shots: TestBox(nil))
        let screen = Self.frame(120)
        ctrl.displayScreenshotProvider = { _ in (screen, 1440, 900, .zero) }
        ctrl.systemWindowAt = { _ in wins[0].info }
        await startTask(ctrl, "Scroll through the list", on: ws)
        var args = Self.norm(400, 350, in: Self.main)
        args["direction"] = "down"
        try await receipt(ctrl, adapter, "scroll-end", "scroll", args)
        let answer = try XCTUnwrap(output(ws, "scroll-end"))
        XCTAssertTrue(answer.contains("scroll_boundary_possible"), answer)
        XCTAssertTrue(answer.contains("unconfirmed"), answer)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAClickThatChangedNothingSaysSoAndOneThatDidSaysThat() async throws {
        let wins = [Self.notes]
        let screen = TestBox(Self.frame(1))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins,
                       effect: { _, n in if n == 2 { screen.set(Self.frame(120)) }; return nil })
        let (ctrl, adapter, ws) = try await live(d, shots: TestBox(nil))
        ctrl.displayScreenshotProvider = { _ in (screen.get(), 1440, 900, .zero) }
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        await startTask(ctrl, "Press the button", on: ws)

        try await receipt(ctrl, adapter, "c1", "click", Self.norm(400, 350, in: Self.main))
        let dead = try XCTUnwrap(output(ws, "c1"))
        XCTAssertTrue(dead.contains("\"screen_changed\":false"), dead)
        XCTAssertTrue(dead.contains("\"outcome\":\"unconfirmed\""), dead)
        XCTAssertTrue(dead.lowercased().contains("nothing on screen changed"), dead)
        XCTAssertTrue(dead.contains("\"ok\":true"), "the driver delivered it; the fact says what the screen shows")

        try await receipt(ctrl, adapter, "c2", "click", Self.norm(420, 360, in: Self.main))
        let live = try XCTUnwrap(output(ws, "c2"))
        XCTAssertTrue(live.contains("\"screen_changed\":true"), live)
        XCTAssertFalse(live.lowercased().contains("nothing on screen changed"), live)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTheSameDeadStepThreeTimesStopsTheLoopInsteadOfRetrying() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        await startTask(ctrl, "Press the button", on: ws)
        let spot = Self.norm(400, 350, in: Self.main)

        try await receipt(ctrl, adapter, "c1", "click", spot)
        try await receipt(ctrl, adapter, "c2", "click", spot)
        XCTAssertTrue(output(ws, "c2")?.contains("\"repeat\":2") == true, output(ws, "c2") ?? "")
        try await receipt(ctrl, adapter, "c3", "click", spot)
        let third = try XCTUnwrap(output(ws, "c3"))
        XCTAssertTrue(third.contains("\"repeat\":3"), third)
        XCTAssertTrue(third.lowercased().contains("stop repeating"), third)
        XCTAssertEqual(acts(d).count, 3)

        let fourth = try await receipt(ctrl, adapter, "c4", "click", spot)
        XCTAssertFalse(fourth.ok)
        XCTAssertEqual(fourth.refusalCode, "repeat_loop")
        XCTAssertEqual(acts(d).count, 3, "the fourth identical step is not sent to the app")
        XCTAssertNotEqual(ctrl.lastProblem, nil)

        let other = try await receipt(ctrl, adapter, "c5", "click", Self.norm(500, 400, in: Self.main))
        XCTAssertTrue(other.ok, "a different step still runs")
        XCTAssertEqual(acts(d).count, 4)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSpokenStopDrawingDropsQueueAndRejectsLateInk() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Draw some rings", on: ws)
        let ring: [String: Any] = ["shape": "circle", "points": [[0.1, 0.1], [0.8, 0.8]]]
        adapter.playReply("resp_art", [("art", "ink", ["strokes": [ring, ring, ring]])], complete: false)
        let started = await waitUntil(1) { ctrl.cursorActionRevision > 0 }
        XCTAssertTrue(started)
        let before = ctrl.cursorActionRevision
        let voice = ctrl.voiceState
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "stop", text: "Stop drawing!", words: [],
            isFinal: true, speechOnsetNS: 0, completedNS: LiveClock.monotonicNanoseconds()))
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.voiceState, voice)
        adapter.playReply("resp_late", [("late", "ink", ["strokes": [ring]])])
        try await Task.sleep(for: .milliseconds(120))
        playPen(ctrl)
        XCTAssertEqual(ctrl.cursorActionRevision, before)
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { $0.isCancelled })
        XCTAssertTrue(acts(d).isEmpty)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTalkAndLabelDoNotLaunchCursorButMoveAndInkDo() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        let initial = ctrl.cursorActionRevision
        await startTask(ctrl, "Just say hello", on: ws)
        XCTAssertEqual(ctrl.cursorActionRevision, initial)
        let label: [String: Any] = ["shape": "label", "text": "Hello", "points": [[0.3, 0.2]]]
        await draw(ctrl, adapter, "greeting", "ink", ["strokes": [label]])
        XCTAssertEqual(ctrl.cursorActionRevision, initial)
        await draw(ctrl, adapter, "point", "move", ["x": 0.5, "y": 0.4])
        let pointed = ctrl.cursorActionRevision
        XCTAssertGreaterThan(pointed, initial)
        let circle: [String: Any] = ["shape": "circle", "points": [[0.3, 0.2], [0.4, 0.3]]]
        await draw(ctrl, adapter, "ring", "ink", ["strokes": [circle]])
        XCTAssertGreaterThan(ctrl.cursorActionRevision, pointed)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testNamedStrokeEditsMoveRecolorAndKeepIdentity() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Edit a mark", on: ws)
        let initial: [String: Any] = ["shape": "circle", "id": "price", "color": "#FF0000",
                                      "points": [[0.1, 0.1], [0.2, 0.2]]]
        await draw(ctrl, adapter, "initial", "ink", ["strokes": [initial]])
        let edit: [String: Any] = ["shape": "circle", "id": "price", "color": "#0000FF",
                                   "points": [[0.6, 0.1], [0.7, 0.2]]]
        await draw(ctrl, adapter, "edit", "ink", ["strokes": [edit]])
        let moved = try XCTUnwrap(ctrl.renderSnapshot.strokes.first)
        XCTAssertEqual(moved.style.colorHex, "#0000FF")
        let recolor = ["shape": "circle", "id": "price", "color": "#00FF00"]
        await draw(ctrl, adapter, "recolor", "ink", ["strokes": [recolor]])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.map(\.id), ["named-price"])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.first?.rawControlPoints, moved.rawControlPoints)
        XCTAssertEqual(ctrl.renderSnapshot.strokes.first?.style.colorHex, "#00FF00")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testInkAcknowledgedBeforePlaybackAndClearDropsQueuedIDs() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Mark three things", on: ws)
        let shapes: [[String: Any]] = ["a", "b", "c"].map { id in
            ["shape": "circle", "id": id, "points": [[0.2, 0.2], [0.8, 0.8]]]
        }
        adapter.playReply("resp_rings", [("rings", "ink", ["strokes": shapes])])
        let ack = await waitUntil(1) { answered(ws, "rings") }
        XCTAssertTrue(ack)
        XCTAssertTrue(ctrl.renderSnapshot.strokes.contains { $0.revealedCount < $0.samples.count })
        await draw(ctrl, adapter, "drop", "clear", ["ids": ["b"]])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.filter { !$0.isCancelled }.map(\.id), ["named-a", "named-c"])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testCorrectionInterruptsWaitAndSkipsBatchedClick() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Wait and then click", on: ws)
        adapter.playReply("resp_delay", [("delay", "wait", ["seconds": 3]),
                                         ("obsolete", "click", Self.norm(400, 350, in: Self.main))])
        try await Task.sleep(for: .milliseconds(150))
        ctrl.submitOrSteerPrompt("Correction. Do not click.")
        let replied = await waitUntil(1) { self.outputItem(ws, "obsolete") != nil }
        XCTAssertTrue(replied)
        XCTAssertTrue(outputItem(ws, "delay")?.text.contains("interrupted") == true)
        XCTAssertTrue(outputItem(ws, "obsolete")?.text.contains("skipped") == true)
        XCTAssertTrue(acts(d).isEmpty)
        await ctrl.stopLiveSession()
    }

    /// "Wait 3 seconds" for a page that is there after half a second costs half a second, but never cuts a load, a
    /// still screen or a wait the person asked for short.
    @MainActor
    func testAWaitEndsWhenWhatItWaitedForHasLoaded() async throws {
        typealias Load = (task: String, seconds: Double, paints: Double?, busyUntil: Double, took: ClosedRange<Double>)
        for load in [("Open the report", 3, 0.2, 0, 0.5...1.6), ("Open the report", 3, 0.2, 0.9, 0.9...2.2),
                     ("Open the report", 1, nil, 0, 1.0...1.8), ("Wait a second, then look", 1, 0.1, 0, 1.0...1.8)] as [Load] {
            let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
            let (ctrl, adapter, ws) = try await live(d)
            await startTask(ctrl, load.task, on: ws)
            ctrl.keyboardTarget = Self.notes.info
            let start = LiveClock.monotonicSeconds()
            let since = { @Sendable in LiveClock.monotonicSeconds() - start }
            ctrl.regionLuma = { _, _ in Array(repeating: load.paints.map { since() > $0 } == true ? 200 : 20, count: 64 * 48) }
            ctrl.pageState = { _ in PageState(busy: since() < load.busyUntil, title: "A", url: "a") }
            adapter.playReply("resp_load", [("load", "wait", ["seconds": load.seconds])])
            let replied = await waitUntil(5) { self.outputItem(ws, "load") != nil }
            XCTAssertTrue(replied)
            XCTAssertTrue(load.took.contains(since()), "\(load): took \(since())")
            await ctrl.stopLiveSession()
        }
    }

    @MainActor
    func testAdditionPreservesRequestedWait() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Wait a second", on: ws)
        adapter.playReply("resp_delay", [("delay", "wait", ["seconds": 1])])
        try await Task.sleep(for: .milliseconds(150))
        ctrl.submitOrSteerPrompt("Also add a note afterwards.")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(outputItem(ws, "delay"))
        let replied = await waitUntil(2) { self.outputItem(ws, "delay") != nil }
        XCTAssertTrue(replied)
        XCTAssertFalse(outputItem(ws, "delay")?.text.contains("interrupted") == true)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTypeAtAPointWithSubmitClicksTypesAndPressesReturnInOneCall() async throws {
        let wins = [Self.notes, Self.mail]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Search mail for invoices")
        _ = await waitUntil { !self.turns(ws).isEmpty }

        var args = Self.norm(1100, 350, in: Self.main)
        args["text"] = "invoices"
        args["submit"] = true
        let r = try await receipt(ctrl, adapter, "t1", "type", args)
        XCTAssertTrue(r.ok)
        let a = acts(d)
        XCTAssertEqual(a.map(\.action), ["click", "type_text", "press_key"])
        XCTAssertEqual(Set(a.map(\.lease)), ["lease-20"], "all on the window under the point, not the last clicked one")
        XCTAssertEqual(a.last?.chord, "return")
        XCTAssertEqual(outputItem(ws, "t1")?.image, true, "one result with one screenshot")

        // Without submit, nothing is pressed after typing; typing then follows that window.
        await call(ctrl, adapter, "t2", "type", ["text": " 2024"])
        XCTAssertEqual(acts(d).suffix(1).map(\.action), ["type_text"])
        XCTAssertEqual(acts(d).last?.lease, "lease-20")
        await ctrl.stopLiveSession()
    }

    // MARK: - Connector line and drawing properties

    /// A label sits on its own point with no line. The line appears only when a second point names
    /// a target away from the label.
    @MainActor
    func testALabelDrawsItsConnectorOnlyToASeparateTarget() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Label it")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let label = { (id: String) in ctrl.renderSnapshot.labels.first { $0.id == id && !$0.isCancelled } }

        await draw(ctrl, adapter, "l1", "ink", ["strokes": [["shape": "label", "id": "here", "text": "Save", "points": [[0.3, 0.3]]]]])
        XCTAssertNil(try XCTUnwrap(label("named-here")).tetherAnchorCG, "one point: no line")

        await draw(ctrl, adapter, "l2", "ink", ["strokes": [["shape": "label", "id": "there", "text": "Export from here",
                                                           "points": [[0.6, 0.2], [0.8, 0.7]]]]])
        let pointed = try XCTUnwrap(label("named-there"))
        let target = try XCTUnwrap(pointed.tetherAnchorCG, "a second point is the target")
        XCTAssertGreaterThan(target.y - pointed.anchorCG.y, 100, "the label sits on the first point, the line runs to the second")

        // Moving it with one point drops the line.
        await draw(ctrl, adapter, "l3", "ink", ["strokes": [["shape": "label", "id": "there", "points": [[0.5, 0.5]]]]])
        XCTAssertNil(try XCTUnwrap(label("named-there")).tetherAnchorCG)
        await ctrl.stopLiveSession()
    }

    /// The highlighter takes the colour and opacity it is given, in any common spelling, and is a
    /// marker yellow when none is given.
    @MainActor
    func testAHighlightTakesItsColourAndOpacity() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Highlight it")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let stroke = { (id: String) in ctrl.renderSnapshot.strokes.first { $0.id == id } }

        await draw(ctrl, adapter, "h1", "ink", ["strokes": [
            ["shape": "highlight", "id": "a", "points": [[0.1, 0.3], [0.5, 0.3]], "color": "#34C759", "opacity": 0.3],
            ["shape": "highlight", "id": "b", "points": [[0.1, 0.4], [0.5, 0.4]], "color": "pink"],
            ["shape": "highlight", "id": "c", "points": [[0.1, 0.5], [0.5, 0.5]], "color": "#f0a"],
            ["shape": "highlight", "id": "d", "points": [[0.1, 0.6], [0.5, 0.6]]]
        ]])
        let a = try XCTUnwrap(stroke("named-a"))
        XCTAssertTrue(a.highlighter)
        XCTAssertEqual(a.style.colorHex, "#34C759")
        XCTAssertEqual(a.style.opacity, 0.3, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(stroke("named-b")).style.colorHex, "#FF2D55")
        XCTAssertEqual(try XCTUnwrap(stroke("named-c")).style.colorHex, "#FF00AA")
        XCTAssertEqual(try XCTUnwrap(stroke("named-d")).style.colorHex, "#FFD60A", "a highlighter is yellow by default")
        await ctrl.stopLiveSession()
    }

    /// Every visual property in the ink schema reaches what is drawn.
    @MainActor
    func testEveryInkPropertyReachesTheDrawing() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Draw")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        await draw(ctrl, adapter, "p1", "ink", ["strokes": [
            ["shape": "line", "id": "l", "points": [[0.1, 0.1], [0.4, 0.1]], "color": "red", "width": 90, "opacity": 0.5, "style": "dashed"],
            ["shape": "label", "id": "t", "points": [[0.5, 0.5]], "text": "Hi", "color": "#111111", "fill": "#FFD60ACC",
             "size": 200, "opacity": 0.8, "font": "Georgia", "weight": "bold", "radius": 6],
            ["shape": "panel", "id": "p", "points": [[0.6, 0.6], [0.9, 0.8]], "text": "Panel", "color": "#000000", "fill": "#FFFFFF"],
            ["shape": "frost", "id": "f", "points": [[0.1, 0.7], [0.3, 0.8]], "color": "green", "radius": 4],
            ["shape": "eraser", "points": [[0.1, 0.1]], "width": 200]
        ]])
        let snap = ctrl.renderSnapshot
        let line = try XCTUnwrap(snap.strokes.first { $0.id == "named-l" })
        XCTAssertEqual(line.style.colorHex, InkColor.named["red"])
        XCTAssertEqual(line.style.strokeWidth, 90, "no hidden width cap")
        XCTAssertEqual(line.style.opacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(line.style.dash, .dashed)
        let t = try XCTUnwrap(snap.labels.first { $0.id == "named-t" })
        XCTAssertEqual(t.colorHex, "#111111")
        XCTAssertEqual(t.fillHex, "#FFD60ACC")
        XCTAssertEqual(t.fontSize, 200, "no hidden size cap")
        XCTAssertEqual(t.baseOpacity, 0.8, accuracy: 0.001)
        XCTAssertEqual(t.fontName, "Georgia")
        XCTAssertEqual(t.weight, .bold)
        XCTAssertEqual(t.cornerRadius, 6)
        let p = try XCTUnwrap(snap.labels.first { $0.id == "named-p" })
        XCTAssertNotNil(p.platterRect)
        XCTAssertEqual(p.colorHex, "#000000")
        XCTAssertEqual(p.fillHex, "#FFFFFF")
        let f = try XCTUnwrap(snap.frosts.first { $0.id == "named-f" })
        XCTAssertEqual(f.colorHex, InkColor.named["green"])
        XCTAssertEqual(f.cornerRadius, 4)
        XCTAssertFalse(line.erasedSamples.isEmpty, "a 200 pt eraser reaches the line's start")
        await ctrl.stopLiveSession()
    }

    // MARK: - Labels edited in place, fills, key runs, status title

    @MainActor
    func testALabelWithAnIdIsEditedInPlaceAndListedInTheDeskMap() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Write hello")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let labels = { ctrl.renderSnapshot.labels.filter { !$0.isCancelled } }

        await draw(ctrl, adapter, "w1", "ink", ["strokes": [["shape": "label", "id": "greeting", "text": "Hello", "points": [[0.3, 0.3]]]]])
        XCTAssertEqual(labels().map(\.fullText), ["Hello"])
        let first = try XCTUnwrap(labels().first)

        // "write that in red": only the color changes, in place.
        await draw(ctrl, adapter, "w2", "ink", ["strokes": [["shape": "label", "id": "greeting", "color": "#FF3B30"]]])
        var l = try XCTUnwrap(labels().first)
        XCTAssertEqual(labels().count, 1)
        XCTAssertEqual(l.id, first.id)
        XCTAssertEqual(l.colorHex, "#FF3B30")
        XCTAssertEqual(l.fullText, "Hello")
        XCTAssertEqual(l.anchorCG, first.anchorCG, "no points keeps it where it is")
        XCTAssertEqual(l.fontSize, first.fontSize)

        // "make it way bigger", dark text, live text update.
        await draw(ctrl, adapter, "w3", "ink", ["strokes": [["shape": "label", "id": "greeting", "size": 64, "style": "dark", "text": "Hello 1"]]])
        l = try XCTUnwrap(labels().first)
        XCTAssertEqual(labels().count, 1)
        XCTAssertEqual(l.fontSize, 64)
        XCTAssertEqual(l.style, .dark)
        XCTAssertEqual(l.fullText, "Hello 1")
        XCTAssertEqual(l.colorHex, "#FF3B30", "color kept")
        XCTAssertEqual(l.previousLook?.fontSize, first.fontSize)
        XCTAssertNotNil(l.restyledAtSec)

        // Moving it needs points.
        await draw(ctrl, adapter, "w4", "ink", ["strokes": [["shape": "label", "id": "greeting", "points": [[0.6, 0.6]]]]])
        l = try XCTUnwrap(labels().first)
        XCTAssertNotEqual(l.anchorCG, first.anchorCG)
        XCTAssertEqual(l.previousLook?.anchorCG, first.anchorCG)

        // The desk map names it, with its text and look.
        let screen = try await ctrl.observeScreen()
        let map = try XCTUnwrap(screen.observation.desktopContext)
        XCTAssertTrue(map.contains("greeting label \"Hello 1\" 64pt #FF3B30 dark"), map)

        // "get rid of that"
        await draw(ctrl, adapter, "w5", "clear", ["ids": ["greeting"]])
        XCTAssertTrue(labels().isEmpty)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testFilledShapesAndThickStrokes() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Draw a panel and a dot")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        await draw(ctrl, adapter, "f1", "ink", ["strokes": [
            ["shape": "rect", "points": [[0.1, 0.1], [0.4, 0.3]], "fill": "#8E8E93", "color": "#8E8E93"],
            ["shape": "circle", "points": [[0.5, 0.5], [0.52, 0.52]], "fill": "#FF3B30", "color": "#FF3B30"],
            ["shape": "line", "points": [[0.1, 0.8], [0.9, 0.8]], "width": 14],
        ]])
        let strokes = ctrl.renderSnapshot.strokes
        XCTAssertEqual(strokes.count, 3)
        XCTAssertEqual(strokes[0].fillHex, "#8E8E93")
        XCTAssertEqual(strokes[1].fillHex, "#FF3B30")
        XCTAssertNil(strokes[2].fillHex)
        XCTAssertEqual(strokes[2].style.strokeWidth, 14)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAKeyRunPlaysBackToBackWithOneScreenshot() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Play")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        await call(ctrl, adapter, "c1", "click", Self.norm(400, 350, in: Self.main))
        let shots = TestBox(0)
        let provider = ctrl.displayScreenshotProvider
        ctrl.displayScreenshotProvider = { id in shots.mutate { $0 += 1 }; return try await provider!(id) }

        let r = try await receipt(ctrl, adapter, "k1", "key", ["keys": "left, down,left,up"])
        XCTAssertTrue(r.ok, "\(r.refusalCode ?? "") \(r.message ?? "")")
        XCTAssertEqual(acts(d).suffix(4).map(\.chord), ["left", "down", "left", "up"])
        XCTAssertEqual(Set(acts(d).suffix(4).map(\.lease)), ["lease-10"])
        XCTAssertEqual(shots.get(), 1)
        XCTAssertEqual(outputItem(ws, "k1")?.image, true)

        XCTAssertEqual(ctrl.computahClient?.keyRunGapNS, 40_000_000, "a steady, visible pace")
        ctrl.computahClient?.keyRunGapNS = 1_000_000
        let long = Array(repeating: "up", count: 40).joined(separator: ",")
        let before = acts(d).count
        _ = try await receipt(ctrl, adapter, "k2", "key", ["keys": long])
        XCTAssertEqual(acts(d).count - before, 30, "runs are capped")
        XCTAssertEqual(ComputahProcessClient.keyRun("cmd+,"), ["cmd+,"], "a chord with the comma key stays whole")
        XCTAssertEqual(ComputahProcessClient.keyRun("return"), ["return"])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTheModelSetsAPlainTaskTitle() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("let's play 2048")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        adapter.playReply("resp_t", [("s1", "status", ["title": "Play_2048"])], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_t","output":[{"type":"function_call"}]}}"#)
        _ = await waitUntil { ctrl.taskLabel == "Play 2048" }
        XCTAssertEqual(ctrl.taskLabel, "Play 2048")
        let answered = await waitUntil { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered, "the title call is answered so the task goes on")
        XCTAssertEqual(LiveCompanionController.pillTitle(String(repeating: "word ", count: 20)).count, 40)
        assertCleanLabels()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDrawingsStayAfterStopTakeoverAndHangUp() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.submitOrSteerPrompt("Label it")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        await draw(ctrl, adapter, "i1", "ink", ["strokes": [["shape": "label", "id": "note", "text": "Here", "points": [[0.3, 0.3]]],
                                                           ["shape": "circle", "points": [[0.4, 0.4], [0.5, 0.5]]]]])
        let visible = { (ctrl.renderSnapshot.labels.filter { !$0.isCancelled }.count, ctrl.renderSnapshot.strokes.filter { !$0.isCancelled }.count) }
        XCTAssertTrue(visible() == (1, 1))
        ctrl.pauseForPhysicalTakeover(reason: .escapeKey)
        playPen(ctrl)
        XCTAssertTrue(visible() == (1, 1), "takeover keeps finished drawings")
        ctrl.stopSession()
        playPen(ctrl)
        XCTAssertTrue(visible() == (1, 1), "Stop and hang-up keep them")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testPhaseAndLastProblemFollowTheTask() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins,
                       effect: { _, _ in ["effect": "refused", "code": "blocked_app", "reason": "blocked"] })
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        var phases: [AgentPhase] = []
        let watch = ctrl.$phase.sink { phases.append($0) }
        defer { watch.cancel() }
        XCTAssertEqual(ctrl.phase, .idle)
        ctrl.submitOrSteerPrompt("Click Notes")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        XCTAssertEqual(ctrl.phase, .thinking)

        let done = expectation(description: "receipt")
        ctrl.onActionReceipt = { _ in done.fulfill() }
        adapter.playReply("resp_c1", [("c1", "click", Self.norm(400, 350, in: Self.main))], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_c1","output":[{"type":"function_call"}]}}"#)
        await fulfillment(of: [done], timeout: 3)
        _ = await waitUntil { self.outputItem(ws, "c1") != nil }
        XCTAssertTrue(phases.contains(.acting))
        XCTAssertEqual(ctrl.phase, .thinking, "back to waiting on the model")
        XCTAssertEqual(ctrl.lastProblem, "That app is off limits.")

        adapter.playReply("resp_end", [])
        _ = await waitUntil { ctrl.phase == .idle }
        XCTAssertEqual(ctrl.phase, .idle, "the model finished the task")
        ctrl.submitOrSteerPrompt("Try again")
        XCTAssertNil(ctrl.lastProblem, "a new task clears it")
        ctrl.stopSession()
        XCTAssertEqual(ctrl.phase, .idle)
        await ctrl.stopLiveSession()
    }

    // MARK: - Recovery

    /// A live controller that recovers on its own, with fast countdowns.
    @MainActor
    private func recovering(_ d: MockComputahNDJSONTransport) async throws
        -> (LiveCompanionController, OpenAIResponsesWebSocketAdapter, MockLiveWebSocketTransport) {
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.autoRecover = true
        ctrl.countdownTickNS = 5_000_000
        ctrl.reconnectCountdownSeconds = 2
        ctrl.reconnectTimeoutMS = 300
        return (ctrl, adapter, ws)
    }

    private func sentTexts(_ ws: MockLiveWebSocketTransport) -> [String] {
        ws.sentJSONObjects().flatMap { (($0["input"] as? [[String: Any]]) ?? []) }
            .flatMap { (($0["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String } }
    }

    @MainActor
    func testRetryAfterCaptureFailureUsesTheEditedDraftOnce() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, _, ws) = try await live(d)
        ctrl.unsentText = "First draft"
        ctrl.issue = LiveIssue(.captureFailed)
        ctrl.promptText = "Corrected draft"
        let preloaded = await waitUntil { self.generateFalse(ws).count == 1 }
        XCTAssertTrue(preloaded)
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_pre"]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "resp_pre", "output": []]])
        ctrl.perform(.retry)
        let sent = await waitUntil(1) { !self.turns(ws).isEmpty }
        XCTAssertTrue(sent)
        XCTAssertNil(ctrl.issue)
        XCTAssertTrue(sentTexts(ws).contains { $0.contains("Corrected draft") })
        XCTAssertFalse(sentTexts(ws).contains { $0.contains("First draft") })
        XCTAssertEqual(turns(ws).count, 1)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testOfflineDuringCountdownDoesNotReconnectOrOverrideOfflineState() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, _, ws) = try await recovering(d)
        ctrl.handleSocketDropped()
        ctrl.networkPathChanged(online: false)
        let attempted = await waitUntil(0.2) { ws.connectCount > 1 || ctrl.issue?.kind != .offline }
        XCTAssertFalse(attempted)
        XCTAssertEqual(ctrl.issue?.kind, .offline)
        ctrl.stopSession()
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testOfflineMidTaskPausesThenReconnectsAndResumesWithAFreshScreenshot() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.systemWindowAt = { p in [Self.notes].first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Write a note")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        // A click is in progress when the network goes.
        adapter.playReply("resp_c1", [("c1", "click", Self.norm(400, 350, in: Self.main))], complete: false)
        _ = await waitUntil(5) { self.acts(d).count == 1 }

        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.issue?.kind, .offline)
        XCTAssertEqual(ctrl.issue?.title, "You’re offline")
        XCTAssertFalse(ctrl.isSessionRunning)
        let released = await waitUntil(5) { self.methods(d).contains("stop") }
        XCTAssertTrue(released, "held keys and buttons are released")

        let before = turns(ws).count
        ctrl.networkPathChanged(online: true)
        var sawCountdown = false
        let reconnected = await waitUntil(3) {
            if case .reconnecting? = ctrl.issue?.kind { sawCountdown = true }
            if ws.connectCount >= 2 && self.turns(ws).count == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_warm"]])
            }
            return ctrl.issue == nil && self.turns(ws).count > before
        }
        XCTAssertTrue(sawCountdown)
        XCTAssertTrue(reconnected, "\(String(describing: ctrl.issue))")
        let resumed = try XCTUnwrap(turns(ws).last)
        XCTAssertNil(resumed["previous_response_id"], "a new conversation on the new socket")
        let text = sentTexts(ws).last ?? ""
        XCTAssertTrue(text.contains("may already have taken effect") && text.contains("Write a note"), text)
        XCTAssertEqual(Self.contentTypes(resumed).last, "input_image")
        XCTAssertTrue(ctrl.isSessionRunning)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testReconnectCanBeCancelledAndGivesUpAfterRepeatedFailures() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, _, ws) = try await recovering(d)
        ctrl.submitOrSteerPrompt("Do it")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        ctrl.networkPathChanged(online: false)
        ctrl.networkPathChanged(online: true)
        _ = await waitUntil { if case .reconnecting? = ctrl.issue?.kind { return true }; return false }
        ctrl.perform(.cancelReconnect)
        XCTAssertNil(ctrl.issue)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(ws.connectCount, 1, "nothing reconnects after Cancel")

        // The server never answers: back off, then stop with Retry.
        ctrl.maxReconnectAttempts = 2
        ctrl.networkPathChanged(online: false)
        ctrl.networkPathChanged(online: true)
        let failed = await waitUntil(5) { ctrl.issue?.kind == .connectionFailed }
        XCTAssertTrue(failed)
        XCTAssertEqual(ctrl.issue?.actions, [.retry])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testADroppedSocketReconnectsOnItsOwn() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, _, ws) = try await recovering(d)
        ctrl.submitOrSteerPrompt("Keep going")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        ws.close()
        let countdown = await waitUntil { if case .reconnecting? = ctrl.issue?.kind { return true }; return false }
        XCTAssertTrue(countdown)
        let before = turns(ws).count
        let back = await waitUntil(3) {
            if ws.connectCount >= 2 && self.turns(ws).count == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_warm"]])
            }
            return ctrl.issue == nil && self.turns(ws).count > before
        }
        XCTAssertTrue(back, "and it picks the task up again")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testSlowRepliesTwiceInARowShowASlowConnection() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0, transcriber: OfflineStubTranscriber())
        ctrl.noteReplyLatency(5_000)
        XCTAssertNil(ctrl.issue)
        ctrl.noteReplyLatency(6_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection)
        XCTAssertEqual(ctrl.issue?.dismissible, true)
        ctrl.noteReplyLatency(900)
        XCTAssertNil(ctrl.issue, "cleared when replies are fast again")
    }

    @MainActor
    func testBackgroundSheetRefusalWaitsWithoutTakingFocusOrReplaying() async throws {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 320, height: 260))
        let hidden = TestBox(Set<Int>())
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes], closed: hidden) { _, _ in
            ["effect": "refused", "code": "background_unavailable", "reason": "modal control needs a foreground click"]
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.preferences.preferForegroundControl = false
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemWindowAt = { _ in sheet.info }
        ctrl.userIdleSeconds = { 3 }
        ctrl.movePointer = { _ in XCTFail("Background delivery moved the pointer") }
        await startTask(ctrl, "Review the pictures", on: ws)
        let click = try await receipt(ctrl, adapter, "blocked", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(click.refusalCode, "background_unavailable")
        adapter.playReply("finished", [])
        let waiting = await waitUntil { ctrl.waitingForDialog }
        XCTAssertTrue(waiting)
        let before = modelTurnCount(ws)
        ctrl.systemFocusedPID = { UInt32(sheet.pid) }
        ctrl.dialogClick(at: CGPoint(x: 400, y: 350))
        hidden.set([sheet.id])
        let resumed = await waitUntil { modelTurnCount(ws) > before }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), before + 1)
        XCTAssertEqual(acts(d).map(\.mode), ["background"])
        XCTAssertFalse(methods(d).contains("foreground"))
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogDismissalResumesOnlyAfterTheOriginalWindowReturns() async throws {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 320, height: 260))
        let hidden = TestBox(Set<Int>())
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes],
                       closed: hidden) { _, _ in
            ["effect": "refused", "code": "covered_target", "reason": "different focused window"]
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.userIdleSeconds = { 3 }
        ctrl.systemWindowAt = { _ in sheet.info }
        ctrl.systemFocusedPID = { UInt32(sheet.pid) }
        ctrl.takeoverQuietSeconds = 0.01
        await startTask(ctrl, "Organize the pictures", on: ws)
        try await receipt(ctrl, adapter, "blocked", "click", Self.norm(400, 350, in: Self.main))
        ctrl.noteReplyLatency(5_000)
        ctrl.noteReplyLatency(6_000)
        XCTAssertEqual(ctrl.issue?.kind, .slowConnection)
        adapter.playReply("no_more_calls", [])
        let waiting = await waitUntil { ctrl.waitingForDialog }
        XCTAssertTrue(waiting)
        XCTAssertTrue(ctrl.isSessionRunning)
        let before = modelTurnCount(ws)
        let deliveries = acts(d).count
        ctrl.dialogClick(at: CGPoint(x: 110, y: 110))
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(modelTurnCount(ws), before, "A click with the sheet still present is not clearance")
        func windowReads() -> Int {
            d.sentRequests.filter { $0["method"] as? String == "windows" }.count
        }
        let reads = windowReads()
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        let checkedWhileClosing = await waitUntil { windowReads() > reads }
        XCTAssertTrue(checkedWhileClosing)
        try await Task.sleep(for: .milliseconds(40))
        hidden.set([sheet.id])
        ctrl.systemWindowAt = { _ in Self.notes.info }
        let resumed = await waitUntil(2) { modelTurnCount(ws) > before }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), before + 1)
        XCTAssertEqual(ctrl.keyboardTarget?.windowID, Self.notes.info.windowID)
        XCTAssertTrue(sentTexts(ws).last?.contains("Organize the pictures") == true)
        XCTAssertTrue(Self.contentTypes(try XCTUnwrap(turns(ws).last)).contains("input_image"))
        XCTAssertEqual(acts(d).count, deliveries, "Never replay a click after the person dismissed the dialog")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogRecoveryCannotReviveStoppedWorkOrFollowADifferentWindow() async throws {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Dialog", rect: CGRect(x: 300, y: 220, width: 320, height: 260))
        let closed = TestBox(Set<Int>())
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes], closed: closed) { _, _ in
            ["effect": "refused", "code": "covered_target", "reason": "other window"]
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.userIdleSeconds = { 3 }
        ctrl.systemFocusedPID = { UInt32(sheet.pid) }
        ctrl.systemWindowAt = { _ in sheet.info }
        await startTask(ctrl, "Read the list", on: ws)
        try await receipt(ctrl, adapter, "denied", "click", Self.norm(400, 350, in: Self.main))
        adapter.playReply("blocked_done", [])
        let waiting = await waitUntil { ctrl.waitingForDialog }
        XCTAssertTrue(waiting)
        let count = modelTurnCount(ws)
        let point = CGPoint(x: 405, y: 355)
        ctrl.systemWindowAt = { _ in Self.mail.info }
        ctrl.dialogClick(at: point)
        closed.set([31])
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(modelTurnCount(ws), count)
        ctrl.systemWindowAt = { _ in Self.notes.info }
        ctrl.dialogClick(at: point)
        ctrl.triggerPhysicalTakeover(reason: .escapeKey)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(ctrl.waitingForDialog)
        XCTAssertEqual(modelTurnCount(ws), count)
        await ctrl.stopLiveSession()
    }

    @MainActor
    private func blockedDialog(tryParent: Bool = false) async throws
        -> (LiveCompanionController, MockLiveWebSocketTransport, Win, TestBox<Set<Int>>) {
        let sheet = Win(id: 31, pid: Self.notes.pid, title: "Print", rect: CGRect(x: 300, y: 220, width: 320, height: 260))
        let closed = TestBox(Set<Int>())
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes], closed: closed) { _, _ in
            ["effect": "refused", "code": "covered_target", "reason": "blocked"]
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.userIdleSeconds = { 3 }
        ctrl.systemFocusedPID = { UInt32(sheet.pid) }
        await startTask(ctrl, "Review the pictures", on: ws)
        try await receipt(ctrl, adapter, "busy", "click", Self.norm(400, 350, in: Self.main))
        if tryParent {
            let result = try await receipt(ctrl, adapter, "parent", "click", Self.norm(140, 130, in: Self.main))
            XCTAssertEqual(result.refusalCode, "covered_target")
        }
        adapter.playReply("finished", [])
        let waiting = await waitUntil { ctrl.waitingForDialog }
        XCTAssertTrue(waiting)
        return (ctrl, ws, sheet, closed)
    }

    @MainActor
    func testDialogStillBlocksARefusedClickOnItsParent() async throws {
        let (ctrl, ws, sheet, closed) = try await blockedDialog(tryParent: true)
        let count = modelTurnCount(ws)
        ctrl.systemWindowAt = { _ in sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([sheet.id])
        let resumed = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), count + 1)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogReturnRequiresFocusThenVerifiedDismissal() async throws {
        XCTAssertTrue(PhysicalInputMonitor.isDialogReturn(keyCode: 36, flags: []))
        XCTAssertTrue(PhysicalInputMonitor.isDialogReturn(keyCode: 76, flags: [.numericPad, .function]))
        for flag in [NSEvent.ModifierFlags.command, .option, .shift, .control] {
            XCTAssertFalse(PhysicalInputMonitor.isDialogReturn(keyCode: 36, flags: flag))
        }
        XCTAssertFalse(PhysicalInputMonitor.isDialogReturn(keyCode: 53, flags: []))
        let (ctrl, ws, sheet, closed) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemFrontWindow = { _ in sheet.info }
        ctrl.dialogReturn()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemFocusedPID = { UInt32(sheet.pid) }
        ctrl.systemFrontWindow = { _ in Self.notes.info }
        ctrl.dialogReturn()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemFrontWindow = { _ in sheet.info }
        ctrl.dialogReturn()
        await ctrl.dialogCheck?.value
        XCTAssertEqual(modelTurnCount(ws), count, "Return can merely change a field")
        ctrl.dialogReturn()
        closed.set([sheet.id])
        ctrl.systemFrontWindow = { _ in Self.notes.info }
        let resumed = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), count + 1)
        XCTAssertTrue(sentTexts(ws).last?.contains("Do not replay") == true)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogWaitSurvivesDisplayChangesAndTracksTheActualSheet() async throws {
        let (ctrl, ws, sheet, closed) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.handleDisplayReconfiguration()
        XCTAssertTrue(ctrl.waitingForDialog)
        let expanded = Win(id: 31, pid: sheet.pid, title: "Print", rect: CGRect(x: 280, y: 200, width: 560, height: 420))
        ctrl.systemWindowAt = { _ in expanded.info }
        ctrl.dialogClick(at: CGPoint(x: 770, y: 570))
        closed.set([sheet.id])
        let resumed = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), count + 1)
        XCTAssertFalse(ctrl.waitingForDialog)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogMovingBeforeDismissalRefreshesTheParentHitArea() async throws {
        let (ctrl, ws, sheet, closed) = try await blockedDialog()
        let count = modelTurnCount(ws)
        let moved = Win(id: sheet.id, pid: sheet.pid, title: "Print", rect: CGRect(x: 120, y: 160, width: 280, height: 200))
        ctrl.systemFrontWindow = { _ in moved.info }
        ctrl.handleDisplayReconfiguration()
        let updated = await waitUntil { ctrl.dialogBlock?.window.bounds.cgRect == moved.rect }
        XCTAssertTrue(updated)
        ctrl.systemWindowAt = { _ in Self.notes.info }
        ctrl.dialogClick(at: CGPoint(x: 560, y: 400))
        XCTAssertNil(ctrl.dialogCheck, "The old sheet area is stale")
        closed.set([sheet.id])
        ctrl.dialogClick(at: CGPoint(x: 150, y: 200))
        let resumed = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(resumed)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testNewRequestDuringDialogReplacesActiveGoal() async throws {
        let (ctrl, ws, _, _) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.submitOrSteerPrompt("Open Safari")
        let sent = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(sent)
        XCTAssertEqual(ctrl.taskText, "Open Safari")
        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.resumeTaskText, "Open Safari")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDialogFollowUpKeepsGoalForReconnect() async throws {
        let (ctrl, ws, _, _) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.submitOrSteerPrompt("Only the favorites")
        let sent = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(sent)
        XCTAssertFalse(ctrl.waitingForDialog)
        ctrl.networkPathChanged(online: false)
        XCTAssertEqual(ctrl.resumeTaskText, "Only the favorites")
        let before = modelTurnCount(ws)
        ctrl.networkPathChanged(online: true)
        let resumed = await waitUntil(3) {
            if ws.connectCount >= 2 && modelTurnCount(ws) == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "ctx_warm"]])
            }
            return ctrl.issue == nil && modelTurnCount(ws) > before
        }
        XCTAssertTrue(resumed)
        let text = try XCTUnwrap(sentTexts(ws).last)
        XCTAssertTrue(text.contains("Prior request for context only: Review the pictures"))
        XCTAssertTrue(text.contains("Do not resume it"))
        let taskLines = text.split(separator: "\n").filter { $0.hasPrefix("The task:") }
        XCTAssertEqual(taskLines, ["The task: Only the favorites"])
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTakeoverKeepsTheLatestMidTurnCorrection() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, adapter, ws) = try await recovering(d)
        let idle = TestBox(0.0)
        ctrl.userIdleSeconds = { idle.get() }
        await startTask(ctrl, "Find three pictures", on: ws)
        adapter.playReply("in_progress", [], complete: false)
        ctrl.submitOrSteerPrompt("Actually only use the favorites")
        try await Task.sleep(for: .milliseconds(80))
        let before = modelTurnCount(ws)
        ctrl.pauseForPhysicalTakeover(reason: .physicalClick)
        try await Task.sleep(for: .milliseconds(100))
        idle.set(3)
        let resumed = await waitUntil(2) { modelTurnCount(ws) > before }
        XCTAssertTrue(resumed)
        let text = try XCTUnwrap(sentTexts(ws).last)
        XCTAssertTrue(text.contains("Find three pictures"))
        XCTAssertTrue(text.contains("Actually only use the favorites"))
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testATakeoverPausesThenResumesAfterTheUserGoesQuiet() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes])
        let (ctrl, _, ws) = try await recovering(d)
        let idle = TestBox(0.0)
        ctrl.userIdleSeconds = { idle.get() }
        ctrl.submitOrSteerPrompt("Write a note")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let before = turns(ws).count

        ctrl.pauseForPhysicalTakeover(reason: .physicalClick)
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(turns(ws).count, before, "waits while the person is still using the Mac")
        idle.set(1.5)
        let resumed = await waitUntil(2) { self.turns(ws).count > before }
        XCTAssertTrue(resumed)
        XCTAssertTrue((sentTexts(ws).last ?? "").contains("paused because the person used the mouse or keyboard"))
        XCTAssertEqual(ctrl.haltState, .active)

        // Esc stops outright.
        let count = turns(ws).count
        ctrl.pauseForPhysicalTakeover(reason: .escapeKey)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(turns(ws).count, count)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testARevokedPermissionPausesWithItsSettingsButton() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins,
                       effect: { _, _ in ["effect": "refused", "code": "permission_denied", "reason": "accessibility"] })
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.submitOrSteerPrompt("Click Notes")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        adapter.playReply("resp_p", [("c1", "click", Self.norm(400, 350, in: Self.main))], complete: false)
        let paused = await waitUntil(3) { ctrl.issue?.kind == .accessibilityOff }
        XCTAssertTrue(paused)
        XCTAssertEqual(ctrl.issue?.actions, [.openAccessibilitySettings])
        XCTAssertEqual(ctrl.haltState, .pausedByTakeover)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTheSpendLimitPausesAndRaisingItContinues() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("limit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let ws = MockLiveWebSocketTransport()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: ws)
        let budget = LiveBudget(capUSD: 1, fileURL: url)
        adapter.budget = budget
        var prefs = CompanionPreferences()
        prefs.spendCapUSD = 1
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), budget: budget)
        ctrl.autoRecover = true
        ctrl.displayForNewTask = { 1 }
        let jpeg = try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40).flatMap { FrameChangeDetector.encodeJPEG(cgImage: $0) })
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, .zero) }
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
        try await adapter.ensureConnected()
        socket = ws
        ctrl.submitOrSteerPrompt("Click Notes")
        _ = await waitUntil { !self.turns(ws).isEmpty }

        // The reply that used up the budget asks for a click; its result can't be sent.
        budget.record(usage: ["input_tokens": 1_000_000, "output_tokens": 0], model: "gpt-6.1-terra", tier: .default)
        let limited = await waitUntil { ctrl.issue?.kind == .limitReached }
        XCTAssertTrue(limited)
        XCTAssertEqual(ctrl.issue?.actions, [.openSpendLimit])
        let sentBefore = ws.sentJSONObjects().count
        adapter.playReply("resp_c", [("c1", "click", Self.norm(400, 350, in: Self.main))], complete: false)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"resp_c","output":[{"type":"function_call"}]}}"#)
        _ = await waitUntil { adapter.unsentPayload != nil }
        XCTAssertNotNil(adapter.unsentPayload)
        XCTAssertEqual(ws.sentJSONObjects().count, sentBefore, "nothing goes out over the limit")

        ctrl.preferences.spendCapUSD = 5
        let continued = await waitUntil { answered(ws, "c1") }
        XCTAssertTrue(continued, "raising the limit sends what was waiting")
        XCTAssertNil(ctrl.issue)

        // A new task over the limit keeps its text.
        ctrl.preferences.spendCapUSD = 0.5
        ctrl.submitOrSteerPrompt("Another one")
        XCTAssertEqual(ctrl.unsentText, "Another one")
        XCTAssertEqual(ctrl.issue?.kind, .limitReached)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testLosingTheShownDisplayShowsABriefNotice() async throws {
        let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let box = TestBox([display(1, Self.main, main: true), display(2, left)])
        let d = driver(displays: [], windows: [], displaysBox: box)
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.submitOrSteerPrompt("Look left")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        await call(ctrl, adapter, "l1", "look", ["display": 2])
        XCTAssertEqual(ctrl.shownDisplayID, 2)
        box.set([display(1, Self.main, main: true)])
        ctrl.handleDisplayReconfiguration()
        let shown = await waitUntil { ctrl.issue?.kind == .displayChanged }
        XCTAssertTrue(shown)
        XCTAssertEqual(ctrl.issue?.dismissible, true)
        XCTAssertNotEqual(ctrl.shownDisplayID, 2, "it no longer looks at a display that is gone")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testATooLongRequestKeepsTheTextToEdit() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, _, ws) = try await recovering(d)
        ctrl.submitOrSteerPrompt("A very long request")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        ws.pushIncomingJSON(["type": "error", "error": ["code": "context_length_exceeded", "message": "Your input exceeds the context window"]])
        let raised = await waitUntil { ctrl.issue?.kind == .requestTooLong }
        XCTAssertTrue(raised)
        XCTAssertEqual(ctrl.unsentText, "A very long request")
        XCTAssertFalse(ctrl.issue?.title.contains("_") ?? true)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testADriverCrashRestartsItAndResumes() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, _, ws) = try await recovering(d)
        let fresh = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        ctrl.makeDriver = { ComputahProcessClient(transport: fresh) }
        ctrl.submitOrSteerPrompt("Write a note")
        _ = await waitUntil { !self.turns(ws).isEmpty }
        let before = turns(ws).count

        d.terminate()
        let restarting = await waitUntil { ctrl.issue?.kind == .driverRestarting }
        XCTAssertTrue(restarting)
        XCTAssertEqual(ctrl.issue?.title, "Restarting the controls")
        let resumed = await waitUntil(3) { ctrl.issue == nil && self.turns(ws).count > before }
        XCTAssertTrue(resumed, "\(String(describing: ctrl.issue))")
        XCTAssertTrue(ctrl.isLiveCapture)
        XCTAssertTrue((sentTexts(ws).last ?? "").contains("The controls restarted"))
        await ctrl.stopLiveSession()
    }

    /// Right after the person moves the pointer, the agent waits a moment before acting again.
    @MainActor
    func testActionsWaitOutTheQuietPeriodAfterThePersonsInput() async throws {
        let wins = [Self.notes]
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins)
        let (ctrl, adapter, _) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        ctrl.preferences.pointerQuietPeriodMS = 1_500
        let now = TestBox(LiveClock.monotonicNanoseconds())
        ctrl.coordinator.inputClock = { now.get() }
        await startTask(ctrl, "Click Notes", on: socket!)
        ctrl.triggerPhysicalTakeover(reason: .physicalPointerMoved)

        await startTask(ctrl, "Click Notes", on: socket!)
        let early = try await receipt(ctrl, adapter, "c_early", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(early.refusalCode, "quiet_period_active")
        XCTAssertTrue(acts(d).isEmpty)

        now.mutate { $0 += 1_400_000_000 }
        let still = try await receipt(ctrl, adapter, "c_still", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertEqual(still.refusalCode, "quiet_period_active")
        now.mutate { $0 += 200_000_000 }
        let later = try await receipt(ctrl, adapter, "c_later", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(later.ok, later.refusalCode ?? "")
        XCTAssertEqual(acts(d).count, 1)
        await ctrl.stopLiveSession()
    }

    // MARK: - Waiting for what an action set off

    /// A flat gray screenshot.
    private static func gray(_ level: CGFloat) -> Data {
        let ctx = CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: level, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        return FrameChangeDetector.encodeJPEG(cgImage: ctx.makeImage()!)!
    }

    /// The screenshot that went back with `callID`.
    private func sentImage(_ ws: MockLiveWebSocketTransport, _ callID: String) -> Data? {
        for msg in ws.sentJSONObjects() {
            for item in (msg["input"] as? [[String: Any]]) ?? [] where (item["call_id"] as? String) == callID {
                let url = ((item["output"] as? [[String: Any]]) ?? []).first { ($0["type"] as? String) == "input_image" }?["image_url"] as? String
                return url.flatMap(LiveCompanionController.imageData(fromDataURL:))
            }
        }
        return nil
    }

    /// Clicks once on a screen played by `screen(ms since the click landed)` and a page reported by
    /// `page(ms)`. Returns the screenshot sent back, the screen it should be, and how long the capture waited.
    @MainActor
    private func clickAndWatch(screen: @escaping @Sendable (Double?) -> Data,
                               page: (@Sendable (Double) -> PageState?)?) async throws -> (sent: Data?, waitedMS: Double) {
        let wins = [Self.notes]
        let clickedAt = TestBox<UInt64?>(nil)
        let d = driver(displays: [display(1, Self.main, main: true)], windows: wins,
                       effect: { _, _ in clickedAt.set(LiveClock.monotonicNanoseconds()); return nil })
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in wins.first { $0.rect.contains(p) }?.info }
        let since = { @Sendable in clickedAt.get().map { Double(LiveClock.monotonicNanoseconds() - $0) / 1e6 } }
        ctrl.displayScreenshotProvider = { _ in (screen(since()), 1440, 900, .zero) }
        ctrl.regionLuma = { _, _ in
            let jpeg = screen(since())
            return CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                .flatMap { FrameChangeDetector.lumaGrid(from: $0, columns: 64, rows: 48) }
        }
        if let page {
            ctrl.pageState = { pid in
                XCTAssertEqual(pid, 101, "reads the page of the app the agent acts in")
                return page(since() ?? 0)
            }
        }
        await startTask(ctrl, "Open the link", on: ws)
        let r = try await receipt(ctrl, adapter, "c1", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(r.ok)
        let step = try XCTUnwrap(ctrl.pendingStep)
        await ctrl.stopLiveSession()
        return (sentImage(ws, "c1"), Double((step.capturedNS ?? 0) - step.doneNS) / 1e6)
    }

    /// The defect: a link's page starts loading a moment after the click, so the screen is still at first, then
    /// it paints, then sits on a blank image slot until the image arrives. The model must get the finished page.
    @MainActor
    func testALinkThatLoadsLateIsShownOnceThePageHasFinished() async throws {
        let before = Self.gray(0.2), text = Self.gray(0.6), done = Self.gray(0.9)
        let (sent, waited) = try await clickAndWatch(
            screen: { ms in guard let ms else { return before }; return ms < 150 ? before : ms < 900 ? text : done },
            page: { ms in PageState(busy: ms >= 145 && ms < 900, title: ms < 150 ? "A" : "B", url: ms < 150 ? "a" : "b") })
        XCTAssertEqual(sent, done, "the model sees the finished page, not the one before the click or mid-load")
        XCTAssertLessThan(waited, 1_500, "sent soon after the page finished")
    }

    @MainActor
    func testAnEditThatShowsAtOnceIsSentAtOnce() async throws {
        let before = Self.gray(0.2), typed = Self.gray(0.5)
        let (sent, waited) = try await clickAndWatch(screen: { $0 == nil ? before : typed }, page: nil)
        XCTAssertEqual(sent, typed)
        XCTAssertLessThan(waited, 250, "a change already on screen only needs a short still check")
    }

    @MainActor
    func testAClickThatChangesNothingWaitsOnlyTheShortStartWindow() async throws {
        let still = Self.gray(0.2)
        let (sent, waited) = try await clickAndWatch(screen: { _ in still }, page: nil)
        XCTAssertEqual(sent, still)
        XCTAssertGreaterThan(waited, 100, "gives the change time to begin")
        XCTAssertLessThan(waited, 300, "then sends the unchanged screen instead of waiting on")
        let page = PageState(busy: false, title: "A", url: "a")
        let (_, webWaited) = try await clickAndWatch(screen: { _ in still }, page: { _ in page })
        XCTAssertGreaterThan(webWaited, 380, "a page gets longer to start loading")
        XCTAssertLessThan(webWaited, 700)
    }

    @MainActor
    func testEndlessMotionIsCapped() async throws {
        let page = PageState(busy: false, title: "Video", url: "v")
        // Every sample differs from the last, so the motion never looks still whatever the sampling rate.
        let samples = TestBox(0)
        let motion = try await clickAndWatch(screen: { ms in
            guard ms != nil else { return Self.gray(0.3) }
            let n = samples.mutate { n -> Int in n += 1; return n }
            return Self.gray(0.1 + CGFloat(n % 2) * 0.5)
        }, page: { _ in page })
        XCTAssertGreaterThan(motion.waitedMS, 1_400)
        XCTAssertLessThan(motion.waitedMS, 2_200, "video or a spinner never stalls the step for long")
    }
}


extension LiveBehaviorTests {
    @MainActor
    func testAfterAnsweringAQuestionKeysGoBackToTheDocumentClickedBefore() async throws {
        let question = Win(id: 11, pid: 101, title: "", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        for (clicksDocument, reached) in [(true, ["lease-10", "lease-11", "lease-10"]), (false, ["lease-11"])] {
            let closed = TestBox<Set<Int>>([])
            let d = driver(displays: [display(1, Self.main, main: true)], windows: [question, Self.notes], closed: closed) { lease, _ in
                if lease == "lease-11" { closed.set([question.id]) }
                return nil
            }
            let (ctrl, adapter, ws) = try await recovering(d)
            ctrl.systemWindowAt = { p in closed.get().isEmpty && question.rect.contains(p) ? question.info : Self.notes.info }
            await startTask(ctrl, "Save this document", on: ws)
            if clicksDocument { try await receipt(ctrl, adapter, "doc", "click", Self.norm(650, 550, in: Self.main)) }
            try await receipt(ctrl, adapter, "ok", "click", Self.norm(400, 300, in: Self.main))
            let key = try await receipt(ctrl, adapter, "save", "key", ["keys": "cmd+s"])
            XCTAssertEqual(key.refusalCode, clicksDocument ? nil : "no_focused_window")
            XCTAssertEqual(acts(d).map(\.lease), reached)
            await ctrl.stopLiveSession()
        }
    }

    @MainActor
    func testBackgroundShortcutFollowsNewSheetAndWaitsOnRefusal() async throws {
        let sheet = Win(id: 11, pid: 101, title: "Save", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        let hidden = TestBox<Set<Int>>([sheet.id])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes], offSpace: hidden) { lease, _ in
            lease == "lease-11" ? ["effect": "refused", "code": "background_unavailable", "reason": "attached sheet needs foreground keys"] : nil
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.preferences.preferForegroundControl = false
        ctrl.movePointer = { _ in XCTFail("A background action moved the pointer") }
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemWindowAt = { _ in Self.notes.info }
        await startTask(ctrl, "Save this document", on: ws)
        try await receipt(ctrl, adapter, "notes", "click", Self.norm(650, 550, in: Self.main))
        try await receipt(ctrl, adapter, "show", "key", ["keys": "cmd+s"])
        hidden.set([])
        let key = try await receipt(ctrl, adapter, "choose", "key", ["keys": "return"])
        XCTAssertEqual(key.refusalCode, "background_unavailable")
        XCTAssertEqual(acts(d).map(\.lease), ["lease-10", "lease-10", "lease-11"])
        adapter.playReply("finished", [])
        let waiting = await waitUntil { ctrl.waitingForDialog }
        XCTAssertTrue(waiting)
        XCTAssertFalse(methods(d).contains("foreground"))
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testForegroundAllowedRetriesOnlyTheRefusedSheetClickAndReleasesFocus() async throws {
        let sheet = Win(id: 11, pid: 101, title: "Print", rect: CGRect(x: 200, y: 150, width: 400, height: 250))
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [sheet, Self.notes]) { _, n in
            n == 1 ? ["effect": "refused", "code": "background_unavailable", "reason": "modal control needs a foreground click"] : nil
        }
        let (ctrl, adapter, ws) = try await recovering(d)
        ctrl.preferences.preferForegroundControl = true
        ctrl.movePointer = { _ in }
        ctrl.systemFocusedPID = { UInt32(Self.mail.pid) }
        ctrl.systemWindowAt = { _ in sheet.info }
        await startTask(ctrl, "Show details", on: ws)
        let click = try await receipt(ctrl, adapter, "details", "click", Self.norm(400, 350, in: Self.main))
        XCTAssertTrue(click.ok)
        XCTAssertEqual(acts(d).map(\.mode), ["background", "foreground"])
        XCTAssertEqual(acts(d).map(\.lease), ["lease-11", "lease-11"])
        XCTAssertEqual(methods(d).filter { $0.contains("foreground") }, ["foreground", "end_foreground"])
        await ctrl.stopLiveSession()
    }
}

extension LiveBehaviorTests {
    @MainActor
    func testPendingDismissalSurvivesDisplayChangeExactlyOnce() async throws {
        let (ctrl, ws, sheet, closed) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.systemWindowAt = { _ in sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([sheet.id])
        ctrl.handleDisplayReconfiguration()
        ctrl.handleDisplayReconfiguration()
        let resumed = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(resumed)
        XCTAssertEqual(modelTurnCount(ws), count + 1)
        XCTAssertFalse(ctrl.waitingForDialog)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testDisplayChangeDoesNotCreateADismissalOrOutliveStop() async throws {
        let (ctrl, ws, sheet, closed) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.handleDisplayReconfiguration()
        XCTAssertNil(ctrl.dialogCheck)
        ctrl.systemWindowAt = { _ in sheet.info }
        ctrl.dialogClick(at: CGPoint(x: 405, y: 355))
        closed.set([sheet.id])
        ctrl.handleDisplayReconfiguration()
        let pending = ctrl.dialogCheck
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        await pending?.value
        XCTAssertEqual(modelTurnCount(ws), count)
        XCTAssertFalse(ctrl.waitingForDialog)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testPriorDialogContextIsConsumedOnceAndClearedOnStop() async throws {
        let (ctrl, ws, _, _) = try await blockedDialog()
        let count = modelTurnCount(ws)
        ctrl.submitOrSteerPrompt("Only the favorites")
        let sent = await waitUntil { modelTurnCount(ws) > count }
        XCTAssertTrue(sent)
        ctrl.networkPathChanged(online: false)
        let before = modelTurnCount(ws)
        ctrl.networkPathChanged(online: true)
        let resumed = await waitUntil(3) {
            if ws.connectCount >= 2 && modelTurnCount(ws) == before {
                ws.pushIncomingJSON(["type": "response.created", "response": ["id": "warm"]])
            }
            return ctrl.issue == nil && modelTurnCount(ws) > before
        }
        XCTAssertTrue(resumed)
        XCTAssertTrue(sentTexts(ws).last?.contains("Prior request for context only") == true)
        XCTAssertNil(ctrl.priorDialogContext)
        ctrl.priorDialogContext = "Previous task"
        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        XCTAssertNil(ctrl.priorDialogContext)
        await ctrl.stopLiveSession()
    }
}

/// Found by reading the harness end to end: ways it did the wrong thing, or stopped doing anything.
extension LiveBehaviorTests {
    @MainActor
    func testSendOnAnotherDesktopIsNotPressedWithoutAReview() async throws {
        let away = TestBox<Set<Int>>([])
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes], offSpace: away,
                       elements: [10: [Self.element(2, "AXButton", "Send", CGRect(x: 150, y: 150, width: 80, height: 30)),
                                       Self.element(4, "AXButton", "Replace", CGRect(x: 300, y: 150, width: 80, height: 30)),
                                       Self.element(3, "AXTextArea", "Reply", CGRect(x: 150, y: 400, width: 300, height: 40), verbs: ["type"])]])
        let (ctrl, adapter, ws) = try await live(d)
        ctrl.systemWindowAt = { p in away.get().isEmpty && Self.notes.rect.contains(p) ? Self.notes.info : nil }
        await startTask(ctrl, "Write in Notes", on: ws)
        await call(ctrl, adapter, "c_notes", "click", Self.norm(400, 350, in: Self.main))
        away.set([10])
        await call(ctrl, adapter, "k_esc", "key", ["keys": "escape"])
        let n = acts(d).count
        let send = try await receipt(ctrl, adapter, "c_send", "click", Self.norm(190, 165, in: Self.notes.rect))
        XCTAssertEqual(send.refusalCode, "needs_review")
        let replace = try await receipt(ctrl, adapter, "c_replace", "click", Self.norm(340, 165, in: Self.notes.rect))
        XCTAssertEqual(replace.refusalCode, "needs_review", "it may be about a file")
        var reply = Self.norm(190, 415, in: Self.notes.rect)
        reply["text"] = "hello"; reply["submit"] = true
        let typed = try await receipt(ctrl, adapter, "c_reply", "type", reply)
        XCTAssertEqual(typed.refusalCode, "needs_review")
        XCTAssertEqual(acts(d).count, n)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testALineThatIsNoActionStopsTheScriptInsteadOfVanishing() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        adapter.playReply("r", [("s1", "act", ["script": "fill 360 225 Hi Ann\nThanks for the notes\nkey return"])])
        let answered = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(acts(d).map(\.action), ["click", "type_text"], "Return would have sent half a message")
        let out = try XCTUnwrap(outputItem(ws, "s1"))
        XCTAssertTrue(out.text.contains("Thanks for the notes") && out.text.contains("not done"), out.text)
        XCTAssertTrue(out.image)
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testTheSecondLineRunsWhileALongThirdIsStillBeingWritten() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.output_item.added","item":{"id":"i","type":"function_call","call_id":"s1","name":"act"}}"#)
        adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.delta","item_id":"i","delta":"{\"script\":\"click 360 225\\nclick 500 400\\ntype Once upon"}"#)
        let both = await waitUntil(1.5) { self.acts(d).count == 2 }
        XCTAssertTrue(both, "ran \(acts(d).count)")
        // Slower than the old limit of two seconds twice over: the last line must still count.
        try await Task.sleep(for: .milliseconds(4_300))
        let args = #"{"script":"click 360 225\nclick 500 400\ntype Once upon a time"}"#
        adapter.handleServerEventJSON(String(data: try JSONSerialization.data(withJSONObject:
            ["type": "response.function_call_arguments.done", "item_id": "i", "arguments": args]), encoding: .utf8)!)
        adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"r"}}"#)
        let answered = await waitUntil(4) { self.outputItem(ws, "s1") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(acts(d).map(\.action), ["click", "click", "type_text"], outputItem(ws, "s1")?.text ?? "")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testATooLongConversationStartsOverOnceAndThenAsksForAShorterRequest() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, adapter, ws) = try await recovering(d)
        await startTask(ctrl, "Sort the list", on: ws)
        adapter.playReply("first", [("w", "wait", ["seconds": 0])])
        let went = await waitUntil(3) { self.outputItem(ws, "w") != nil }
        XCTAssertTrue(went)
        adapter.playReply("old", [], complete: false)
        let before = turns(ws).count
        let tooLong: [String: Any] = ["type": "response.failed", "response": ["id": "old", "error": ["code": "context_length_exceeded", "message": "too long"]]]
        ws.pushIncomingJSON(tooLong)
        let again = await waitUntil(3) { self.turns(ws).count == before + 1 }
        XCTAssertTrue(again)
        let fresh = try XCTUnwrap(turns(ws).last)
        XCTAssertNil(fresh["previous_response_id"], "a new conversation, not the long one")
        XCTAssertTrue("\(fresh)".contains("Sort the list"))
        XCTAssertNil(ctrl.issue)
        ws.pushIncomingJSON(["type": "error", "error": ["code": "context_length_exceeded", "message": "too long"]])
        let told = await waitUntil(3) { ctrl.issue?.kind == .requestTooLong }
        XCTAssertTrue(told)
        XCTAssertFalse(adapter.isBusy, "the next request must not queue behind one that was refused")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testWordsARunningReplyCouldNotTakeAreSaidAgain() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, adapter, ws) = try await live(d)
        await startTask(ctrl, "Write a title", on: ws)
        adapter.playReply("r1", [], complete: false)
        ctrl.submitOrSteerPrompt("make it bold")
        let steered = await waitUntil(3) { ws.sentJSONObjects().contains { $0["type"] as? String == "response.steer" } }
        XCTAssertTrue(steered)
        let steer = try XCTUnwrap(ws.sentJSONObjects().last { $0["type"] as? String == "response.steer" })
        ws.pushIncomingJSON(["type": "response.steer.failed", "error": ["code": "too_many_pending_steers", "message": "x"],
                             "steer": ["id": "s", "previous_response_id": "r1", "input": steer["input"] ?? []]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "r1", "output": []]])
        let said = await waitUntil(3) { self.turns(ws).last.map { "\($0)".contains("make it bold") } == true }
        XCTAssertTrue(said)
        XCTAssertTrue(ctrl.isSessionRunning, "not done before the last words are")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testABusyModelIsAskedAgainAndThenByTheButton() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [])
        let (ctrl, _, ws) = try await recovering(d)
        await startTask(ctrl, "Sort the list", on: ws)
        let asked = { self.sentTexts(ws).filter { $0.contains("Sort the list") }.count }
        for time in 1...2 {
            ws.pushIncomingJSON(["type": "error", "error": ["code": "service_unavailable", "message": "busy"]])
            let connects = ws.connectCount
            let again = await waitUntil(3) {
                if ws.connectCount > connects { ws.pushIncomingJSON(["type": "response.created", "response": ["id": "warm\(time)"]]) }
                return asked() == time + 1
            }
            XCTAssertTrue(again, "\(time): \(asked())")
        }
        ws.pushIncomingJSON(["type": "error", "error": ["code": "service_unavailable", "message": "busy"]])
        let told = await waitUntil(3) { ctrl.issue?.kind == .serviceUnavailable }
        XCTAssertTrue(told)
        let connects = ws.connectCount
        ctrl.retryConnection()
        let resumed = await waitUntil(3) {
            if ws.connectCount > connects { ws.pushIncomingJSON(["type": "response.created", "response": ["id": "warm"]]) }
            return asked() == 4
        }
        XCTAssertTrue(resumed, "Try again goes on with the task")
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testAHelperSeesTheScreenAndTypesOnlyWhereItClicked() async throws {
        let d = driver(displays: [display(1, Self.main, main: true)], windows: [Self.notes, Self.mail])
        let jpeg = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40))))
        var prefs = CompanionPreferences()
        prefs.model = .preferredTerraFast
        let ctrl = LiveCompanionController(preferences: prefs, deltaIntervalMS: 0, modelAdapter: OpenAIResponsesWebSocketAdapter(
            configuration: prefs.model, transport: MockLiveWebSocketTransport()), transcriber: OfflineStubTranscriber(), runtimeAPIKey: "test")
        ctrl.userIdleSeconds = { 10 }
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (jpeg, 1440, 900, .zero) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: d))
        let helper = MockLiveWebSocketTransport()
        ctrl.helperTransportFactory = { helper }
        ctrl.systemWindowAt = { p in [Self.notes, Self.mail].first { $0.rect.contains(p) }?.info }
        ctrl.systemFocusedPID = { 101 }
        ctrl.focusedField = { _ in ControlUnderPoint(role: "AXTextArea", name: "Reply", frame: .zero, isControl: true, value: "hello") }
        _ = try? await ctrl.observeScreen()
        let shown = try XCTUnwrap(ctrl.coordinator.latestObservation).frameID
        _ = ctrl.spawnHelper(name: "Notes", task: "Find the invoice")
        let first = await waitUntil(3) { !self.turns(helper).isEmpty }
        XCTAssertTrue(first)
        XCTAssertTrue(turns(helper).first.map { "\($0)".contains("input_image") } == true, "a helper must not work blind")
        for (id, name, args) in [("t", "type", ["text": "hello"]), ("c", "click", Self.norm(1100, 350, in: Self.main)), ("t2", "type", ["text": "hello"]), ("r", "key", ["keys": "return"])] as [(String, String, [String: Any])] {
            helper.pushIncomingJSON(["type": "response.created", "response": ["id": "r\(id)"]])
            helper.pushIncomingJSON(["type": "response.output_item.added", "item": ["id": "i\(id)", "type": "function_call", "call_id": id, "name": name]])
            // Streamed the way a server does: the point is known, and sent ahead, before the call is complete.
            let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            helper.pushIncomingJSON(["type": "response.function_call_arguments.delta", "item_id": "i\(id)", "delta": json])
            helper.pushIncomingJSON(["type": "response.function_call_arguments.done", "item_id": "i\(id)", "arguments": json])
            helper.pushIncomingJSON(["type": "response.completed", "response": ["id": "r\(id)"]])
            let done = await waitUntil(3) { self.outputItem(helper, id) != nil }
            XCTAssertTrue(done, id)
        }
        XCTAssertTrue(outputItem(helper, "t")?.text.contains("no_focused_window") == true, outputItem(helper, "t")?.text ?? "")
        XCTAssertEqual(outputItem(helper, "c")?.image, true)
        XCTAssertTrue(outputItem(helper, "r")?.text.contains("review_required") == true, "a helper can't ask, so it can't send")
        XCTAssertEqual(Set(acts(d).map(\.lease)), ["lease-20"], "nothing in Notes, where the person is typing")
        XCTAssertEqual(acts(d).map(\.action), ["click", "type_text"])
        XCTAssertEqual(ctrl.coordinator.latestObservation?.frameID, shown, "the main agent's view stays its own")
        await ctrl.stopLiveSession()
    }

    func testEverythingThatCostsMoneyIsCounted() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).json")
        let budget = LiveBudget(capUSD: 10, fileURL: file)
        // A minute of talking, then a long silence with the mic left on.
        let ws = MockLiveWebSocketTransport()
        let ear = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: "sk-test", transport: ws)
        ear.budget = budget
        try await ear.start()
        func chunk(_ speech: Bool) -> AudioChunk {
            AudioChunk(sequence: 1, captureMonotonicNS: 1, sampleRate: 24_000, pcm16Data: Data(count: 48_000), isSpeech: speech)
        }
        for n in 0..<60 { await ear.appendAudioChunk(chunk(true), speechOnset: n == 0) }
        await ear.commitTurn(endedAtMonotonicNS: 2)
        for _ in 0..<600 { await ear.appendAudioChunk(chunk(false), speechOnset: false) }
        let sent = ws.sentJSONObjects().count
        await ear.appendAudioChunk(chunk(true), speechOnset: true)
        XCTAssertEqual(ws.sentJSONObjects().dropFirst(sent).compactMap { $0["type"] as? String },
                       ["input_audio_buffer.clear", "input_audio_buffer.append", "input_audio_buffer.append"], "the moment before they spoke goes too")
        await ear.stop()
        XCTAssertEqual(budget.spentUSD, 0.017 * 1.3, accuracy: 0.017 * 0.1, "ten minutes of silence are not paid for")

        let before = budget.spentUSD
        let small = PillSummarizer(fetch: { req in
            (Data(#"{"output_text":"yes","usage":{"input_tokens":1000000,"output_tokens":1000000}}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        small.budget = budget
        _ = await small.readAnswer("sure", card: "Send", apiKey: "sk-test")
        XCTAssertEqual(budget.spentUSD - before, 0.6, accuracy: 0.001)
        // A server elsewhere is asked what each reply cost; one on this Mac costs nothing.
        for (url, asks) in [("https://llm.example.com/v1", true), ("http://127.0.0.1:1234/v1", false)] {
            var model = ModelConfiguration.defaultLocalCompatible
            model.endpointURL = url
            XCTAssertEqual(HTTPRequestBody(configuration: model, instructions: "", allowHelpers: false).encode([])["stream_options"] != nil, asks, url)
        }
        try? FileManager.default.removeItem(at: file)
    }

    /// The model forgets to ask. In a chat, Return is the Send button.
    @MainActor
    func testReturnThatWouldSendAsksFirstAndAnyOtherReturnDoesNot() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        let field = TestBox(ControlUnderPoint(role: "AXTextArea", name: "Message #general", frame: .zero, isControl: true, value: "Lunch?"))
        ctrl.focusedField = { _ in field.get() }
        adapter.playReply("r0", [("s0", "act", ["script": "click 360 225"])])
        let clicked = await waitUntil(3) { self.outputItem(ws, "s0") != nil }
        XCTAssertTrue(clicked)
        var pressed = 0
        for (n, (name, value, keys, asks)) in [("Message #general", "Lunch?", "return", true), ("Write a reply", "ok", "cmd+return", true), ("Mesaj yaz", "selam", "enter", true),
                                              ("Message #general", "", "return", false), ("Search messages", "Bob", "return", false), ("Message Body", "Dear Sam,", "return", false),
                                              ("Message Body", "Dear Sam,", "cmd+return", true), ("Subject", "Hi", "cmd+return", true), ("Subject", "Hi", "super+return", true), ("To recipients", "Ann", "enter", false),
                                              ("Address and search bar", "example.com", "enter", false), ("Message #general", "Lunch?", "shift+return", false)].enumerated() {
            field.set(ControlUnderPoint(role: "AXTextArea", name: name, frame: .zero, isControl: true, value: value))
            adapter.playReply("r\(n + 1)", [("k\(n)", "act", ["script": "key \(keys)"])])
            let answered = await waitUntil(3) { self.outputItem(ws, "k\(n)") != nil }
            XCTAssertTrue(answered)
            if !asks { pressed += 1 }
            XCTAssertEqual(acts(d).filter { $0.action == "press_key" }.count, pressed, "\(name) \(keys)")
            XCTAssertEqual(outputItem(ws, "k\(n)")?.text.contains("needs_review"), asks, name)
        }
        await ctrl.stopLiveSession()
    }

    /// In a chat box plain Return sends. A message of two paragraphs must not go out after the first.
    @MainActor
    func testLineBreaksInAChatDoNotSendWhatIsTypedSoFar() async throws {
        let (ctrl, adapter, ws, d) = try await scripted(screen: TestBox(Self.screen([])))
        let field = TestBox(ControlUnderPoint(role: "AXTextArea", name: "Message #general", frame: .zero, isControl: true))
        ctrl.focusedField = { _ in field.get() }
        for (n, (name, soft)) in [("Message #general", true), ("Document body", false)].enumerated() {
            field.set(ControlUnderPoint(role: "AXTextArea", name: name, frame: .zero, isControl: true))
            adapter.playReply("r\(n)", [("t\(n)", "act", ["script": "click 360 225\ntype Hi all,\\nlunch at one"])])
            let answered = await waitUntil(3) { self.outputItem(ws, "t\(n)") != nil }
            XCTAssertTrue(answered)
            let typed = d.sentRequests.compactMap { ($0["params"] as? [String: Any])?["kind"] as? [String: Any] }.last { $0["action"] as? String == "type_text" }
            XCTAssertEqual(typed?["text"] as? String, "Hi all,\nlunch at one")
            XCTAssertEqual(typed?["soft_line_breaks"] as? Bool, soft, name)
        }
        await ctrl.stopLiveSession()
    }

    @MainActor
    func testATaskThatEndsOnAFailedStepSaysSo() async throws {
        for fails in [true, false] {
            let (ctrl, adapter, ws, _) = try await scripted(screen: TestBox(Self.screen([])))
            ctrl.controlAt = Self.controls([("AXButton", "Send", CGRect(x: 600, y: 300, width: 80, height: 30))])
            adapter.playReply("r1", [("s1", "act", ["script": "click 640 315"])])
            let refused = await waitUntil(3) { self.outputItem(ws, "s1") != nil }
            XCTAssertTrue(refused)
            if !fails {
                adapter.playReply("r2", [("s2", "act", ["script": "click 200 600"])])
                let worked = await waitUntil(3) { self.outputItem(ws, "s2") != nil }
                XCTAssertTrue(worked)
            }
            adapter.playReply("end", [])
            let ended = await waitUntil(3) { !ctrl.isSessionRunning }
            XCTAssertTrue(ended)
            XCTAssertEqual(ctrl.issue?.kind, fails ? .notFinished : nil)
            await ctrl.stopLiveSession()
        }
    }

    func testSendButtonsAreKnownInOtherLanguages() {
        for name in ["Gönder", "Enviar mensaje", "Supprimer", "Jetzt kaufen", "发送", "削除", "보내기", "Send"] { XCTAssertTrue(LiveSessionCoordinator.isConsequential(label: name), name) }
        for name in ["Kaydet", "Guardar", "Silver plan", "Öğeler", "下载", "Search"] { XCTAssertFalse(LiveSessionCoordinator.isConsequential(label: name), name) }
    }
}

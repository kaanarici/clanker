import AppKit
import Combine
import CoreGraphics
import Foundation
import XCTest
@testable import ClankerCore

/// A whole live session on a scripted driver and a mock Terra socket, for the `Live…Tests`. Nothing touches the real
/// screen, pointer, keyboard or network: displays, windows, focus and pointer moves are all injected.
/// `live`, `scripted` or `recovering` starts one; it ends with the test, or when the next one starts.
@MainActor
class LiveTestCase: XCTestCase {
    struct Win {
        let id: Int, pid: Int, title: String, rect: CGRect
        var info: ComputahWindowInfo {
            ComputahWindowInfo(windowID: UInt64(id), pid: UInt32(pid), title: title, bounds: ComputahRect(cgRect: rect))
        }
    }

    struct Act {
        let lease: String, action: String, mode: String, snapshot: String, chord: String?
        let target: [String: Any]?
        var x: Double { target?["x"] as? Double ?? .nan }
        var y: Double { target?["y"] as? Double ?? .nan }
        var element: Int? { (target?["element_id"] as? NSNumber)?.intValue }
    }

    nonisolated static let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    nonisolated static let left = CGRect(x: -1440, y: 0, width: 1440, height: 900)
    nonisolated static let notes = Win(id: 10, pid: 101, title: "Notes", rect: CGRect(x: 100, y: 100, width: 600, height: 500))
    nonisolated static let mail = Win(id: 20, pid: 102, title: "Mail", rect: CGRect(x: 800, y: 100, width: 600, height: 500))
    nonisolated static let search = Win(id: 30, pid: 103, title: "Search", rect: CGRect(x: 500, y: 700, width: 600, height: 300))
    /// One window that fills a small display, for scripts: a screenshot pixel is a point.
    nonisolated static let page = CGRect(x: 0, y: 0, width: 1440, height: 900)
    nonisolated static let window = Win(id: 10, pid: 101, title: "Shop", rect: page)

    private(set) var ctrl: LiveCompanionController!
    private(set) var adapter: OpenAIResponsesWebSocketAdapter!
    private(set) var ws: MockLiveWebSocketTransport!
    private(set) var d: MockComputahNDJSONTransport!
    private(set) var labels: [String] = []
    private var labelWatch: AnyCancellable?

    override func tearDown() async throws {
        await ctrl?.stopLiveSession()
        (ctrl, adapter, ws, d, labelWatch) = (nil, nil, nil, nil, nil)
    }

    // MARK: - The desk

    nonisolated static func rect(_ r: CGRect) -> [String: Any] { ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height] }

    nonisolated static func display(_ id: Int, _ r: CGRect, main: Bool = false) -> [String: Any] {
        ["display_id": id, "bounds": rect(r), "visible_bounds": rect(r), "scale": 2.0, "is_main": main]
    }

    nonisolated static func element(_ id: Int, _ role: String, _ label: String, _ r: CGRect, verbs: [String] = ["click"], flags: [String] = []) -> [String: Any] {
        ["element_id": id, "element_token": "el-\(id)-t", "role": role, "label": label, "bounds": rect(r), "verbs": verbs, "flags": flags]
    }

    /// A scripted driver: one lease per window, observe reports the window's bounds at 1 pixel per point,
    /// and every act is confirmed unless `effect` overrides it (given the lease and the 1-based act number).
    /// Windows whose ids are in `offSpace` are listed on another Space; observe returns `elements` per
    /// window id, and a window screenshot when asked for one.
    func driver(_ windows: [Win] = [], displays: TestBox<[[String: Any]]> = TestBox([display(1, main, main: true)]),
                offSpace: TestBox<Set<Int>> = TestBox([]), closed: TestBox<Set<Int>> = TestBox([]), elements: [Int: [[String: Any]]] = [:],
                fields: TestBox<[[String: Any]]>? = nil, typing: TestBox<Int> = TestBox(0),
                effect: (@Sendable (String, Int) -> [String: Any]?)? = nil) -> MockComputahNDJSONTransport {
        let actCount = TestBox(0), observeCount = TestBox(0), shot = FrameChangeDetector.makeSyntheticJPEG()
        nonisolated(unsafe) let elements = elements
        return MockComputahNDJSONTransport { req in
            let reqID = (req["request_id"] as? String) ?? "req"
            let params = (req["params"] as? [String: Any]) ?? [:]
            func ok(_ result: Any) -> [[String: Any]] { [["type": "result", "request_id": reqID, "ok": true, "result": result]] }
            func app(_ pid: Int) -> [String: Any] { ["app_id": "app.\(pid)", "name": "App\(pid)", "pid": pid, "active": true, "hidden": false] }
            let wid = (params["window_id"] as? NSNumber)?.intValue ?? 0
            let leaseID = (params["lease_id"] as? String) ?? "lease-\(wid)"
            switch (req["method"] as? String) ?? "" {
            case "health":
                return ok(["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                           "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                           "screen_locked": false, "secure_input_active": false, "responsible_self": false]])
            case "displays":
                return ok(displays.get())
            case "apps":
                return ok(Set(windows.map(\.pid)).map(app))
            case "windows":
                let away = offSpace.get(), gone = closed.get()
                return ok(windows.filter { !gone.contains($0.id) }.map {
                    ["window_id": $0.id, "pid": $0.pid, "title": $0.title, "bounds": Self.rect($0.rect), "focused": false, "selectable": true,
                     "minimized": false, "on_screen": !away.contains($0.id), "off_space": away.contains($0.id), "layer": 0] as [String: Any]
                })
            case "start":
                return ok(["lease_id": "lease-\(wid)", "generation": 1, "window_id": wid, "delivery_mode": "background",
                           "app": app((params["pid"] as? NSNumber)?.intValue ?? 0)])
            case "observe":
                let n = observeCount.mutate { n -> Int in n += 1; return n }
                let window = windows.first { $0.id == wid }, bounds = Self.rect(window?.rect ?? CGRect(x: 0, y: 0, width: 10, height: 10))
                var result: [String: Any] = [
                    "snapshot_id": "snap-\(wid)-\(n)", "lease_id": leaseID, "generation": 1, "window_id": wid, "title": window?.title ?? "", "bounds": bounds,
                    "scale_x": 1.0, "scale_y": 1.0, "root_kind": "window", "elements": fields?.get() ?? elements[wid] ?? [], "elapsed_ms": 1]
                if (params["include_screenshot"] as? Bool) == true {
                    result["screenshot"] = ["data_url": "data:image/jpeg;base64,\(shot.base64EncodedString())", "width": 600, "height": 500,
                                            "scale_x": 1.0, "scale_y": 1.0, "window_id": wid, "captured_bounds": bounds]
                }
                return ok(result)
            case "act":
                let n = actCount.mutate { n -> Int in n += 1; return n }
                let result: [String: Any] = ["snapshot_id": params["snapshot_id"] ?? "", "lease_id": leaseID, "generation": 1,
                                             "delivery_mode": params["delivery_mode"] ?? "background", "effect": "confirmed", "evidence": [], "elapsed_ms": 1]
                return ok(result.merging(effect?(leaseID, n) ?? [:]) { $1 })
            case "foreground" where typing.mutate({ n -> Int in n -= 1; return n }) >= 0:
                return [["type": "result", "request_id": reqID, "ok": false,
                         "error": ["code": "driver_error", "refusal": "user_active", "message": "wait for typing to stop"]]]
            case "foreground": return ok(["foreground_id": "fg-\(leaseID)", "lease_id": leaseID, "active": true])
            case "end_foreground": return ok(["ended": true, "lease_id": leaseID])
            case "stop": return ok(["stopped": true, "lease_id": leaseID, "stop_generation": 2])
            default: return ok(["ok": true, "shutdown": true])
            }
        }
    }

    // MARK: - A session

    /// Connects everything. The window under a point is the first of `on` that has it, or without `on` the first the driver lists.
    func live(_ driver: MockComputahNDJSONTransport, on windows: [Win]? = nil, config: ModelConfiguration = .preferredTerraFast,
              shots: TestBox<Data?> = TestBox(nil), preferences: CompanionPreferences = CompanionPreferences(), key: String? = nil, budget: LiveBudget? = nil) async throws {
        await ctrl?.stopLiveSession()
        let jpeg = FrameChangeDetector.makeSyntheticJPEG()
        d = driver
        ws = MockLiveWebSocketTransport()
        adapter = OpenAIResponsesWebSocketAdapter(configuration: config, transport: ws)
        adapter.budget = budget
        adapter.preloadWaitTimeoutMS = 50
        ctrl = LiveCompanionController(preferences: preferences, deltaIntervalMS: 0, modelAdapter: adapter, transcriber: OfflineStubTranscriber(),
                                       runtimeAPIKey: key, budget: budget)
        // Never the real mouse and keyboard: someone using this Mac must not change a result.
        ctrl.userIdleSeconds = { 10 }
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in (shots.get() ?? jpeg, 1440, 900, .zero) }
        if let windows { ctrl.systemWindowAt = { p in windows.first { $0.rect.contains(p) }?.info } }
        labels = []
        labelWatch = ctrl.$taskLabel.sink { [weak self] in self?.labels.append($0) }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: driver))
        XCTAssertTrue(ctrl.isLiveCapture)
        try await adapter.ensureConnected()
    }

    /// A task at work in `window`, which fills the display.
    func scripted(screen: TestBox<Data> = TestBox(screen([])), driver: MockComputahNDJSONTransport? = nil, task: String = "Fill in the form",
                  effect: (@Sendable (String, Int) -> [String: Any]?)? = nil) async throws {
        try await live(driver ?? self.driver([Self.window], displays: TestBox([Self.display(1, Self.page, main: true)]), effect: effect))
        ctrl.displayScreenshotProvider = { _ in (screen.get(), 1440, 900, Self.page) }
        ctrl.systemWindowAt = { _ in Self.window.info }
        await start(task)
    }

    /// A session that recovers on its own, with fast countdowns.
    func recovering(_ driver: MockComputahNDJSONTransport, on windows: [Win]? = nil) async throws {
        try await live(driver, on: windows)
        ctrl.autoRecover = true
        ctrl.countdownTickNS = 5_000_000
        ctrl.reconnectCountdownSeconds = 2
        ctrl.reconnectTimeoutMS = 300
        ctrl.driverRestartDelayMS = 20
        ctrl.dialogDismissDelayMS = 15
        ctrl.dialogRetryDelaysMS = [0, 20, 40]
    }

    func start(_ task: String) async { await startTask(ctrl, task, on: ws) }

    /// Waits for something that has to happen.
    func expect(_ seconds: Double = 3, _ why: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line, for happened: () -> Bool) async {
        let did = await waitUntil(seconds, happened)
        XCTAssertTrue(did, why(), file: file, line: line)
    }

    // MARK: - What Terra says

    /// Plays one Terra tool call and waits for its action receipt.
    @discardableResult
    func call(_ id: String, _ name: String, _ args: [String: Any], file: StaticString = #filePath, line: UInt = #line) async throws -> ComputahActionReceipt {
        let box = TestBox<ComputahActionReceipt?>(nil)
        ctrl.onActionReceipt = { r in if r.toolCallID == id { box.set(r) } }
        adapter.playReply("resp_\(id)", [(id, name, args)])
        await expect(3, id, file: file, line: line) { box.get() != nil }
        // The next call is grounded on the screenshot this one sends back, so wait until it went out.
        _ = await waitUntil(3) { answered(ws, id) }
        return try XCTUnwrap(box.get(), file: file, line: line)
    }

    /// Plays one script and waits for its answer.
    @discardableResult
    func script(_ id: String, _ lines: String, file: StaticString = #filePath, line: UInt = #line) async -> String {
        adapter.playReply("r-\(id)", [(id, "act", ["script": lines])])
        await expect(8, id, file: file, line: line) { outputItem(id) != nil }
        return outputItem(id)?.text ?? ""
    }

    /// Plays one drawing call (answered at once, no receipt) and lets the pen finish.
    func draw(_ id: String, _ name: String, _ args: [String: Any]) async {
        adapter.playReply("resp_\(id)", [(id, name, args)])
        _ = await waitUntil(3) { answered(ws, id) }
        playPen()
    }

    func ink(_ id: String, _ strokes: [String: Any]...) async { await draw(id, "ink", ["strokes": strokes]) }

    func playPen() {
        var now = LiveClock.monotonicSeconds()
        for _ in 0..<400 { now += 1.0 / 60; ctrl.stepRenderClock(nowSec: now) }
    }

    /// The model has the screen that was sent ahead.
    func acknowledgePreload() {
        ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_pre"]])
        ws.pushIncomingJSON(["type": "response.completed", "response": ["id": "resp_pre", "output": []]])
    }

    /// The task goes out again, on a new connection where that takes one.
    func waitForAnotherTurn(_ seconds: Double = 4, after before: Int, _ why: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let connections = ws.connectCount
        await expect(seconds, why, file: file, line: line) {
            if ws.connectCount >= max(2, connections), turns.count == before { ws.pushIncomingJSON(["type": "response.created", "response": ["id": "resp_warm"]]) }
            return ctrl.issue == nil && turns.count > before
        }
    }

    // MARK: - What came of it

    var methods: [String] { d.sentRequests.compactMap { $0["method"] as? String } }

    func params(of method: String) -> [[String: Any]] {
        d.sentRequests.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] }
    }

    /// What each act asked the driver to do.
    var kinds: [[String: Any]] { params(of: "act").compactMap { $0["kind"] as? [String: Any] } }

    var acts: [Act] {
        params(of: "act").map { p in
            let kind = p["kind"] as? [String: Any]
            return Act(lease: p["lease_id"] as? String ?? "", action: kind?["action"] as? String ?? "",
                       mode: p["delivery_mode"] as? String ?? "", snapshot: p["snapshot_id"] as? String ?? "",
                       chord: kind?["chord"] as? String, target: kind?["target"] as? [String: Any])
        }
    }

    struct Output {
        let text: String, jpeg: Data?
        var image: Bool { jpeg != nil }
    }

    /// What went back to the model for a call.
    func outputItem(_ callID: String, on socket: MockLiveWebSocketTransport? = nil) -> Output? {
        for message in (socket ?? ws).sentJSONObjects().reversed() {
            for item in (message["input"] as? [[String: Any]]) ?? [] where item["call_id"] as? String == callID {
                if let text = item["output"] as? String { return Output(text: text, jpeg: nil) }
                let parts = item["output"] as? [[String: Any]] ?? []
                let url = parts.first { $0["type"] as? String == "input_image" }?["image_url"] as? String
                return Output(text: parts.first?["text"] as? String ?? "", jpeg: url.flatMap(LiveCompanionController.imageData(fromDataURL:)))
            }
        }
        return nil
    }

    /// Screens sent ahead of a request, and requests.
    var preloads: [[String: Any]] {
        ws.sentJSONObjects().filter { ($0["generate"] as? Bool) == false && !(($0["input"] as? [[String: Any]]) ?? []).isEmpty }
    }
    var turns: [[String: Any]] { turns(on: ws) }
    func turns(on socket: MockLiveWebSocketTransport) -> [[String: Any]] {
        socket.sentJSONObjects().filter { ($0["type"] as? String) == "response.create" && $0["generate"] == nil }
    }

    static func contentTypes(_ payload: [String: Any]) -> [String] {
        (((payload["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String }
    }

    var sentTexts: [String] {
        ws.sentJSONObjects().flatMap { (($0["input"] as? [[String: Any]]) ?? []) }
            .flatMap { (($0["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String } }
    }

    /// The status pill shows the task in plain language, never an internal code.
    func assertCleanLabels(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(labels.isEmpty, file: file, line: line)
        let codes = ["no_focused_window", "no_window_at_point", "covered_target", "user_active", "focus_unchanged",
                     "stale_snapshot", "suspected_noop", "stale_input_context", "driver_error", "refused", "_"]
        for label in labels {
            XCTAssertFalse(codes.contains { label.lowercased().contains($0) }, "taskLabel \"\(label)\"", file: file, line: line)
        }
    }

    // MARK: - Places, pictures and controls

    /// A point of `rect` as the fractions the model sends.
    func at(_ x: Double, _ y: Double, in rect: CGRect = main, _ more: [String: Any] = [:]) -> [String: Any] {
        ["x": (x - rect.minX) / rect.width, "y": (y - rect.minY) / rect.height].merging(more) { $1 }
    }

    /// A screen with a dark box wherever `boxes` says, so a moved control changes the pixels under it.
    nonisolated static func screen(_ boxes: [CGRect]) -> Data {
        picture(page.size) { ctx in
            ctx.setFillColor(CGColor(gray: 0.95, alpha: 1)); ctx.fill(page)
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            for b in boxes { ctx.fill(CGRect(x: b.minX, y: 900 - b.maxY, width: b.width, height: b.height)) }
        }
    }

    nonisolated static func gray(_ level: CGFloat) -> Data {
        picture(CGSize(width: 160, height: 100)) { $0.setFillColor(CGColor(gray: level, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 160, height: 100)) }
    }

    private nonisolated static func picture(_ size: CGSize, _ draw: (CGContext) -> Void) -> Data {
        let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        draw(ctx)
        return FrameChangeDetector.encodeJPEG(cgImage: ctx.makeImage()!)!
    }

    nonisolated static func control(_ role: String, _ name: String, _ frame: CGRect = .zero, value: String = "", answersLate: Bool = false) -> ControlUnderPoint {
        ControlUnderPoint(role: role, name: name, frame: frame, isControl: true, value: value, answersLate: answersLate)
    }

    nonisolated static func controls(_ all: [ControlUnderPoint]) -> @Sendable (UInt32, CGPoint) -> ControlUnderPoint? {
        { _, p in all.first { $0.frame.contains(p) } ?? ControlUnderPoint(role: "AXGroup", name: "", frame: page, isControl: false) }
    }
}

extension FrameChangeDetector {
    static func makeSyntheticJPEG(width: Int = 64, height: Int = 40, seed: UInt8 = 42) -> Data {
        makeSyntheticCGImage(width: width, height: height, seed: seed).flatMap { encodeJPEG(cgImage: $0) }!
    }
}

import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import XCTest
@testable import ClankerCore

// MARK: - Async Wait & Thread-Safe Box

/// Waits up to `timeout` for `condition`, yielding briefly then polling every 1 ms.
func waitUntil(_ timeout: TimeInterval = 2, isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var yields = 0
    while !condition() {
        if Date() > deadline { return false }
        if yields < 3 {
            yields += 1
            await Task.yield()
        } else {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    return true
}

/// Waits up to `timeout` for an async `condition`, yielding briefly then polling every 1 ms.
func waitUntilAsync(_ timeout: TimeInterval = 2, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var yields = 0
    while await !condition() {
        if Date() > deadline { return false }
        if yields < 3 {
            yields += 1
            await Task.yield()
        } else {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    return true
}

/// Pumps the main RunLoop in 2 ms slices until `done()` holds or `seconds` elapse.
@MainActor
func runMainLoop(upTo seconds: Double = 6, until done: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
}

/// Deterministic PRNG shared by audio and hostile-input tests.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextFloat() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func nextSignedFloat() -> Float { nextFloat() * 2 - 1 }
}

extension XCTestCase {
    /// Returns a unique temp file URL and schedules its removal in teardown.
    func tempURL(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clanker-\(UUID().uuidString)-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func makeBudget(capUSD: Double = 10) -> LiveBudget {
        LiveBudget(capUSD: capUSD, fileURL: tempURL("budget.json"))
    }
}

extension OpenAIResponsesWebSocketAdapter {
    func submit(_ prompt: String, obs: Observation = .fixture(), rev: UInt64 = 1, gen: UInt64 = 0, ns: UInt64 = 0) async {
        await submitInstruction(prompt, observation: obs, frame: nil, deicticCrop: nil,
                                steeringRevision: rev, displayGeneration: gen, connectionNamespace: ns)
    }
}

extension ToolCallStream {
    mutating func stream(_ tool: TerraToolName, args: [String: Any], id: String = "call-1",
                         responseID: String = "r1", context: TurnContext = TurnContext()) -> [CommandUpdate] {
        let raw = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let itemID = "item-\(id)"
        var out = begin(itemID: itemID, callID: id, tool: tool, responseID: responseID, context: context)
        out += ingest(itemID: itemID, delta: raw)
        if let open = take(itemID) { out += finish(open, args: args) }
        return out
    }
}

final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func mutate<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

// MARK: - Shared Fake Driver JSON-RPC Payloads

enum FakeComputahRPC {
    static func ok(_ req: [String: Any], _ result: Any) -> [[String: Any]] {
        [["type": "result", "request_id": (req["request_id"] as? String) ?? "req", "ok": true, "result": result]]
    }

    static func err(_ req: [String: Any], code: String, refusal: String? = nil, message: String) -> [[String: Any]] {
        var error: [String: Any] = ["code": code, "message": message]
        if let refusal { error["refusal"] = refusal }
        return [["type": "result", "request_id": (req["request_id"] as? String) ?? "req", "ok": false, "error": error]]
    }

    static func rect(_ r: CGRect) -> [String: Any] {
        ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height]
    }

    static func health(locked: Bool = false, secure: Bool = false) -> [String: Any] {
        [
            "ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
            "permissions": [
                "accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                "screen_locked": locked, "secure_input_active": secure, "responsible_self": false
            ]
        ]
    }

    static func display(_ id: Int, _ r: CGRect, main: Bool = false, scale: Double = 2.0) -> [String: Any] {
        ["display_id": id, "bounds": rect(r), "scale": scale, "is_main": main]
    }

    static func app(_ pid: Int, name: String? = nil, appID: String? = nil) -> [String: Any] {
        ["app_id": appID ?? "app.\(pid)", "name": name ?? "App\(pid)", "pid": pid, "active": true, "hidden": false]
    }

    static func window(
        id: Int, pid: Int, title: String, bounds: CGRect,
        focused: Bool = false, selectable: Bool = true, minimized: Bool = false,
        onScreen: Bool = true, offSpace: Bool = false, layer: Int = 0
    ) -> [String: Any] {
        [
            "window_id": id, "pid": pid, "title": title, "bounds": rect(bounds),
            "focused": focused, "selectable": selectable, "minimized": minimized,
            "on_screen": onScreen, "off_space": offSpace, "layer": layer
        ]
    }

    /// Shared scripted driver for unit tests: one lease per window (or per-PID eviction when `evictSamePID` is set),
    /// configurable display/window providers, optional screenshot & elements, and act/foreground hooks.
    static func scriptedDriver(
        displays: @escaping @Sendable () -> [[String: Any]],
        windows: @escaping @Sendable () -> [[String: Any]],
        apps: (@Sendable () -> [[String: Any]])? = nil,
        scale: Double = 1.0,
        evictSamePID: Bool = false,
        elements: (@Sendable (UInt64) -> [[String: Any]])? = nil,
        screenshotJPEG: Data? = nil,
        actEffect: (@Sendable (_ leaseID: String, _ actNumber: Int) -> [String: Any]?)? = nil,
        foregroundError: (@Sendable (_ windowID: UInt64) -> (code: String, refusal: String, message: String)?)? = nil
    ) -> MockComputahNDJSONTransport {
        let observeCount = TestBox(0)
        let actCount = TestBox(0)
        let leaseSerial = TestBox(0)
        let activeByPID = TestBox<[Int: String]>([:])
        let pidByLease = TestBox<[String: Int]>([:])
        return MockComputahNDJSONTransport { req in
            let params = (req["params"] as? [String: Any]) ?? [:]
            let wins = windows()
            let wid = (params["window_id"] as? NSNumber)?.uint64Value ?? 0
            let window = wins.first { ($0["window_id"] as? NSNumber)?.uint64Value == wid }
            let leaseID = (params["lease_id"] as? String) ?? "lease-\(wid)"
            let activeLease = { !evictSamePID || pidByLease.get()[leaseID].map { activeByPID.get()[$0] == leaseID } == true }
            switch (req["method"] as? String) ?? "" {
            case "health":
                return ok(req, health())
            case "displays":
                return ok(req, displays())
            case "apps":
                if let apps { return ok(req, apps()) }
                let pids = Set(wins.compactMap { ($0["pid"] as? NSNumber)?.intValue })
                return ok(req, pids.map { app($0) })
            case "windows":
                return ok(req, wins)
            case "start":
                let pid = (params["pid"] as? NSNumber)?.intValue ?? 0
                let id: String
                if evictSamePID {
                    let n = leaseSerial.mutate { v -> Int in v += 1; return v }
                    id = "lease-\(pid)-\(n)"
                    activeByPID.mutate { $0[pid] = id }
                    pidByLease.mutate { $0[id] = pid }
                } else {
                    id = "lease-\(wid)"
                }
                let appObj = apps?().first { ($0["pid"] as? NSNumber)?.intValue == pid } ?? app(pid)
                return ok(req, ["lease_id": id, "generation": 1, "window_id": wid, "delivery_mode": "background", "app": appObj])
            case "observe":
                guard activeLease() else {
                    return err(req, code: "driver_error", refusal: "lease_revoked", message: "evicted")
                }
                let n = observeCount.mutate { v -> Int in v += 1; return v }
                let bounds = window?["bounds"] ?? ["x": 0.0, "y": 0.0, "width": 10.0, "height": 10.0]
                var result: [String: Any] = [
                    "snapshot_id": "snap-\(wid)-\(n)", "lease_id": leaseID, "generation": 1, "window_id": wid,
                    "title": window?["title"] ?? "", "bounds": bounds, "scale_x": scale, "scale_y": scale,
                    "root_kind": "window", "elements": elements?(wid) ?? [], "elapsed_ms": 1
                ]
                if (params["include_screenshot"] as? Bool) == true, let shot = screenshotJPEG {
                    result["screenshot"] = [
                        "data_url": "data:image/jpeg;base64,\(shot.base64EncodedString())", "width": 600, "height": 500,
                        "scale_x": scale, "scale_y": scale, "window_id": wid, "captured_bounds": bounds
                    ]
                }
                return ok(req, result)
            case "act":
                guard activeLease() else {
                    return ok(req, [
                        "snapshot_id": params["snapshot_id"] ?? "", "lease_id": leaseID, "generation": 1,
                        "delivery_mode": params["delivery_mode"] ?? "background", "effect": "refused",
                        "code": "lease_revoked", "reason": "evicted by same-app window lease", "evidence": [], "elapsed_ms": 1
                    ])
                }
                let n = actCount.mutate { v -> Int in v += 1; return v }
                let base: [String: Any] = [
                    "snapshot_id": params["snapshot_id"] ?? "", "lease_id": leaseID, "generation": 1,
                    "delivery_mode": params["delivery_mode"] ?? "background", "effect": "confirmed",
                    "evidence": [], "elapsed_ms": 1
                ]
                var merged = base.merging(actEffect?(leaseID, n) ?? [:]) { $1 }
                // Mirror real Rust act.rs: attach non_replayable_id when input may have been delivered, not on pure pre-delivery refusals.
                if merged["non_replayable_id"] == nil, (merged["effect"] as? String) != "refused" {
                    merged["non_replayable_id"] = "nr-\(leaseID)-\(n)"
                }
                return ok(req, merged)
            case "foreground":
                if let failure = foregroundError?(wid) {
                    return err(req, code: failure.code, refusal: failure.refusal, message: failure.message)
                }
                return ok(req, ["foreground_id": "fg-\(leaseID)", "lease_id": leaseID, "active": true])
            case "end_foreground":
                return ok(req, ["ended": true, "lease_id": leaseID])
            case "stop":
                return ok(req, ["stopped": true, "lease_id": leaseID, "stop_generation": 2])
            default:
                return ok(req, ["ok": true, "shutdown": true])
            }
        }
    }
}

// MARK: - Deterministic In-Memory NDJSON Transport

final class MockComputahNDJSONTransport: ComputahNDJSONTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let replyQueue = DispatchQueue(label: "test.mock-computah-ndjson", qos: .userInitiated)
    public var isAvailable: Bool = true
    public var description: String = "mock-computah-ndjson"

    private var onLine: (@Sendable (Data) -> Void)?
    private var onClosed: (@Sendable (String) -> Void)?
    private var handler: (@Sendable ([String: Any]) -> [[String: Any]])?
    private var _sentRequests: [[String: Any]] = []
    private var _startCount = 0
    private var _terminated = false
    public var sentRequests: [[String: Any]] { lock.withLock { _sentRequests } }
    public var startCount: Int { lock.withLock { _startCount } }
    public var terminated: Bool { lock.withLock { _terminated } }

    public init(handler: @escaping @Sendable ([String: Any]) -> [[String: Any]]) {
        self.handler = handler
    }

    public func start(
        onLine: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (String) -> Void
    ) throws {
        lock.lock()
        _startCount += 1
        self.onLine = onLine
        self.onClosed = onClosed
        lock.unlock()
    }

    public func writeLine(_ data: Data) throws {
        guard data.last == 0x0A else {
            throw ComputahClientError.protocolError("Outgoing NDJSON line missing trailing newline")
        }
        let lineData = data.dropLast()
        guard let obj = try JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] else {
            throw ComputahClientError.protocolError("Outgoing NDJSON line is not a JSON object")
        }
        let (cb, respHandler) = lock.withLock { () -> ((@Sendable (Data) -> Void)?, (@Sendable ([String: Any]) -> [[String: Any]])?) in
            _sentRequests.append(obj)
            return (onLine, handler)
        }
        guard let cb, let respHandler else { return }
        let replies = respHandler(obj)
        replyQueue.async {
            for reply in replies {
                if let encoded = try? JSONSerialization.data(withJSONObject: reply) {
                    cb(encoded)
                }
            }
        }
    }

    public func simulateClose(_ reason: String) {
        let closed = lock.withLock { onClosed }
        closed?(reason)
    }

    public func terminate() {
        let closed = lock.withLock { () -> (@Sendable (String) -> Void)? in
            _terminated = true
            return onClosed
        }
        closed?("mock terminated")
    }
}

// MARK: - Instance-Keyed Mock HTTP (No Shared Static State Across Tests)

final class MockHTTP: @unchecked Sendable {
    private static let routingHeader = "X-Clanker-Mock-HTTP-ID"
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: MockHTTP] = [:]

    private let id = UUID().uuidString
    private let lock = NSLock()
    private var response: (Int, Data)
    private var requestCount = 0
    private var recordedURL: URL?
    private var recordedHeaders: [String: String] = [:]

    let session: URLSession

    init(status: Int = 200, body: Data = Data()) {
        self.response = (status, body)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTPProtocol.self]
        config.httpAdditionalHeaders = [Self.routingHeader: id]
        self.session = URLSession(configuration: config)
        Self.registryLock.withLock { Self.registry[id] = self }
    }

    convenience init(status: Int = 200, body: String) {
        self.init(status: status, body: Data(body.utf8))
    }

    deinit {
        session.invalidateAndCancel()
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: id) }
    }

    func setResponse(_ status: Int, _ body: Data) {
        lock.withLock { response = (status, body) }
    }

    func setResponse(_ status: Int, _ body: String) {
        setResponse(status, Data(body.utf8))
    }

    var requests: Int { lock.withLock { requestCount } }
    var lastURL: URL? { lock.withLock { recordedURL } }
    var lastHeaders: [String: String] { lock.withLock { recordedHeaders } }
    var lastAuthorization: String? { lock.withLock { recordedHeaders["Authorization"] } }

    fileprivate static func handle(_ request: URLRequest) -> (Int, Data) {
        guard let token = request.value(forHTTPHeaderField: routingHeader),
              let instance = registryLock.withLock({ registry[token] }) else {
            return (500, Data("unregistered MockHTTP".utf8))
        }
        return instance.lock.withLock {
            instance.requestCount += 1
            instance.recordedURL = request.url
            var headers = request.allHTTPHeaderFields ?? [:]
            headers.removeValue(forKey: routingHeader)
            instance.recordedHeaders = headers
            return instance.response
        }
    }
}

private final class MockHTTPProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = MockHTTP.handle(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Responses WebSocket & Controller Helpers

extension OpenAIResponsesWebSocketAdapter {
    /// Plays one Terra reply: the response starts, each call streams its arguments, then the response ends.
    func playReply(_ responseID: String, _ calls: [(id: String, name: String, args: [String: Any])], complete: Bool = true) {
        func send(_ obj: [String: Any]) {
            handleServerEventJSON(String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!)
        }
        send(["type": "response.created", "response": ["id": responseID]])
        for call in calls {
            send(["type": "response.output_item.added", "item": ["id": "item_\(call.id)", "type": "function_call", "call_id": call.id, "name": call.name]])
            let args = String(data: try! JSONSerialization.data(withJSONObject: inScreenshotPixels(call.args)), encoding: .utf8)!
            send(["type": "response.function_call_arguments.done", "item_id": "item_\(call.id)", "arguments": args])
        }
        if complete { send(["type": "response.completed", "response": ["id": responseID]]) }
    }

    /// Tests give positions as fractions of the screen; the model gives pixels of the screenshot it was sent.
    func inScreenshotPixels(_ args: [String: Any]) -> [String: Any] {
        guard stream.pixels, let size = active.obs?.transform.imagePixelSize else { return args }
        func scale(_ v: Any, _ by: CGFloat) -> Any { (v as? NSNumber).map { $0.doubleValue * Double(by) } ?? v }
        var out = args
        for (key, by) in [("x", size.width), ("to_x", size.width), ("y", size.height), ("to_y", size.height)] where out[key] != nil {
            out[key] = scale(out[key]!, by)
        }
        if let strokes = args["strokes"] as? [[String: Any]] {
            out["strokes"] = strokes.map { stroke in
                var stroke = stroke
                if let points = stroke["points"] as? [[Double]] { stroke["points"] = points.map { [$0[0] * size.width, $0[1] * size.height] } }
                return stroke
            }
        }
        return out
    }
}

/// Turns that asked the model for a reply (not warm-ups or preloads) sent on the mock socket.
func modelTurnCount(_ ws: MockLiveWebSocketTransport) -> Int {
    ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.create" && ($0["generate"] as? Bool) != false }.count
}

/// A call's result has gone back to the model on the mock socket.
func answered(_ ws: MockLiveWebSocketTransport, _ callID: String) -> Bool {
    ws.sentJSONObjects().contains { (($0["input"] as? [[String: Any]]) ?? []).contains { ($0["call_id"] as? String) == callID } }
}

/// Every tool-output string sent back to the model for `callID` on the mock socket.
func toolOutputs(_ ws: MockLiveWebSocketTransport, _ callID: String) -> [String] {
    ws.sentJSONObjects().flatMap { ($0["input"] as? [[String: Any]]) ?? [] }
        .filter { ($0["call_id"] as? String) == callID }
        .compactMap { $0["output"].map { ($0 as? String) ?? "\($0)" } }
}

extension ComputahWindowInfo {
    var rpcDict: [String: Any] {
        FakeComputahRPC.window(
            id: Int(windowID), pid: Int(pid), title: title, bounds: bounds.cgRect,
            focused: focused, selectable: selectable, minimized: minimized,
            onScreen: onScreen, offSpace: offSpace, layer: Int(layer)
        )
    }
}

/// Starts a task and waits until its first turn went out. A reply played before that would be grounded on
/// no turn at all, which the product can't produce, and the controller rightly drops it.
@MainActor
func startTask(_ ctrl: LiveCompanionController, _ text: String, on ws: MockLiveWebSocketTransport) async {
    let before = ws.sentJSONObjects().count
    let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
    ctrl.submitOrSteerPrompt(text)
    _ = await waitUntil(5) {
        ws.sentJSONObjects().dropFirst(before).contains {
            ($0["type"] as? String) == "response.create" && ($0["generate"] as? Bool) != false
                && "\($0["input"] ?? "")".contains(wanted)
        }
    }
}

/// Time that moves only when a test moves it. Work scheduled on it runs, in order, as it passes.
@MainActor
final class SteppedClock {
    private(set) var now = 1_000.0
    private var pending: [(due: Double, work: () -> Void)] = []

    func after(_ delay: Double, _ work: @escaping () -> Void) { pending.append((now + delay, work)) }

    func advance(_ seconds: Double, step: Double = 0.01, _ each: () -> Void = {}) {
        let end = now + seconds
        while now < end - 1e-9 {
            now = min(end, now + step)
            while let i = pending.indices.filter({ pending[$0].due <= now + 1e-9 }).min(by: { pending[$0].due < pending[$1].due }) {
                pending.remove(at: i).work()
            }
            each()
        }
    }
}

/// How tall a view is at a width, laid out by AppKit as it is in the app.
@MainActor
func laidOutHeight(_ view: some View, width: CGFloat) -> CGFloat {
    NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true)).fittingSize.height
}

extension LiveCompanionController {
    /// Every action receipt from now on.
    func receipts() -> TestBox<[ComputahActionReceipt]> {
        let all = TestBox([ComputahActionReceipt]())
        onActionReceipt = { receipt in all.mutate { $0.append(receipt) } }
        return all
    }
}

extension FrameChangeDetector {
    /// A picture with a pattern in it; another seed, another picture.
    static func makeSyntheticCGImage(width: Int = 320, height: Int = 200, seed: UInt8 = 42) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                pixels[idx] = UInt8((x + Int(seed)) & 0xFF)
                pixels[idx + 1] = UInt8((y + Int(seed)) & 0xFF)
                pixels[idx + 2] = UInt8(((x ^ y) + Int(seed)) & 0xFF)
                pixels[idx + 3] = 255
            }
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func makeSyntheticJPEG(width: Int = 64, height: Int = 40, seed: UInt8 = 42) -> Data {
        makeSyntheticCGImage(width: width, height: height, seed: seed).flatMap { encodeJPEG(cgImage: $0) }!
    }
}

extension Observation {
    static func fixture(
        frameID: UInt64 = 1,
        epoch: UInt64 = 0,
        displayGeneration: UInt64 = 0,
        windowID: UInt64 = 1,
        title: String = "Notes",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900),
        imageSize: CGSize? = nil,
        primaryHeight: CGFloat = 1080,
        backingScale: CGFloat = 1.0,
        leaseID: String? = nil,
        leaseGeneration: UInt64? = nil,
        snapshotID: String? = nil,
        contentID: UInt64 = 1,
        elementToken: String? = nil,
        desktopContext: String? = nil,
        elements: [ComputahElementSummary] = []
    ) -> Observation {
        Observation(
            frameID: frameID,
            epoch: epoch,
            displayGeneration: displayGeneration,
            windowID: windowID,
            windowTitle: title,
            windowBoundsCG: bounds,
            transform: CoordinateTransform(
                displayGeneration: displayGeneration,
                displayID: 1,
                primaryDisplayHeight: primaryHeight,
                targetBoundsCG: bounds,
                imagePixelSize: imageSize ?? bounds.size,
                backingScaleFactor: backingScale
            ),
            leaseID: leaseID,
            leaseGeneration: leaseGeneration ?? (leaseID == nil ? nil : 1),
            snapshotID: snapshotID ?? "snap-\(frameID)",
            contentID: contentID,
            elementToken: elementToken,
            computahElements: elements,
            desktopContext: desktopContext
        )
    }
}

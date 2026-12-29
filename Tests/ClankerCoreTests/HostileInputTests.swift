import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// What comes from outside may be wrong, broken or meant to hurt. None of it may end the app or keep it busy for good:
/// a crash here takes the whole test process along. Random cases come from a fixed seed, so a failure comes back.
final class HostileInputTests: XCTestCase {
    private static func pick<T>(_ from: [T], using dice: inout SeededRNG) -> T { from.randomElement(using: &dice)! }

    private static let values = ["-1e999", "1e999", "1e308", "-1e308", "1e300", "9223372036854775808", "-9223372036854775808", "1e-320", "0", "-1", "0.5", "640",
                                 "2", "\"\"", "\"nan\"", "\"x\"", "null", "true", "[]", "[[]]", "[[1]]", "[[0.1,0.2],[3]]", "[[0,0],[1e300,1]]", "[[-1e999,1],[1,1]]",
                                 "[[0.1,0.1],[0.9,0.8]]", "{}", "[{}]", "[\"a\",\"a\"]"]

    private static func object(_ keys: [String], _ dice: inout SeededRNG, extra: String = "") -> String {
        let fields = (0..<Int.random(in: 1...8, using: &dice)).map { _ in "\"\(pick(keys, using: &dice))\":\(pick(values, using: &dice))" }
        return "{" + ([extra] + fields).filter { !$0.isEmpty }.joined(separator: ",") + "}"
    }

    private static func quoted(_ text: String) -> String { String(decoding: try! JSONEncoder().encode(text), as: UTF8.self) }

    /// Plays one reply with one call, its arguments in pieces, and hands on what the app makes of it.
    private func play(_ tool: String, _ arguments: String, on adapter: OpenAIResponsesWebSocketAdapter, _ n: Int, _ dice: inout SeededRNG) -> [CommandUpdate] {
        var out = adapter.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r\#(n)"}}"#)
        out += adapter.handleServerEventJSON(#"{"type":"response.output_item.added","response_id":"r\#(n)","item":{"id":"i\#(n)","type":"function_call","call_id":"c\#(n)","name":"\#(tool)"}}"#)
        var rest = Substring(arguments)
        while !rest.isEmpty {
            let piece = rest.prefix(Int.random(in: 1...max(40, arguments.count / 8), using: &dice))
            rest = rest.dropFirst(piece.count)
            out += adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.delta","response_id":"r\#(n)","item_id":"i\#(n)","delta":\#(Self.quoted(String(piece)))}"#)
        }
        out += adapter.handleServerEventJSON(#"{"type":"response.function_call_arguments.done","response_id":"r\#(n)","item_id":"i\#(n)","arguments":\#(Self.quoted(arguments))}"#)
        return out + adapter.handleServerEventJSON(#"{"type":"response.completed","response":{"id":"r\#(n)"}}"#)
    }

    private func adapter(_ socket: MockLiveWebSocketTransport = MockLiveWebSocketTransport()) -> OpenAIResponsesWebSocketAdapter {
        OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, runtimeAPIKey: "sk-test-fake", transport: socket)
    }

    // MARK: The model

    @MainActor
    func testNoToolCallEndsTheApp() throws {
        var dice = SeededRNG(state: 0x2545_F491_4F6C_DD1D), model = adapter()
        let seen = LiveCompanionController().publishFreshFixtureObservation()
        let keys = ["x", "y", "to_x", "to_y", "via", "count", "amount", "seconds", "display", "width", "height", "size", "opacity", "radius", "points", "ids", "all",
                    "text", "keys", "app", "label", "review", "blocks", "strokes", "title", "html", "id"]
        var calls = [("drag", #"{"x":0.1,"y":0.1,"to_x":0.5,"to_y":0.5,"via":[[0.2]]}"#), ("drag", #"{"x":0.1,"y":0.1,"to_x":0.5,"to_y":0.5,"via":[[]]}"#),
                     ("click", #"{"x":1e300,"y":1e300}"#), ("click", #"{"x":-1e999,"y":1}"#), ("scroll", #"{"x":0.5,"y":0.5,"amount":-1e999}"#),
                     ("act", #"{"script":"click nan inf\ndrag 1 2 nan 4\nscroll 1 2 down inf\nwait nan\nclick 1e300 5\n"}"#)]
        let words = ["nan", "inf", "-infinity", "1e300", "0x1p1023", "-0", "3", "400", "up", "down", "", "…"]
        for _ in 0..<700 {
            let tool = Self.pick(TerraToolName.allCases, using: &dice)
            if tool == .act {
                let lines = (0..<4).map { _ in ([Self.pick(["click", "double", "fill", "choose", "scroll", "drag", "hover", "wait", "key", "menu", "window"], using: &dice)]
                    + (0..<Int.random(in: 0...7, using: &dice)).map { _ in Self.pick(words, using: &dice) }).joined(separator: " ") }
                calls.append(("act", "{\"script\":\(Self.quoted(lines.joined(separator: "\n")))}"))
            } else {
                let strokes = (0..<2).map { _ in Self.object(keys, &dice, extra: "\"shape\":\"\(Self.pick(["circle", "arrow", "eraser", "label", "frost", "panel", "?"], using: &dice))\"") }
                calls.append((tool.rawValue, Self.object(keys, &dice, extra: tool == .ink ? "\"strokes\":[\(strokes.joined(separator: ","))]" : "")))
            }
        }
        for (n, (tool, arguments)) in calls.enumerated() {
            if n % 50 == 0 { model = adapter() }
            for update in play(tool, arguments, on: model, n, &dice) {
                let points = update.payload.points.map(seen.transform.normalizedToCGDesktop)
                XCTAssertTrue(points.allSatisfy { abs($0.x) < 1e9 && abs($0.y) < 1e9 }, "\(tool) \(arguments)")
                let action = ValidatedActionProposal(commandID: "c", toolCallID: "t", kind: update.kind, sourceObservation: seen, payload: update.payload,
                                                     targetPointCG: points.last, approvedByReview: nil)
                _ = LiveCompanionController.stepSignature(action, pointsCG: points)
                do { _ = try ComputahNDJSONWire.encodeActEnvelope(requestID: "r", proposal: action) } catch ComputahClientError.driverError(let why) where why.code == "no_end_point" {}
            }
        }
    }

    /// The call never ran and nobody told the model, so both waited for each other for good.
    func testACallThatCannotBeReadIsAnswered() async {
        for tool in ["click", "act"] {
            let socket = MockLiveWebSocketTransport(), model = adapter(socket)
            var dice = SeededRNG(state: 0x2545_F491_4F6C_DD1D)
            _ = play(tool, #"{"x":0.5,"y":"#, on: model, 1, &dice)
            let told = await waitUntil(3) { answered(socket, "c1") }
            XCTAssertTrue(told, tool)
        }
    }

    /// 150,000 characters in small pieces, each of which used to have the app re-read everything.
    func testALongCallKeepsUp() {
        let model = adapter(), began = Date()
        _ = model.handleServerEventJSON(#"{"type":"response.created","response":{"id":"r"}}"#)
        _ = model.handleServerEventJSON(#"{"type":"response.output_item.added","response_id":"r","item":{"id":"i","type":"function_call","call_id":"c","name":"type"}}"#)
        let text = String(repeating: "word ", count: 30_000), piece = String(repeating: "word ", count: 20)
        _ = model.ingestDelta(itemID: "i", delta: "{\"text\":\"")
        for _ in 0..<1_500 where Date().timeIntervalSince(began) < 20 { _ = model.ingestDelta(itemID: "i", delta: piece) }
        let done = model.finishCall(itemID: "i", arguments: "{\"text\":\"\(text)\"}")
        XCTAssertEqual(done.last?.payload.text, text)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3.0)
    }

    // MARK: What the model puts on screen

    @MainActor
    private func show(_ view: some View, height: CGFloat = 300) {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 400, height: height)
        host.layoutSubtreeIfNeeded()
        if let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: picture) }
    }

    @MainActor
    func testNoWidgetEndsOrHangsTheApp() {
        var dice = SeededRNG(state: 0x2545_F491_4F6C_DD1D)
        let points = { (n: Int) in "[" + (0..<n).map { "{\"x\":\"\($0)\",\"y\":\($0)}" }.joined(separator: ",") + "]" }
        let deep = String(repeating: "(", count: 20_000)
        var widgets = [#"{"kind":"slider","id":"s0","label":"a","min":0,"max":1,"step":5}"#, #"{"kind":"slider","id":"s1","label":"a","min":0,"max":1000000000,"step":1}"#,
                       #"{"kind":"slider","id":"s2","label":"a","min":0,"max":1,"step":1e-300}"#, #"{"kind":"slider","id":"s3","label":"a","min":"-inf","max":"inf","value":"nan"}"#,
                       #"{"kind":"chart","points":[{"x":"a","y":1.7e308},{"x":"b","y":-1.7e308}]}"#, #"{"kind":"chart","formula":{"expr":"x","min_x":0,"max_x":1e300}}"#,
                       #"{"kind":"chart","formula":{"expr":"x*10^307","min_x":-9,"max_x":9,"steps":-5}}"#, "{\"kind\":\"chart\",\"points\":\(points(2_000))}",
                       "{\"kind\":\"metric\",\"label\":\"a\",\"expr\":\"\(deep)\"}", "{\"kind\":\"metric\",\"label\":\"a\",\"expr\":\"\(deep.replacingOccurrences(of: "(", with: "-"))1\"}",
                       "{\"kind\":\"checklist\",\"items\":[\(Array(repeating: "\"a\"", count: 2_000).joined(separator: ","))]}"]
        let deterministicCount = widgets.count
        let keys = ["label", "min", "max", "step", "value", "expr", "height", "points", "data", "formula", "items", "options", "id", "format", "text", "buttons"]
        let randomKinds = ["slider", "chart", "metric", "picker", "checklist", "actions", "text", "toggle", "?"]
        for i in 0..<15 {
            let kind = i < randomKinds.count ? randomKinds[i] : Self.pick(randomKinds, using: &dice)
            widgets.append(Self.object(keys, &dice, extra: "\"kind\":\"\(kind)\",\"label\":\"a\""))
        }
        var deterministicBlocks: [WidgetBlock] = []
        var randomBlocks: [WidgetBlock] = []
        for (idx, widget) in widgets.enumerated() {
            let began = Date()
            for update in play("show_widget", "{\"title\":\"t\",\"blocks\":[\(widget)]}", on: adapter(), 1, &dice) where update.op == .ready {
                let blocks = update.payload.widgetBlocks ?? []
                _ = OverlayWidgetState.fittedSize(CGSize(width: 390, height: 300), blocks: blocks)
                if idx < deterministicCount { deterministicBlocks.append(contentsOf: blocks) }
                else { randomBlocks.append(contentsOf: blocks) }
            }
            XCTAssertLessThan(Date().timeIntervalSince(began), 10, String(widget.prefix(80)))
        }
        // Keep the 2,000-item checklist in its own viewport and render all remaining blocks unclipped.
        let (checklistBlocks, otherDeterministic) = deterministicBlocks.reduce(into: ([WidgetBlock](), [WidgetBlock]())) { acc, block in
            if case .checklist = block { acc.0.append(block) } else { acc.1.append(block) }
        }
        for (label, batch, height) in [("deterministic", otherDeterministic, CGFloat(1_600)),
                                       ("checklist", checklistBlocks, CGFloat(300)),
                                       ("random", randomBlocks, CGFloat(1_600))] where !batch.isEmpty {
            let began = Date()
            show(NativeWidgetBlocksView(blocks: batch, accent: .blue, accentHex: "#0000FF", title: "t", isStreaming: false, reduceMotion: true) { _ in }, height: height)
            XCTAssertLessThan(Date().timeIntervalSince(began), 10, label)
        }
    }

    /// Up to the limits, a widget is what the model asked for.
    func testAnOrdinaryWidgetIsLeftAlone() {
        let points = (0..<365).map { ["x": "\($0)", "y": Double($0)] as [String: Any] }
        guard case .chart(_, let kept, _, _) = WidgetBlock.decode(from: ["kind": "chart", "points": points]) else { return XCTFail("no chart") }
        XCTAssertEqual(kept.count, 365)
        for (range, step) in [(1.0, 0.1), (100, 1), (2_000, 1), (1, 1)] {
            guard case .slider(_, _, _, _, let got, _, _) = WidgetBlock.decode(from: ["kind": "slider", "label": "a", "min": 0, "max": range, "step": step]) else { return XCTFail("no slider") }
            XCTAssertEqual(got, step)
        }
    }

    @MainActor
    func testNoDrawingHangsTheApp() {
        var dice = SeededRNG(state: 0x2545_F491_4F6C_DD1D)
        let seen = LiveCompanionController().publishFreshFixtureObservation()
        for (points, look) in [("[[0,0],[1e300,1]]", ""), ("[[0,0],[90,90],[0,90],[90,0]]", #","style":"dotted","width":1e-300"#), ("[[0,0],[1,1]]", #","size":1e300,"shape":"panel","text":"a""#)] {
            let engine = OverlayStageEngine(), began = Date()
            for update in play("ink", "{\"strokes\":[{\"points\":\(points)\(look)}]}", on: adapter(), 1, &dice) where !update.payload.points.isEmpty {
                let places = update.payload.points.map(seen.transform.normalizedToCGDesktop)
                engine.upsertStroke(id: "s", kind: .polyline, pointsCG: places, style: update.payload.inkStyle ?? InkStyle(), isFinalized: true, reduceMotion: true)
                if let size = update.payload.labelFontSize {
                    engine.upsertLabel(id: "l", anchorCG: .zero, text: "a", fontSize: size, platterRect: CGRect(x: 0, y: 0, width: 200, height: 60), reduceMotion: true)
                }
            }
            show(OverlayCanvasView(snapshot: engine.tick(), reduceMotion: true))
            XCTAssertLessThan(Date().timeIntervalSince(began), 8, points + look)
        }
    }

    // MARK: Servers

    func testNoServerReplyEndsTheApp() async {
        let budget = makeBudget(capUSD: 30)
        let most = Int.max, least = Int.min
        budget.record(usage: ["input_tokens": least, "input_tokens_details": ["cached_tokens": most, "cache_write_tokens": most]], model: "terra", tier: .fast)
        let usage = "\"input_tokens\":\(most),\"cache_read_input_tokens\":\(most),\"cache_creation_input_tokens\":\(most)"
        let bad = #"{"x":-1e999,"y":1}"#
        for (provider, lines) in [
            (ModelProviderKind.anthropic, ["{\"type\":\"message_start\",\"message\":{\"usage\":{\(usage)}}}", #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"click"}}"#,
                                              "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\(Self.quoted(bad))}}", #"{"type":"content_block_stop","index":0}"#]),
            (.gemini, ["{\"usageMetadata\":{\"candidatesTokenCount\":\(most),\"thoughtsTokenCount\":\(most)},\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"click\",\"args\":\(bad)}}]}}]}"]),
            (.openRouter, ["{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"click\",\"arguments\":\(Self.quoted(bad))}}]}}]}"]),
        ] {
            let server = MockLiveHTTPStreamTransport(), failed = expectation(description: provider.rawValue)
            failed.assertForOverFulfill = false
            server.enqueue(.init(lines: lines.map { "data: " + $0 }))
            let model = HTTPStreamingModelAdapter(configuration: .defaultConfiguration(for: provider), runtimeAPIKey: "k", transport: server)
            model.budget = budget
            model.onServerError = { _, _ in failed.fulfill() }
            let seen = await MainActor.run { LiveCompanionController().publishFreshFixtureObservation() }
            await model.submitInstruction("go", observation: seen, frame: nil, deicticCrop: nil, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
            await fulfillment(of: [failed], timeout: 5)
        }
        XCTAssertTrue(budget.allowsMore, "counts nobody can have used are not billed")
        for line in ["{\"type\":\"response.done\",\"response\":{\"status\":\"completed\",\"x\":-1e999}}", "{\"type\":\"response.done\",\"response\":5}", "[]", "\u{0}"] { _ = RealtimeDialectTransport.mapIncoming(line) }
        let model = adapter()
        _ = model.handleServerEventJSON(#"{"type":"response.steer.failed","error":{"code":"x"},"steer":{"input":[{"a":-1e999}]}}"#)
        await Task.yield()
    }

    /// A server that uses one call ID in two scripts.
    func testACallIDUsedTwiceEndsNothing() {
        var batch = ToolCallBatch<[String: Any]>()
        batch.callIDs = ["a/1"]
        batch.lines = ["a": ["a/1"], "b": ["a/1"]]
        XCTAssertEqual(OpenAIResponsesWebSocketAdapter.answers(batch).count, 1)
    }

    private final class Endless: URLProtocol {
        private var stopped = false
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            nonisolated(unsafe) let me = self
            DispatchQueue.global().async {
                for _ in 0..<16 where !me.stopped { me.client?.urlProtocol(me, didLoad: Data(repeating: 65, count: 1 << 16)) }
            }
        }
        override func stopLoading() { stopped = true }
    }

    func testAReplyWithoutEndIsCutOff() async throws {
        let setup = URLSessionConfiguration.ephemeral
        setup.protocolClasses = [Endless.self]
        let transport = URLSessionLiveHTTPStreamTransport(session: URLSession(configuration: setup))
        transport.longestReply = 1 << 18
        let reply = try await transport.stream(request: URLRequest(url: URL(string: "https://example.invalid")!))
        let cut = expectation(description: "cut off")
        let reader = Task { do { for try await _ in reply.lines {} } catch is LiveHTTPStreamTransportError { cut.fulfill() } }
        await fulfillment(of: [cut], timeout: 30)
        reader.cancel()
    }

    // MARK: The driver and other apps

    func testNoDriverReplyEndsTheApp() {
        // A malformed payload can also reach the writer without going through the wire decoder.
        XCTAssertNil(SafeJSON.data(["value": -Double.infinity]))
        XCTAssertNil(SafeJSON.data("not a result object"))
        XCTAssertNotNil(SafeJSON.data(["value": 1]))
        for line in [#"{"type":"result","request_id":"a","ok":true,"result":5}"#, #"{"type":"result","request_id":"a","ok":true,"result":"x"}"#, #"{"type":"result","request_id":"a","ok":true,"result":{"a":-1e999}}"#,
                     #"{"type":"result","request_id":"a","ok":false,"error":5}"#, #"{"type":"result","request_id":"a","ok":false,"error":{"code":-1e999}}"#, "[]", "5", "", "{", "\u{0}"] {
            _ = try? ComputahNDJSONWire.decodeServerMessage(lineData: Data(line.utf8))
        }
        let window = { (pid: String, x: String) in
            Data("""
            {"window_id":1,"pid":\(pid),"title":"a","bounds":{"x":\(x),"y":0,"width":1e300,"height":0},"focused":true,"selectable":true,"minimized":false,"on_screen":true,"layer":0}
            """.utf8)
        }
        XCTAssertNil(try? JSONDecoder().decode(ComputahWindowInfo.self, from: window("4294967295", "0")), "no process has that number")
        for x in ["1e300", "-1e300"] {
            guard let far = try? JSONDecoder().decode(ComputahWindowInfo.self, from: window("7", x)) else { return XCTFail("a far window is a window") }
            XCTAssertLessThanOrEqual(abs(far.bounds.x), 1e9)
            XCTAssertLessThanOrEqual(far.bounds.width, 1e9)
        }
        for alpha in [Double.nan, .infinity, -1e300] {
            let window = WindowServerWindowRecord(windowID: 1, pid: 1, layer: 0, onScreen: true, alpha: alpha, bounds: .null, title: "")
            _ = WindowServerStateFingerprint.compute(records: [window], frontmostPID: 1)
        }
    }

    func testWritingToADriverThatDiedIsAnError() throws {
        // Close the child's stdin while keeping stdout open so `writeLine` hits the live broken pipe
        // (exercises F_SETNOSIGPIPE before reader EOF tears down `stdinPipe`), then verify exit cleanup.
        let ready = expectation(description: "stdin closed"), died = expectation(description: "died")
        let broken = ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/bin/sh"),
                                                   arguments: ["-c", "exec 0<&-; echo ready; exec sleep 5"])
        try broken.start(onLine: { _ in ready.fulfill() }, onClosed: { _ in })
        wait(for: [ready], timeout: 10)
        XCTAssertThrowsError(try broken.writeLine(Data("{}\n".utf8)))
        broken.terminate()

        let exited = ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        try exited.start(onLine: { _ in }, onClosed: { _ in died.fulfill() })
        wait(for: [died], timeout: 10)
        XCTAssertThrowsError(try exited.writeLine(Data("{}\n".utf8)))
    }

    func testADriverThatStopsReadingTimesOut() async throws {
        let client = ComputahProcessClient(transport: ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"])), gaveUp = expectation(description: "gave up")
        Task.detached {
            _ = try? await client.sendRawRequest(requestID: "a", wireData: Data(repeating: 65, count: 1 << 20), timeoutSeconds: 0.08)
            gaveUp.fulfill()
        }
        await fulfillment(of: [gaveUp], timeout: 5)
        client.terminate()
    }

    func testADriverLineWithoutEndIsCutOff() throws {
        let closed = expectation(description: "closed")
        let transport = ComputahStdioProcessTransport(binaryURL: URL(fileURLWithPath: "/bin/cat"), arguments: ["/dev/zero"])
        transport.longestLine = 1 << 20
        try transport.start(onLine: { _ in }, onClosed: { _ in closed.fulfill() })
        wait(for: [closed], timeout: 15)
        transport.terminate()
    }

    /// A display unplugged mid-task has no size, and what was aimed at on it no place.
    func testAPointOnADisplayThatIsGone() throws {
        let picture = try XCTUnwrap(FrameChangeDetector.encodeJPEG(cgImage: try XCTUnwrap(FrameChangeDetector.makeSyntheticCGImage(width: 64, height: 40, seed: 1))))
        let screen = try XCTUnwrap(LumaGrid(jpeg: picture))
        for point in [CGPoint(x: 0.5 / 0.0, y: 0), CGPoint(x: CGFloat.nan, y: 0)] { XCTAssertFalse(screen.matches(screen, around: point)) }
        for point in [CGPoint(x: 2, y: 0.5), CGPoint(x: -3, y: 9), CGPoint(x: 1, y: 1), .zero] { XCTAssertTrue(screen.matches(screen, around: point)) }
    }

    // MARK: Files

    func testNoSavedFileEndsTheApp() throws {
        let file = tempURL("hostile.json")
        try Data(#"{"spendCapUSD":-1e999,"speakReplies":true,"endOfSpeechHoldMS":1e300,"model":5,"wakeWords":[1]}"#.utf8).write(to: file)
        let prefs = try XCTUnwrap(PreferencesStore.load(from: file))
        XCTAssertTrue(prefs.speakReplies, "what is still good is kept")
        XCTAssertEqual(prefs.spendCapUSD, CompanionPreferences().spendCapUSD)
        var dice = SeededRNG(state: 0x2545_F491_4F6C_DD1D)
        let whole = try JSONEncoder().encode(CompanionPreferences())
        for _ in 0..<100 {
            var damaged = whole
            for _ in 0..<3 { damaged[Int.random(in: 0..<damaged.count, using: &dice)] = UInt8.random(in: 0...255, using: &dice) }
            try damaged.prefix(Int.random(in: 0...damaged.count * 2, using: &dice)).write(to: file)
            _ = PreferencesStore.load(from: file)
            _ = AppNotesStore.load(from: file)
            _ = LiveBudget(capUSD: 1, fileURL: file).allowsMore
            _ = APIKeyStore.load(from: file)
        }
        let key = LiveShortcut.defaultsKey, before = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.set(Data(#"{"keyCode":4294967295,"modifiers":0}"#.utf8), forKey: key)
        XCTAssertFalse(LiveShortcut.saved.keycaps.isEmpty)
    }

    // MARK: Voice

    func testABrokenSampleIsSilence() throws {
        let format = AudioVoicePipeline.speechFormat, to = AudioVoicePipeline.speechFormat
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        for i in 0..<480 { buffer.floatChannelData![0][i] = i % 7 == 0 ? .nan : i % 5 == 0 ? .infinity : 0.1 }
        let samples = AudioVoicePipeline.convert(buffer, with: try XCTUnwrap(AVAudioConverter(from: format, to: to)))
        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(samples.allSatisfy(\.isFinite))
    }

    /// The failure of a turn whose ID has a quote in it was never heard, and the turn never ended.
    func testAFailedTranscriptionAlwaysEndsTheTurn() {
        let client = GPTLiveTranscribeClient(transport: MockLiveWebSocketTransport())
        XCTAssertEqual(client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"a\"b"}"#)?.isFinal, true)
    }

    func testBudgetIgnoresNonFiniteOrNegativeCostsAndWireRejectsNaNAndRealtimeCloseWakesAllWaiters() async {
        let budget = makeBudget(capUSD: 5)
        budget.add(.nan)
        budget.add(.infinity)
        budget.add(-10)
        budget.add(1.25)
        XCTAssertEqual(budget.spentUSD, 1.25, accuracy: 0.0001)
        XCTAssertTrue(budget.allowsMore)
        budget.capUSD = .nan
        XCTAssertEqual(budget.capUSD, 0)
        XCTAssertFalse(budget.allowsMore)
        budget.capUSD = .infinity
        XCTAssertEqual(budget.capUSD, 0)

        XCTAssertThrowsError(try ComputahNDJSONWire.encodeEnvelope(requestID: "r1", method: "act", params: ["x": Double.nan]))

        let transport = RealtimeDialectTransport(inner: MockLiveWebSocketTransport(), sessionSource: [:])
        let cancelled = Task { () -> Bool in
            do {
                _ = try await transport.receiveText()
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        let gotCancel = await cancelled.value
        XCTAssertTrue(gotCancel, "cancelling a waiting receiveText() must wake promptly with CancellationError")

        let w1 = Task { try? await transport.receiveText() }
        let w2 = Task { try? await transport.receiveText() }
        try? await Task.sleep(for: .milliseconds(20))
        transport.close()
        let r1 = await w1.value
        let r2 = await w2.value
        XCTAssertNil(r1)
        XCTAssertNil(r2)
    }
}

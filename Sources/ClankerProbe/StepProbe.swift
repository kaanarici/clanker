import AppKit
import ClankerCore
import Foundation

/// `--step-probe`: a live multi-step task through the real controller, adapter and executor, against a scripted
/// driver and a drawn mock browser, so nothing on the real screen is read or touched. Counts model replies and
/// times each step.
@MainActor
enum StepProbe {
    static func run(args: [String]) async -> Int32 {
        guard let key = AppLaunch.resolveAPIKey(args) else { print("No OpenAI key configured"); return 1 }
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("computah-step-probe.log")
        try? FileManager.default.removeItem(at: logURL)
        setenv("COMPUTAH_LIVE_LOG", logURL.path, 1)
        func arg(_ name: String) -> String? { probeArg(name, in: args) }
        let budget = LiveBudget(capUSD: Double(arg("--cap") ?? "") ?? 0.30,
                                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(arg("--budget") ?? "computah-step-probe-spend.json"))
        let side = Int(arg("--side") ?? "") ?? 1440
        if let detail = arg("--detail") { OpenAIResponsesWebSocketAdapter.imageDetail = detail }
        let task = arg("--task") ?? "Search for weather in Paris"
        guard budget.allowsMore else { print("probe budget reached"); return 1 }

        let browser = MockBrowser()
        var config = ModelConfiguration.preferredTerraFast
        config.allowNetworkTransmission = true
        if let effort = (arg("--effort") ?? arg("--reasoning")).flatMap(ReasoningEffort.init(rawValue:)) { config.reasoningEffort = effort }
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key)
        adapter.budget = budget
        var prefs = CompanionPreferences()
        prefs.model = config
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), budget: budget)
        browser.attach(to: ctrl, side: side)

        var replies = 0, calls: [String] = []
        var done = false, failed = false
        let start = LiveClock.monotonicNanoseconds()
        let ms = { Double(LiveClock.monotonicNanoseconds() - start) / 1e6 }
        adapter.onRawEvent = { type, obj in
            let t = ms()
            DispatchQueue.main.async {
                if type == "response.created" { replies += 1 }
                if type == "response.function_call_arguments.done" { calls.append(String(format: "%6.0f ms %@", t, obj["arguments"] as? String ?? "")) }
                if type == "error" || type == "response.failed" {
                    print("  error: \(String(describing: obj["error"] ?? (obj["response"] as? [String: Any])?["error"]))")
                    failed = true
                }
            }
        }
        let finished = adapter.onTaskFinished
        adapter.onTaskFinished = { finished?(); DispatchQueue.main.async { done = true } }

        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: browser.driver()))
        guard ctrl.isLiveCapture else { print("scripted driver failed"); return 1 }
        await adapter.warmUp()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        replies = 0
        let t0 = ms()
        print("task=\"\(task)\"")
        ctrl.submitOrSteerPrompt(task)
        while !done && !failed && !ctrl.issue.isFatalForProbe && ms() - t0 < 90_000 && budget.allowsMore {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if let issue = ctrl.issue, ctrl.issue.isFatalForProbe { print("  issue: \(issue.title). \(issue.detail ?? "")") }
        let total = ms() - t0
        try? await Task.sleep(nanoseconds: 400_000_000)
        calls.forEach { print("  call \($0)") }
        let steps = ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains(" step ") }
        steps.forEach { print("  \($0.split(separator: " ", maxSplits: 1).last ?? "")") }
        print(String(format: "summary: done=%@ total=%.0fms model_replies=%d actions=%d final_screen=%@ spend_total=$%.4f",
                     done ? "true" : "false", total, replies, browser.actions, browser.state, budget.spentUSD))
        let models = steps.compactMap { line in line.range(of: #"model=\d+"#, options: .regularExpression).map { String(line[$0].dropFirst(6)) } }
        print("RESULT detail=\(OpenAIResponsesWebSocketAdapter.imageDetail) side=\(side) effort=\(config.reasoningEffort.rawValue) done=\(done)"
              + String(format: " total=%.0f", total) + " replies=\(replies) model_ms=\(models.joined(separator: ",")) clicks=\(browser.clickLog.joined(separator: ",")) final=\(browser.state)")
        await ctrl.stopLiveSession()
        return done ? 0 : 2
    }
}

/// A browser window with a search field. Typing fills it; return shows results.
final class MockBrowser: @unchecked Sendable {
    static let window = ComputahWindowInfo(windowID: 10, pid: 4242, title: "Search", bounds: ComputahRect(x: 0, y: 0, width: 1440, height: 900))
    private let lock = NSLock()
    private var typed = ""
    private var submitted = false
    private var focused = false
    private var settings = false
    private var methods: [String] = []
    var actionLog: [String] { lock.withLock { methods } }
    var actions: Int { lock.withLock { methods.count } }
    /// Where each click landed: field, link or miss.
    private var clicks: [String] = []
    var clickLog: [String] { lock.withLock { clicks } }
    /// Targets in window points (top-left origin): the search field and the small Settings link.
    static let field = CGRect(x: 370, y: 400, width: 700, height: 60)
    static let link = CGRect(x: 1296, y: 26, width: 70, height: 26)

    var state: String {
        lock.withLock { settings ? "settings" : submitted ? "results(\(typed))" : (typed.isEmpty ? "empty" : "typed(\(typed))") }
    }

    func act(_ kind: [String: Any]) {
        lock.withLock {
            methods.append(kind["action"] as? String ?? "unknown")
            switch kind["action"] as? String {
            case "click":
                let t = kind["target"] as? [String: Any]
                let p = CGPoint(x: (t?["x"] as? NSNumber)?.doubleValue ?? -1, y: (t?["y"] as? NSNumber)?.doubleValue ?? -1)
                if Self.link.contains(p) { settings = true; clicks.append("link") }
                else if Self.field.contains(p) && !submitted && !settings { focused = true; clicks.append("field") }
                else { focused = false; clicks.append(String(format: "miss(%.0f,%.0f)", p.x, p.y)) }
            case "type_text": if focused { typed += kind["text"] as? String ?? "" }
            case "press_key": if (kind["chord"] as? String)?.lowercased().contains("return") == true, !typed.isEmpty { submitted = true }
            default: break
            }
        }
    }

    @MainActor func attach(to ctrl: LiveCompanionController, side: Int) {
        ctrl.fixtureDesktopContext = "Display 1 (shown), 1440 × 900. Search is the only app. Its window is focused."
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { _ in
            let shot = self.screenshot(maxSide: side)
            return (shot.jpeg, shot.width, shot.height, CGRect(x: 0, y: 0, width: 1440, height: 900))
        }
        ctrl.systemWindowAt = { p in MockBrowser.window.bounds.cgRect.contains(p) ? MockBrowser.window : nil }
    }

    func screenshot(maxSide: Int) -> (jpeg: Data, width: Int, height: Int) {
        let state: (typed: String, submitted: Bool, focused: Bool, settings: Bool) =
            lock.withLock { (self.typed, self.submitted, self.focused, self.settings) }
        let (typed, submitted, focused, settings) = state
        let size = NSSize(width: 1440, height: 900)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(white: 0.92, alpha: 1).setFill()
        NSRect(x: 0, y: 830, width: 1440, height: 70).fill()
        ("search.example" as NSString).draw(at: NSPoint(x: 40, y: 852), withAttributes: [.font: NSFont.systemFont(ofSize: 20)])
        ("Settings" as NSString).draw(at: NSPoint(x: 1300, y: 852), withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.systemBlue])
        if settings {
            ("Settings" as NSString).draw(at: NSPoint(x: 200, y: 720), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
            ("Language: English    Safe search: On" as NSString).draw(at: NSPoint(x: 200, y: 660), withAttributes: [.font: NSFont.systemFont(ofSize: 22)])
        } else if submitted {
            ("Results for \"\(typed)\"" as NSString).draw(at: NSPoint(x: 200, y: 720), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
            ("Paris weather today: 14°C, light rain, wind 12 km/h." as NSString).draw(at: NSPoint(x: 200, y: 660), withAttributes: [.font: NSFont.systemFont(ofSize: 22)])
        } else {
            ("Search the web" as NSString).draw(at: NSPoint(x: 560, y: 560), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 34)])
            let field = NSRect(x: 370, y: 440, width: 700, height: 60)
            NSColor(white: focused ? 0.97 : 0.95, alpha: 1).setFill()
            NSBezierPath(roundedRect: field, xRadius: 30, yRadius: 30).fill()
            (focused ? NSColor.systemBlue : NSColor(white: 0.7, alpha: 1)).setStroke()
            NSBezierPath(roundedRect: field, xRadius: 30, yRadius: 30).stroke()
            ((typed.isEmpty ? "Type a search" : typed) as NSString).draw(at: NSPoint(x: 400, y: 456), withAttributes: [
                .font: NSFont.systemFont(ofSize: 22), .foregroundColor: typed.isEmpty ? NSColor.gray : NSColor.black])
        }
        image.unlockFocus()
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cg, maxSide: maxSide, quality: 0.78),
              let out = CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) })
        else { return (Data(), 1440, 900) }
        return (jpeg, out.width, out.height)
    }

    func driver() -> ScriptedDriver {
        ScriptedDriver { [self] method, paramsData in
            let params = (try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any]) ?? [:]
            return await ProbeDriver.answer(
                method: method,
                params: params,
                window: Self.window,
                appID: "app.search",
                appName: "Search",
                onAct: { self.act($0) }
            )
        }
    }
}

/// Answers driver requests in-process, optionally simulating real driver latency (60 ms act, 30 ms observe).
final class ScriptedDriver: ComputahNDJSONTransport, @unchecked Sendable {
    let isAvailable = true
    let description = "scripted-driver"
    private let simulatedDelay: Bool
    private let handler: @Sendable (String, Data) async -> Any
    private let lock = NSLock()
    private var onLine: (@Sendable (Data) -> Void)?

    init(simulatedDelay: Bool = true, handler: @escaping @Sendable (String, Data) async -> Any) {
        self.simulatedDelay = simulatedDelay
        self.handler = handler
    }

    func start(onLine: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (String) -> Void) throws {
        lock.withLock { self.onLine = onLine }
    }

    func writeLine(_ data: Data) throws {
        guard let req = try JSONSerialization.jsonObject(with: data.dropLast()) as? [String: Any] else { return }
        let method = req["method"] as? String ?? ""
        let reqID = req["request_id"] ?? ""
        let paramsObj = req["params"] as? [String: Any] ?? [:]
        let paramsData = (try? JSONSerialization.data(withJSONObject: paramsObj)) ?? Data("{}".utf8)
        let delay: Double = !simulatedDelay ? 0 : (method == "act" ? 0.06 : (method == "observe" ? 0.03 : 0.01))
        let cb = lock.withLock { onLine }
        Task {
            let result = await self.handler(method, paramsData)
            let reply: [String: Any] = ["type": "result", "request_id": reqID, "ok": true, "result": result]
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if let line = try? JSONSerialization.data(withJSONObject: reply) { cb?(line) }
        }
    }

    func terminate() {}
}

extension LiveIssue? {
    var isFatalForProbe: Bool {
        guard let kind = self?.kind else { return false }
        switch kind {
        case .slowConnection, .displayChanged, .navigationUnconfirmed, .notHeard, .notFinished, .appStillOpen:
            return false
        default:
            return true
        }
    }
}

import AppKit
import ClankerCore
import WebKit

/// `--page-probe <page.html> --task <words> --done <js>`: a live task on a web page in a window that is never shown.
/// The real controller, adapter and model; the page stands in for the desktop, so nothing on the Mac is read,
/// touched or brought forward, and several can run at once. `--instructions` replaces the model's instructions with a file's.
@MainActor
enum PageProbe {
    static func run(args: [String]) async -> Int32 {
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let page = arg("--page-probe"), let task = arg("--task"), let key = AppLaunch.resolveAPIKey(args) else {
            print("Usage: --page-probe <page.html> --task <words> [--done <js>] [--instructions <file>]; needs an OpenAI key")
            return 1
        }
        let budget = LiveBudget(capUSD: Double(arg("--cap") ?? "") ?? 0.30, fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("page-probe-\(ProcessInfo.processInfo.processIdentifier).json"))
        var config = ModelConfiguration.preferredTerraFast
        config.allowNetworkTransmission = true
        let words = arg("--instructions").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key, instructions: words)
        adapter.budget = budget
        var prefs = CompanionPreferences()
        prefs.model = config
        let ctrl = LiveCompanionController(preferences: prefs, modelAdapter: adapter, transcriber: OfflineStubTranscriber(), budget: budget)

        let desktop = PageDesktop(url: URL(fileURLWithPath: page))
        guard await desktop.load() else { print("ERROR: the page didn't load"); return 1 }
        let quiet = Gaps()
        desktop.note = { quiet.note($0) }
        desktop.attach(to: ctrl)
        var replies = 0, calls: [String] = [], done = false
        // Long silences, with the event before and after: where a slow turn lost its time.
        adapter.onOutputsSent = { quiet.note("outputs sent") }
        adapter.onRawEvent = { type, obj in
            quiet.note(type + (type == "error" ? " \((obj["error"] as? [String: Any])?["code"] ?? "")" : ""))
            DispatchQueue.main.async {
                if type == "response.completed", let u = (obj["response"] as? [String: Any])?["usage"] as? [String: Any],
                   (u["output_tokens"] as? Int ?? 0) > 0 { replies += 1; calls.append("--") }
                if type == "response.function_call_arguments.done" { calls.append(obj["arguments"] as? String ?? "") }
            }
        }
        ctrl.onActionReceipt = { r in calls.append("  \(r.ok ? "ok" : "REFUSED") \(r.method) \(r.refusalCode ?? "") \(r.ok ? "" : r.message ?? "")") }
        let finished = adapter.onTaskFinished
        adapter.onTaskFinished = { finished?(); DispatchQueue.main.async { done = true } }
        await ctrl.startLiveSession(driver: ComputahProcessClient(transport: desktop))
        guard ctrl.isLiveCapture else { print("ERROR: the page driver failed"); return 1 }
        await adapter.warmUp()
        try? await Task.sleep(for: .seconds(1))
        if let issue = ctrl.issue { print("ERROR: \(issue.title). \(issue.detail ?? "")"); return 1 }
        replies = 0
        calls = []
        quiet.note("task sent")
        let start = LiveClock.monotonicNanoseconds()
        ctrl.submitOrSteerPrompt(task)
        var approvals = 0
        while !done, LiveClock.elapsedMilliseconds(since: start) < 60_000, budget.allowsMore {
            // Stands in for the person saying yes.
            if ctrl.activeConfirm != nil { approvals += 1; ctrl.approvePendingReview(); _ = ctrl.overlayEngine.resolveConfirm(approved: true) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        quiet.note("end")
        let ms = LiveClock.elapsedMilliseconds(since: start)
        let passed = await desktop.eval("return !!(\(arg("--done") ?? "true"))") as? Bool ?? false
        if args.contains("--verbose") { calls.forEach { print("  \($0)") } }
        let result: [String: Any] = ["passed": passed, "finished": done, "ms": Int(ms), "replies": replies, "actions": desktop.actions,
                                     "approvals": approvals, "spent": budget.spentUSD]
        print("RESULT " + String(decoding: try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        await ctrl.stopLiveSession()
        return passed ? 0 : 2
    }
}

/// What is where on the page, as of the last picture.
private final class PageControls: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ControlUnderPoint] = []
    func set(_ list: [[String: Any]]) {
        let read = list.compactMap { c -> ControlUnderPoint? in
            guard let b = c["bounds"] as? [String: Double], let x = b["x"], let y = b["y"], let w = b["width"], let h = b["height"] else { return nil }
            return ControlUnderPoint(role: c["role"] as? String ?? "", name: c["label"] as? String ?? "", frame: CGRect(x: x, y: y, width: w, height: h), isControl: true)
        }
        lock.withLock { all = read }
    }
    func at(_ p: CGPoint) -> ControlUnderPoint? {
        lock.withLock { all.filter { $0.frame.contains(p) }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height } }
    }
}

private final class Gaps: @unchecked Sendable {
    private let lock = NSLock()
    private var last = (name: "start", at: LiveClock.monotonicNanoseconds())
    func note(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        let gap = LiveClock.elapsedMilliseconds(since: last.at)
        if gap > 4_000 { print("GAP \(Int(gap)) ms, \(last.name) -> \(name)") }
        last = (name, LiveClock.monotonicNanoseconds())
    }
}

/// One hidden web page that answers the driver's protocol: windows, controls, clicks, typing, keys and scrolling.
@MainActor
final class PageDesktop: NSObject, WKNavigationDelegate, ComputahNDJSONTransport, @unchecked Sendable {
    nonisolated let isAvailable = true
    nonisolated override var description: String { "page-driver" }
    private static let size = CGSize(width: 1440, height: 900)
    private static let info = ComputahWindowInfo(windowID: 10, pid: 4242, title: "Harbor Admin", bounds: ComputahRect(x: 0, y: 0, width: 1440, height: 900))
    private let web: WKWebView
    private let window: NSWindow
    private let url: URL
    private var loaded: CheckedContinuation<Bool, Never>?
    private(set) var actions = 0
    private let controls = PageControls()
    var note: (String) -> Void = { _ in }
    nonisolated(unsafe) private var onLine: (@Sendable (Data) -> Void)?

    init(url: URL) {
        self.url = url
        web = WKWebView(frame: CGRect(origin: .zero, size: Self.size))
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: Self.size), styleMask: .borderless, backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.contentView = web
        web.navigationDelegate = self
    }

    func load() async -> Bool {
        await withCheckedContinuation { loaded = $0; web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(returning: true); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loaded?.resume(returning: false); loaded = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loaded?.resume(returning: false); loaded = nil }

    func eval(_ js: String, _ arguments: [String: Any] = [:]) async -> Any? {
        do { return try await web.callAsyncJavaScript(js, arguments: arguments, contentWorld: .page) } catch { print("js error: \(error)"); return nil }
    }

    func attach(to ctrl: LiveCompanionController) {
        ctrl.displayDescriptorsOverride = []
        ctrl.fixtureDesktopContext = "Display 1 (shown), 1440 × 900. Running apps: Harbor [browser]. Frontmost app: Harbor. Its window \"Harbor Admin\" fills the display and has focus."
        ctrl.displayForNewTask = { 1 }
        ctrl.displayScreenshotProvider = { [self] _ in
            let config = WKSnapshotConfiguration()
            config.snapshotWidth = 1280
            note("picture asked")
            let image = try await web.takeSnapshot(configuration: config)
            note("picture taken")
            controls.set(await eval(Self.controlList) as? [[String: Any]] ?? [])
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let jpeg = FrameChangeDetector.encodeJPEG(cgImage: cg, maxSide: 1280, quality: 0.8),
                  let out = CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) })
            else { throw CancellationError() }
            return (jpeg, out.width, out.height, CGRect(origin: .zero, size: Self.size))
        }
        ctrl.controlAt = { [controls] _, p in
            controls.at(p) ?? ControlUnderPoint(role: "AXGroup", name: "", frame: .zero, isControl: false)
        }
        ctrl.systemWindowAt = { Self.info.bounds.cgRect.contains($0) ? Self.info : nil }
        ctrl.systemFocusedPID = { 4242 }
        ctrl.systemFrontWindow = { _ in Self.info }
        ctrl.launchApp = { $0.lowercased().contains("harbor") || $0.lowercased().contains("browser") ? 4242 : nil }
        ctrl.userIdleSeconds = { 10 }
        ctrl.pageState = { _ in nil }
    }

    // MARK: Driver protocol

    nonisolated func start(onLine: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (String) -> Void) throws { self.onLine = onLine }
    nonisolated func terminate() {}
    nonisolated func writeLine(_ data: Data) throws {
        Task { @MainActor in
            guard let req = try? JSONSerialization.jsonObject(with: data.dropLast()) as? [String: Any] else { return }
            let result = await answer(req["method"] as? String ?? "", req["params"] as? [String: Any] ?? [:])
            let reply: [String: Any] = ["type": "result", "request_id": req["request_id"] ?? "", "ok": true, "result": result]
            if let line = try? JSONSerialization.data(withJSONObject: reply) { onLine?(line) }
        }
    }

    private func answer(_ method: String, _ p: [String: Any]) async -> Any {
        let box: [String: Any] = ["x": 0, "y": 0, "width": 1440, "height": 900]
        let app: [String: Any] = ["app_id": "app.harbor", "name": "Harbor", "pid": 4242, "active": true, "hidden": false]
        let lease = p["lease_id"] as? String ?? "lease-10"
        switch method {
        case "health":
            return ["ok": true, "protocol_version": 1, "pid": 1, "uptime_ms": 1, "active_leases": 0, "idle": true,
                    "permissions": ["accessibility_trusted": true, "screen_recording_trusted": true, "input_monitoring_trusted": true,
                                    "screen_locked": false, "secure_input_active": false, "responsible_self": false]]
        case "displays": return [["display_id": 1, "bounds": box, "visible_bounds": box, "scale": 2.0, "is_main": true]]
        case "apps": return [app]
        case "windows":
            return [["window_id": 10, "pid": 4242, "title": "Harbor Admin", "bounds": box, "focused": true, "selectable": true,
                     "minimized": false, "on_screen": true, "layer": 0]]
        case "start": return ["lease_id": "lease-10", "generation": 1, "window_id": 10, "delivery_mode": "background", "app": app]
        case "observe":
            return ["snapshot_id": "snap-\(UUID().uuidString.prefix(6))", "lease_id": lease, "generation": 1, "window_id": 10, "title": "Harbor Admin",
                    "bounds": box, "scale_x": 1.0, "scale_y": 1.0, "root_kind": "window",
                    "elements": await eval(Self.controlList) ?? [], "elapsed_ms": 30]
        case "act":
            actions += 1
            let kind = p["kind"] as? [String: Any] ?? [:], target = kind["target"] as? [String: Any]
            // How far the point is from the middle of what it hit, or of the nearest control: the model's aim, in points.
            if let x = target?["x"], let y = target?["y"], let aim = await eval(Self.aim, ["x": x, "y": y]) as? String { print("AIM \(aim)") }
            _ = await eval(Self.act, ["action": kind["action"] as? String ?? "", "x": target?["x"] ?? -1, "y": target?["y"] ?? -1,
                                      "text": kind["text"] as? String ?? "", "chord": (kind["chord"] as? String ?? "").lowercased(),
                                      "dir": "\(kind["direction"] ?? "down")", "amount": kind["amount"] ?? 4])
            try? await Task.sleep(for: .milliseconds(60))
            return ["snapshot_id": p["snapshot_id"] ?? "", "lease_id": lease, "generation": 1, "delivery_mode": p["delivery_mode"] ?? "background",
                    "effect": "confirmed", "evidence": [], "elapsed_ms": 60]
        case "foreground": return ["foreground_id": "fg", "lease_id": lease, "active": true]
        case "end_foreground": return ["ended": true, "lease_id": lease]
        case "stop": return ["stopped": true, "lease_id": lease, "stop_generation": 2]
        default: return ["ok": true, "shutdown": true]
        }
    }

    private static let controlList = """
    const role = e => e.type === 'checkbox' ? 'AXCheckBox' : e.tagName === 'INPUT' || e.tagName === 'TEXTAREA' ? 'AXTextField'
      : e.tagName === 'TR' ? 'AXRow' : e.tagName === 'A' ? 'AXLink' : 'AXButton';
    return [...document.querySelectorAll('button,input,textarea,a,tr.row,li,aside div,li>span,.pop div')].map((e, i) => { const r = e.getBoundingClientRect();
      return { element_id: i + 1, element_token: 't' + i, role: role(e), label: (e.getAttribute('aria-label') || e.innerText || '').trim(),
        bounds: { x: r.x, y: r.y, width: r.width, height: r.height }, verbs: ['click'], flags: [] } }).filter(e => e.bounds.width > 0);
    """

    private static let aim = """
    const all = [...document.querySelectorAll('button,input,textarea,a,tr.row,li,aside div,li>span,.pop div')].map(e => { const r = e.getBoundingClientRect();
      const out = Math.max(r.left - x, x - r.right, 0) + Math.max(r.top - y, y - r.bottom, 0);
      return { out, dy: y - (r.top + r.height / 2), h: r.height, cy: r.top + r.height / 2, t: (e.getAttribute('aria-label') || e.innerText || '').trim().slice(0, 18) } })
      .filter(e => e.h > 0).sort((a, b) => a.out - b.out || Math.abs(a.dy) - Math.abs(b.dy))[0];
    return [all.out ? 'miss' : 'hit', Math.round(y), Math.round(all.cy), Math.round(all.dy), Math.round(all.h), all.t].join(',');
    """

    private static let act = """
    const at = document.elementFromPoint(x, y), focus = document.activeElement || document.body;
    const mouse = (e, t, n) => e && e.dispatchEvent(new MouseEvent(t, { bubbles: true, cancelable: true, clientX: x, clientY: y, detail: n || 1 }));
    if (/click|press_element|activate/.test(action) && at) {
      const f = at.closest('input,textarea,button,a,[tabindex]'); if (f) f.focus(); else if (focus.blur) focus.blur();
      mouse(at, 'mousedown'); mouse(at, 'mouseup'); at.click ? at.click() : mouse(at, 'click');
      if (action === 'double_click') { mouse(at, 'click', 2); mouse(at, 'dblclick', 2); }
    } else if (/type|text/.test(action)) {
      if (/INPUT|TEXTAREA/.test(focus.tagName)) document.execCommand('insertText', false, text);
    } else if (/key/.test(action)) {
      const names = { return: 'Enter', enter: 'Enter', escape: 'Escape', esc: 'Escape', tab: 'Tab', left: 'ArrowLeft', right: 'ArrowRight', up: 'ArrowUp', down: 'ArrowDown', space: ' ' };
      const parts = chord.split('+'), k = parts.at(-1), cmd = parts.includes('cmd');
      const go = focus.dispatchEvent(new KeyboardEvent('keydown', { key: names[k] || k, metaKey: cmd, bubbles: true, cancelable: true }));
      if (go && cmd && k === 'a' && focus.select) focus.select();
      else if (go && (k === 'delete' || k === 'backspace')) document.execCommand('delete');
      else if (go && k === 'tab') { const all = [...document.querySelectorAll('button,input,textarea,a')]; (all[all.indexOf(focus) + 1] || all[0]).focus(); }
      else if (go && (k === 'return' || k === 'space') && focus.tagName === 'BUTTON') focus.click();
    } else if (/scroll/.test(action)) {
      let e = at || document.body; while (e && e.scrollHeight <= e.clientHeight + 1) e = e.parentElement;
      (e || document.scrollingElement).scrollBy(0, (dir.includes('up') ? -1 : 1) * 130 * amount);
    }
    return true;
    """
}

import AppKit
import ComputahLiveCore
import Foundation

/// `--load-wait`: real apps, real driver, real capture, scripted model. Each run makes one action through the
/// controller and keeps the screenshot the model would get back, then compares it with the screen 2.5 s later.
/// A screenshot that differs from the finished screen inside the target window is stale.
///   `--case safari`: click a link to a page that answers in 150 ms and paints an image 700 ms later
///   (`bench/loadwait/server.py`). `--case textedit`: type a word into a TextEdit document.
/// The driver acts in the background; the pointer is put back after every run.
@MainActor
enum LoadWaitProbe {
    static func run(args: [String]) async -> Int32 {
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        let runs = Int(arg("--runs") ?? "") ?? 20
        let base = arg("--url") ?? "http://127.0.0.1:8765", maxStale = Int(arg("--max-stale") ?? "") ?? 2
        let shots = URL(fileURLWithPath: arg("--shots") ?? NSTemporaryDirectory() + "loadwait-shots")
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let which = arg("--case") ?? "safari"
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("computah-load-wait-\(which).log")
        try? FileManager.default.removeItem(at: logURL)
        setenv("COMPUTAH_LIVE_LOG", logURL.path, 1)
        guard let builtin = NSScreen.screens.compactMap({ $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 })
            .first(where: { CGDisplayIsBuiltin($0) != 0 }) else { print("no built-in display"); return 1 }
        let display = CGDisplayBounds(builtin)

        let socket = ScriptedSocket()
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: socket)
        let ctrl = LiveCompanionController(preferences: CompanionPreferences(), modelAdapter: adapter, transcriber: OfflineStubTranscriber())
        ctrl.displayForNewTask = { builtin }
        await ctrl.startLiveSession()
        guard ctrl.isLiveCapture else { print("driver did not start (set COMPUTAH_BINARY)"); return 1 }
        defer { Task { await ctrl.stopLiveSession() } }
        try? await adapter.ensureConnected()

        print("case=\(which) runs=\(runs)")
        var stale = 0, waits: [Double] = []
        for n in 1...runs {
            let pointer = CGEvent(source: nil)?.location ?? .zero
            defer { CGWarpMouseCursorPosition(pointer) }
            let target: CGRect, call: (String, [String: Any])
            if which == "textedit" {
                _ = osa(#"tell application "TextEdit" to set text of document "edit.txt" to """#)
                guard let w = await window(owner: "TextEdit", title: "edit.txt") else { print("no TextEdit window edit.txt"); return 1 }
                target = w
                call = ("type", ["text": "word \(n) ", "x": (w.midX - display.minX) / display.width, "y": (w.midY - display.minY) / display.height])
            } else {
                _ = osa(#"tell application "Safari" to set URL of (first document whose URL starts with "\#(base)") to "\#(base)/a?n=\#(n)""#)
                guard let w = await window(owner: "Safari", title: "loadwait A \(n)") else { print("page A \(n) never showed"); return 1 }
                try? await Task.sleep(nanoseconds: 700_000_000)
                target = w
                call = ("click", ["x": (w.midX - display.minX) / display.width, "y": (w.midY - display.minY) / display.height])
            }
            let id = "c\(n)"
            socket.script(id: id, name: call.0, args: call.1)
            ctrl.submitOrSteerPrompt("probe run \(n)")
            let deadline = Date().addingTimeInterval(10)
            while socket.image(id) == nil && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
            guard let sent = socket.image(id) else { print("run \(n): no screenshot came back"); return 1 }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let final = try? await ctrl.observeScreen(displayID: builtin).frame.jpegData else { print("no final capture"); return 1 }
            let crop = CGRect(x: target.minX - display.minX, y: target.minY - display.minY, width: target.width, height: target.height)
            let moved = changedCells(sent, final, crop: crop, display: display.size)
            let wait = stepCaptureMS(logURL, run: n)
            let isStale = moved >= 4
            if isStale {
                stale += 1
                try? sent.write(to: shots.appendingPathComponent("\(which)-\(n)-sent.jpg"))
                try? final.write(to: shots.appendingPathComponent("\(which)-\(n)-final.jpg"))
            }
            if let wait { waits.append(wait) }
            print(String(format: "run %2d capture=%@ changed_cells=%d %@", n, wait.map { String(format: "%.0fms", $0) } ?? "?", moved, isStale ? "STALE" : "final"))
        }
        let sorted = waits.sorted()
        let pct = { (q: Double) in sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((q * Double(sorted.count)).rounded(.up)) - 1)] }
        print(String(format: "RESULT case=%@ n=%d stale=%d/%d capture_p50=%.0fms capture_p90=%.0fms capture_max=%.0fms",
                     which, runs, stale, runs, pct(0.5), pct(0.9), sorted.last ?? 0))
        await ctrl.stopLiveSession()
        return stale <= maxStale ? 0 : 2
    }

    /// Cells of a 48×32 grid over `crop` (display points) whose mean luma moved by more than 20 levels.
    static func changedCells(_ a: Data, _ b: Data, crop: CGRect, display: CGSize) -> Int {
        func grid(_ jpeg: Data) -> [UInt8]? {
            guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            let s = CGFloat(img.width) / display.width
            let r = CGRect(x: crop.minX * s, y: crop.minY * s, width: crop.width * s, height: crop.height * s).integral
            return img.cropping(to: r).flatMap { FrameChangeDetector.lumaGrid(from: $0, columns: 48, rows: 32) }
        }
        guard let ga = grid(a), let gb = grid(b), ga.count == gb.count else { return Int.max }
        return zip(ga, gb).filter { abs(Int($0) - Int($1)) > 20 }.count
    }

    /// done→captured of the run's step, from the controller's own step log.
    static func stepCaptureMS(_ log: URL, run n: Int) -> Double? {
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains(" step ") }
        guard lines.count >= n, let r = lines[n - 1].range(of: #"capture=\d+ms"#, options: .regularExpression) else { return nil }
        return Double(lines[n - 1][r].dropFirst(8).dropLast(2))
    }

    static func window(owner: String, title: String) async -> CGRect? {
        for _ in 0..<200 {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            if let w = list.first(where: { $0[kCGWindowOwnerName as String] as? String == owner && $0[kCGWindowName as String] as? String == title }),
               let b = w[kCGWindowBounds as String] as? [String: Double] {
                return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return nil
    }

    @discardableResult
    static func osa(_ script: String) -> String? {
        var err: NSDictionary?
        let out = NSAppleScript(source: script)?.executeAndReturnError(&err).stringValue
        if let err { print("applescript: \(err)") }
        return out
    }
}

/// Plays the model: the first turn of each task gets the scripted call, every later turn ends the task.
/// Keeps the screenshot each call's result carried.
private final class ScriptedSocket: LiveWebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [String] = []
    private var waiting: [CheckedContinuation<String, Error>] = []
    private var next: (id: String, name: String, args: [String: Any])?
    private var images: [String: Data] = [:]
    private var responses = 0

    func script(id: String, name: String, args: [String: Any]) { lock.withLock { next = (id, name, args) } }
    func image(_ id: String) -> Data? { lock.withLock { images[id] } }

    func connect(url: URL, headers: [String: String]) async throws {}
    func close() {}

    func send(text: String) async throws {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        for item in (obj["input"] as? [[String: Any]]) ?? [] {
            guard let id = item["call_id"] as? String,
                  let url = ((item["output"] as? [[String: Any]]) ?? []).first(where: { $0["type"] as? String == "input_image" })?["image_url"] as? String,
                  let comma = url.firstIndex(of: ","), let jpeg = Data(base64Encoded: String(url[url.index(after: comma)...])) else { continue }
            lock.withLock { images[id] = jpeg }
        }
        guard obj["type"] as? String == "response.create", obj["generate"] as? Bool != false else { return }
        let (call, rid) = lock.withLock { () -> ((id: String, name: String, args: [String: Any])?, String) in
            defer { next = nil; responses += 1 }
            return (next, "resp_\(responses)")
        }
        push(["type": "response.created", "response": ["id": rid]])
        if let call {
            push(["type": "response.output_item.added", "item": ["id": "item_\(call.id)", "type": "function_call", "call_id": call.id, "name": call.name]])
            let args = String(data: try JSONSerialization.data(withJSONObject: call.args), encoding: .utf8) ?? "{}"
            push(["type": "response.function_call_arguments.done", "item_id": "item_\(call.id)", "arguments": args])
        }
        push(["type": "response.completed", "response": ["id": rid]])
    }

    func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let ready: String? = lock.withLock {
                if !incoming.isEmpty { return incoming.removeFirst() }
                waiting.append(cont)
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }
    }

    private func push(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj), let text = String(data: data, encoding: .utf8) else { return }
        let waiter: CheckedContinuation<String, Error>? = lock.withLock {
            if !waiting.isEmpty { return waiting.removeFirst() }
            incoming.append(text)
            return nil
        }
        waiter?.resume(returning: text)
    }
}

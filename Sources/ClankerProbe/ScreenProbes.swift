import AppKit
import ClankerCore
import Foundation

/// One live Terra turn against a still image, printing event timings, tool calls and cost.
@MainActor func runProbe(imagePath: String, instruction: String, prefs: CompanionPreferences) async -> Int32 {
    guard let image = NSImage(contentsOfFile: imagePath),
          let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    else { fputs("Cannot read \(imagePath)\n", stderr); return 1 }
    let ctrl = AppLaunch.makeController(prefs, key: AppLaunch.resolveAPIKey(args))
    guard let adapter = ctrl.modelAdapter as? OpenAIResponsesWebSocketAdapter, let budget = ctrl.budget else {
        fputs("--probe needs --live and OPENAI_API_KEY\n", stderr); return 1
    }
    let t0 = LiveClock.monotonicNanoseconds()
    let ms = { Double(LiveClock.monotonicNanoseconds() - t0) / 1e6 }
    var firstEvent: [String: Double] = [:]
    var done = false
    adapter.onRawEvent = { type, obj in
        let t = ms()
        DispatchQueue.main.async {
            if firstEvent[type] == nil { firstEvent[type] = t; print(String(format: "%8.1f ms  %@", t, type)) }
            if type == "response.function_call_arguments.done" {
                print("           call: \(obj["arguments"] as? String ?? "")")
            }
            if type == "error" || type == "response.failed" { print("           \(obj)") }
            if type == "response.completed" || type == "response.failed" || type == "error" {
                if let u = (obj["response"] as? [String: Any])?["usage"] { print("           usage: \(u)") }
                done = true
            }
        }
    }
    print("model=\(prefs.model.modelID) effort=\(prefs.model.reasoningEffort.rawValue) tier=\(prefs.model.speedTier.rawValue) spent_before=$\(String(format: "%.4f", budget.spentUSD))")
    await adapter.warmUp()
    while !done && ms() < 15_000 { try? await Task.sleep(nanoseconds: 5_000_000) }
    done = false
    print(String(format: "--- warm-up done at %.1f ms; sending task", ms()))
    let sendAt = ms()
    let obs = ctrl.publishFreshFixtureObservation(signature: "probe-task", jpegData: jpeg)
    await adapter.submitInstruction(
        instruction, observation: obs, frame: ctrl.capturePipeline.latestFrame, deicticCrop: nil,
        steeringRevision: ctrl.coordinator.steeringRevision, displayGeneration: ctrl.coordinator.displayGeneration,
        connectionNamespace: ctrl.coordinator.connectionNamespace)
    while !done && ms() < sendAt + 60_000 { try? await Task.sleep(nanoseconds: 5_000_000) }
    try? await Task.sleep(nanoseconds: 300_000_000)
    print(String(format: "task: first event %.1f ms after send; spent_total=$%.4f", (firstEvent["response.created"] ?? sendAt) - sendAt, budget.spentUSD))
    return 0
}

/// One live task end to end through the `computah` driver: Terra sees the composer's display,
/// its tool calls act on real windows, and every receipt and the cost are logged. With `--speak` the task
/// is spoken by `say` and goes through the real VAD and transcriber instead of being typed.
/// `--approve` says yes to approval cards, `--then <words>` asks for more once a task ends (repeatable), and
/// `--interject <seconds> <words>` talks over it. `--minutes` is how long each task may take.
/// `--only-apps chrome,textedit` keeps it out of every other app.
/// `--budget-file`/`--cap` keep spend out of the app's own file; app notes and settings are never written.
@MainActor func runScreenProbe(instruction: String, prefs: CompanionPreferences, logFilePath: String?) async -> Int32 {
    var logLines: [String] = []
    func emit(_ line: String) {
        print(line)
        fflush(stdout)
        logLines.append(line)
        if let logFilePath {
            try? (logLines.joined(separator: "\n") + "\n").write(toFile: logFilePath, atomically: true, encoding: .utf8)
        }
    }
    func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }

    let budget = LiveBudget(capUSD: Double(arg("--cap") ?? "") ?? 2.0,
                            fileURL: URL(fileURLWithPath: arg("--budget-file") ?? NSTemporaryDirectory() + "computah-probe-spend.json"))
    let ctrl = AppLaunch.makeController(prefs, key: AppLaunch.resolveAPIKey(args), budget: budget)
    // A test may use the person's Mac, never the windows they left open.
    if let only = arg("--only-apps")?.split(separator: ",").map({ $0.lowercased() }) {
        ctrl.launchApp = { name in only.contains { name.lowercased().contains($0) } ? await AppLaunch.openOrFindApp(named: name) : nil }
        ctrl.frontAppPID = {
            guard let app = NSWorkspace.shared.frontmostApplication, let name = app.localizedName?.lowercased(), only.contains(where: name.contains) else { return nil }
            return app.pid
        }
        ctrl.systemWindowAt = { p in
            guard let window = LiveCompanionController.windowServerTopmost(at: p, ownVisible: []) else { return nil }
            let owner = NSRunningApplication(processIdentifier: pid_t(window.pid))?.localizedName?.lowercased() ?? ""
            // Save and Open panels belong to a nameless service. No process has the number 0, so the driver refuses whatever is aimed there.
            return owner.isEmpty || only.contains(where: owner.contains) ? window : ComputahWindowInfo(windowID: window.windowID, pid: 0, title: window.title, bounds: window.bounds, layer: window.layer)
        }
    }
    ctrl.preferencesFile = nil
    ctrl.appNotesFile = nil
    ctrl.appNotes = [:]
    guard let adapter = ctrl.modelAdapter as? OpenAIResponsesWebSocketAdapter else {
        emit("ERROR: --probe-window needs --live and an API key")
        return 1
    }
    await ctrl.startLiveSession()
    emit("driver: backend=\(ctrl.driverHealth.backend) ok=\(ctrl.driverHealth.ok) detail=\(ctrl.driverHealth.detail)")
    guard ctrl.isLiveCapture else {
        emit("ERROR: computah driver unavailable")
        await ctrl.stopLiveSession()
        return 1
    }
    let spentBefore = budget.spentUSD
    emit("model=\(prefs.model.modelID) effort=\(prefs.model.reasoningEffort.rawValue) tier=\(prefs.model.speedTier.rawValue) fg_per_action=\(prefs.preferForegroundControl) spent_before=$\(String(format: "%.4f", spentBefore))")

    // The latest words the transcriber produced (partials while speaking, then the final transcript).
    var heard = ""
    let t0 = LiveClock.monotonicNanoseconds()
    let ms = { Double(LiveClock.monotonicNanoseconds() - t0) / 1e6 }
    var warmupDone = false
    var taskStarted = false
    var finished = false
    var turnToolCalls = 0
    var replies = 0
    var receipts: [ComputahActionReceipt] = []
    let maxReplies = Int(arg("--max-steps") ?? "").map { max(1, min(80, $0)) } ?? 15
    ctrl.onActionReceipt = { r in
        receipts.append(r)
        emit(String(format: "%8.1f ms  receipt: %@ ok=%@ refusal=%@ msg=%@", ms(), r.method, r.ok ? "true" : "false", r.refusalCode ?? "none", r.message ?? ""))
    }
    adapter.onRawEvent = { type, obj in
        let t = ms()
        DispatchQueue.main.async {
            switch type {
            case "response.created":
                turnToolCalls = 0
            case "response.output_item.added":
                if let item = obj["item"] as? [String: Any], (item["type"] as? String) == "function_call" {
                    turnToolCalls += 1
                    emit(String(format: "%8.1f ms  tool: %@", t, (item["name"] as? String) ?? "?"))
                }
            case "response.function_call_arguments.done":
                emit(String(format: "%8.1f ms  args: %@", t, (obj["arguments"] as? String) ?? ""))
            case "response.output_text.done":
                if let txt = obj["text"] as? String, !txt.isEmpty { emit(String(format: "%8.1f ms  text: %@", t, txt)) }
            case "error", "response.failed":
                emit(String(format: "%8.1f ms  error: %@", t, "\(obj)"))
                warmupDone = true
                if taskStarted { finished = true }
            case "response.completed":
                let usage = (obj["response"] as? [String: Any])?["usage"] as? [String: Any]
                // Warm-up and screen preloads (`generate: false`) produce no output tokens: they are not replies.
                let generated = ((usage?["output_tokens"] as? Int) ?? 0) > 0
                warmupDone = true
                guard taskStarted, generated else { break }
                replies += 1
                emit(String(format: "%8.1f ms  reply %d (tools=%d) usage=%@", t, replies, turnToolCalls, "\(usage ?? [:])"))
                if replies >= maxReplies { finished = true }
            default:
                break
            }
        }
    }

    let ended = adapter.onTaskFinished
    adapter.onTaskFinished = { ended?(); DispatchQueue.main.async { finished = true } }

    await adapter.warmUp()
    while !warmupDone && ms() < 15_000 { try? await Task.sleep(nanoseconds: 10_000_000) }
    if args.contains("--speak") {
        guard let samples = spokenSamples(instruction) else { emit("ERROR: say failed"); return 1 }
        ctrl.voiceState = .listening
        do { try await ctrl.transcriber.start() } catch { emit("ERROR: transcriber: \(error)"); return 1 }
        emit(String(format: "--- warm-up done at %.1f ms; speaking %.0f ms: %@", ms(), Double(samples.count) / 24, instruction))
        // Real time, 20 ms chunks: half a second of room tone, the words, then silence for the endpointer.
        let all = [Float](repeating: 0, count: 12_000) + samples + [Float](repeating: 0, count: 72_000)
        let start = LiveClock.monotonicNanoseconds()
        var speechEndAt: Double?
        for (k, offset) in stride(from: 0, to: all.count, by: 480).enumerated() {
            ctrl.audioPipeline.ingestFloatSamples(Array(all[offset..<min(all.count, offset + 480)]))
            if !ctrl.liveTranscript.isEmpty { heard = ctrl.liveTranscript }
            if speechEndAt == nil, offset >= 12_000 + samples.count {
                speechEndAt = ms()
                taskStarted = true
                emit(String(format: "%8.1f ms  task_start (speech end)", ms()))
            }
            let due = start + UInt64(k + 1) * 20_000_000
            let now = LiveClock.monotonicNanoseconds()
            if due > now { try? await Task.sleep(nanoseconds: due - now) }
        }
    } else {
        emit(String(format: "--- warm-up done at %.1f ms; task: %@", ms(), instruction))
        taskStarted = true
        emit(String(format: "%8.1f ms  task_start (typed)", ms()))
        ctrl.submitOrSteerPrompt(instruction)
    }

    var followUps = args.indices.filter { args[$0] == "--then" && args.indices.contains($0 + 1) }.map { args[$0 + 1] }
    var interjections = args.indices.filter { args[$0] == "--interject" && args.indices.contains($0 + 2) }
        .map { (at: (Double(args[$0 + 1]) ?? 0) * 1000, words: args[$0 + 2]) }
    let taskMS = (Double(arg("--minutes") ?? "") ?? 2) * 60_000
    var taskAt = ms(), asked: String?
    while ms() - taskAt < taskMS {
        if !ctrl.liveTranscript.isEmpty { heard = ctrl.liveTranscript }
        if let next = interjections.first, ms() - taskAt >= next.at, !finished {
            interjections.removeFirst()
            emit(String(format: "%8.1f ms  interjects: %@", ms(), next.words))
            ctrl.submitOrSteerPrompt(next.words)
        }
        if let ask = ctrl.activeConfirm, ask.id != asked {
            asked = ask.id
            emit(String(format: "%8.1f ms  asks: %@", ms(), ask.label))
            if args.contains("--approve") {
                try? await Task.sleep(for: .milliseconds(700))
                if ctrl.pendingReview != nil { ctrl.approvePendingReview() } else { ctrl.handleConfirmTabKey() }
            }
        }
        if finished {
            guard !followUps.isEmpty else { break }
            let next = followUps.removeFirst()
            emit(String(format: "%8.1f ms  then: %@", ms(), next))
            try? await Task.sleep(for: .milliseconds(1_200))
            finished = false
            replies = 0
            taskAt = ms()
            ctrl.submitOrSteerPrompt(next)
        }
        if budget.spentUSD - spentBefore >= 1.0 {
            emit("BUDGET GUARD: reached the $1.00 per-task cap, stopping.")
            break
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    for label in ctrl.overlayEngine.annotationSummaries() { emit("on screen: \(label.kind) \(label.id) \((label.text ?? "").replacingOccurrences(of: "\n", with: " "))") }
    if args.contains("--speak") { emit("heard: \(heard)") }
    emit(String(format: "%8.1f ms  task_end finished=%@", ms(), finished ? "true" : "false"))
    try? await Task.sleep(nanoseconds: 300_000_000)
    emit(String(format: "summary: replies=%d receipts=%d ok=%d spent_run=$%.4f spent_total=$%.4f",
                replies, receipts.count, receipts.filter(\.ok).count, max(0, budget.spentUSD - spentBefore), budget.spentUSD))
    await ctrl.stopLiveSession()
    return finished ? 0 : 2
}

/// 24 kHz mono samples of `text` from macOS `say`.
func spokenSamples(_ text: String) -> [Float]? {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-speech-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEI16@24000", text]
    guard (try? p.run()) != nil else { return nil }
    p.waitUntilExit()
    guard let data = try? Data(contentsOf: url), let r = data.range(of: Data("data".utf8)) else { return nil }
    let pcm = data[(r.upperBound + 4)...]
    return stride(from: pcm.startIndex, to: pcm.endIndex - 1, by: 2).map { i in
        Float(Int16(bitPattern: UInt16(pcm[i]) | UInt16(pcm[i + 1]) << 8)) / 32_768
    }
}

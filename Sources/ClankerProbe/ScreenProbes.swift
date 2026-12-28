import AppKit
import ClankerCore
import Foundation

/// One live task end to end through the `computah` driver: Terra sees the composer's display,
/// its tool calls act on real windows, and every receipt and the cost are logged. With `--speak` the task
/// is spoken by `say` and goes through the real VAD and transcriber instead of being typed.
/// `--approve` says yes to approval cards, `--then <words>` asks for more once a task ends (repeatable), and
/// `--interject <seconds> <words>` talks over it. `--minutes` is how long each task may take.
/// `--only-apps chrome,textedit` keeps it out of every other app.
/// `--budget-file`/`--cap` keep spend out of the app's own file; app notes and settings are never written.
@MainActor func runScreenProbe(instruction: String, prefs: CompanionPreferences, logFilePath: String?) async -> Int32 {
    let logHandle: FileHandle? = logFilePath.flatMap { path in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }
    defer { try? logHandle?.close() }
    func emit(_ line: String) {
        print(line)
        fflush(stdout)
        if let logHandle, let data = (line + "\n").data(using: .utf8) {
            try? logHandle.write(contentsOf: data)
        }
    }
    func arg(_ name: String) -> String? { probeArg(name, in: args) }

    let budget = LiveBudget(capUSD: Double(arg("--cap") ?? "") ?? 2.0,
                            fileURL: URL(fileURLWithPath: arg("--budget-file") ?? NSTemporaryDirectory() + "computah-probe-spend.json"))
    // The controller copies its preferences back to the budget when it starts.
    var probePrefs = prefs
    probePrefs.spendCapUSD = min(prefs.spendCapUSD, budget.capUSD)
    let ctrl = AppLaunch.makeController(probePrefs, key: AppLaunch.resolveAPIKey(args), budget: budget)
    guard budget.allowsMore else {
        emit("BUDGET GUARD: shared spending limit reached before task start.")
        return 1
    }
    // A test may use the person's Mac, never the windows they left open.
    if let only = arg("--only-apps")?.split(separator: ",").map({ $0.lowercased() }) {
        let names = Set(only.map { $0.trimmingCharacters(in: .whitespaces) })
        func allowed(_ app: String) -> Bool {
            let name = app.lowercased()
            return names.contains(name) || (name == "google chrome" && names.contains("chrome"))
                || (name.hasSuffix(" creator studio") && names.contains(String(name.dropLast(" creator studio".count))))
        }
        ctrl.launchApp = { name in allowed(name) ? await AppLaunch.openOrFindApp(named: name) : nil }
        ctrl.frontAppPID = {
            guard let app = NSWorkspace.shared.frontmostApplication, let name = app.localizedName, allowed(name) else { return nil }
            return app.pid
        }
        ctrl.allowsInputToPID = { pid in
            guard let process = pid_t(exactly: pid), let app = NSRunningApplication(processIdentifier: process) else { return false }
            if app.bundleIdentifier == "com.apple.appkit.xpc.openAndSavePanelService" {
                return NSWorkspace.shared.frontmostApplication?.localizedName.map(allowed) == true
            }
            return app.localizedName.map(allowed) == true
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
    var warmupFailed = false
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
                if !taskStarted { warmupFailed = true }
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
    if warmupFailed {
        emit("ERROR: warm-up failed")
        await ctrl.stopLiveSession()
        return 1
    }
    if args.contains("--speak") {
        guard let samples = ProbeAudio.spokenSamples(instruction) else {
            emit("ERROR: say failed")
            await ctrl.stopLiveSession()
            return 1
        }
        ctrl.voiceState = .listening
        do { try await ctrl.transcriber.start() } catch {
            emit("ERROR: transcriber: \(error)")
            await ctrl.stopLiveSession()
            return 1
        }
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
        .sorted { $0.at < $1.at }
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

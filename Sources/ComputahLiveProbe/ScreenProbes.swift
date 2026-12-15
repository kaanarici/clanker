import AppKit
import ComputahLiveCore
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
        instruction, observation: obs, frame: ctrl.capturePipeline.mailbox.peekLatest(), deicticCrop: nil,
        steeringRevision: ctrl.coordinator.steeringRevision, displayGeneration: ctrl.coordinator.displayGeneration,
        connectionNamespace: ctrl.coordinator.connectionNamespace)
    while !done && ms() < sendAt + 60_000 { try? await Task.sleep(nanoseconds: 5_000_000) }
    try? await Task.sleep(nanoseconds: 300_000_000)
    print(String(format: "task: first event %.1f ms after send; spent_total=$%.4f", (firstEvent["response.created"] ?? sendAt) - sendAt, budget.spentUSD))
    return 0
}

/// One live task end to end through the `computah` driver: Terra sees the composer's display,
/// its tool calls act on real windows, and every receipt and the cost are logged.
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

    let ctrl = AppLaunch.makeController(prefs, key: AppLaunch.resolveAPIKey(args))
    guard let adapter = ctrl.modelAdapter as? OpenAIResponsesWebSocketAdapter, let budget = ctrl.budget else {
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
    do {
        let screen = try await ctrl.observeScreen()
        emit("screen: \"\(screen.observation.windowTitle)\" \(screen.frame.width)x\(screen.frame.height) jpeg_bytes=\(screen.frame.jpegData?.count ?? 0)")
        emit(screen.observation.desktopContext ?? "")
    } catch {
        emit("ERROR: screenshot failed: \(error.localizedDescription)")
        await ctrl.stopLiveSession()
        return 1
    }

    let t0 = LiveClock.monotonicNanoseconds()
    let ms = { Double(LiveClock.monotonicNanoseconds() - t0) / 1e6 }
    var warmupDone = false
    var turnCompleted = false
    var turnToolCalls = 0
    var receipts: [ComputahActionReceipt] = []
    var maxSteps = 10
    if let si = args.firstIndex(of: "--max-steps"), si + 1 < args.count, let parsed = Int(args[si + 1]) {
        maxSteps = max(1, min(30, parsed))
    }
    ctrl.onActionReceipt = { r in
        receipts.append(r)
        emit(String(format: "%8.1f ms  receipt: %@ ok=%@ refusal=%@ msg=%@", ms(), r.method, r.ok ? "true" : "false", r.refusalCode ?? "none", r.message ?? ""))
    }
    adapter.onRawEvent = { type, obj in
        let t = ms()
        DispatchQueue.main.async {
            switch type {
            case "response.created":
                turnCompleted = false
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
                turnCompleted = true
                turnToolCalls = 0
            case "response.completed":
                if let u = (obj["response"] as? [String: Any])?["usage"] {
                    emit(String(format: "%8.1f ms  completed (tools=%d) usage=%@", t, turnToolCalls, "\(u)"))
                }
                warmupDone = true
                turnCompleted = true
            default:
                break
            }
        }
    }

    await adapter.warmUp()
    while !warmupDone && ms() < 15_000 { try? await Task.sleep(nanoseconds: 10_000_000) }
    turnCompleted = false
    emit(String(format: "--- warm-up done at %.1f ms; task: %@", ms(), instruction))
    ctrl.submitOrSteerPrompt(instruction)

    let deadline = ms() + 120_000
    while ms() < deadline {
        if turnCompleted && turnToolCalls == 0 { break }
        if receipts.count >= maxSteps && turnCompleted { break }
        if budget.spentUSD - spentBefore >= 2.0 {
            emit("BUDGET GUARD: reached the $2.00 probe cap, stopping.")
            break
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }
    try? await Task.sleep(nanoseconds: 300_000_000)
    emit(String(format: "summary: receipts=%d ok=%d spent_run=$%.4f spent_total=$%.4f",
                receipts.count, receipts.filter(\.ok).count, max(0, budget.spentUSD - spentBefore), budget.spentUSD))
    await ctrl.stopLiveSession()
    return receipts.contains(where: \.ok) ? 0 : 2
}

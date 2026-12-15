import AppKit
import ComputahLiveCore
import Foundation

/// `--voice-probe`: live voice-latency check that never touches the screen. Speech comes from macOS `say`, played
/// in real time through the real VAD; the screenshot is a drawn mock app window. Prints, per turn: speech end →
/// final transcript → first tool call → tool call complete. Spend is capped by a separate probe budget.
@MainActor
enum VoiceProbe {
    struct Turn {
        var onset: UInt64 = 0, vadEnd: UInt64 = 0, speechEnd: UInt64 = 0, final: UInt64 = 0, firstTool: UInt64 = 0, toolDone: UInt64 = 0
        var partialsBeforeCommit = 0, lastPartialAt: UInt64 = 0, committed = false
        var text = "", call = "", lastPartial = "", usage = "", wordsOnly = false
    }

    static func run(args: [String]) async -> Int32 {
        let keyURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ComputahLive/openai-api-key")
        guard let key = (try? String(contentsOf: keyURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            print("no key file"); return 1
        }
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        let budget = LiveBudget(capUSD: Double(arg("--cap") ?? "") ?? 0.45,
                                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(arg("--budget") ?? "computah-voice-probe-spend.json"))
        let phrase = arg("--phrase") ?? "Click the Export button."
        transcribeOnly = args.contains("--transcribe-only")
        guard let samples = say(phrase), let sample = mockScreen(tag: "x") else { print("say or mock screen failed"); return 1 }
        print("speech: \"\(phrase)\" \(samples.count / 24) ms; screenshot \(sample.count) bytes (mock window, new contents every turn)")
        let runs = max(1, Int(args.firstIndex(of: "--runs").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? 2))
        let modes = args.firstIndex(of: "--modes").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1].split(separator: ",").map(String.init) : nil }
            ?? ["before", "after", "native"]
        for mode in modes {
            for i in 1...runs {
                guard budget.allowsMore else { print("probe budget reached"); break }
                // A fresh screenshot every turn, as in real use, so nothing of it is in the prompt cache yet.
                guard let jpeg = mockScreen(tag: UUID().uuidString) else { return 1 }
                let t = await turn(mode: mode, samples: samples, jpeg: jpeg, key: key, budget: budget)
                func ms(_ a: UInt64, _ b: UInt64) -> String { a > 0 && b >= a ? String(format: "%5.0f", Double(b - a) / 1e6) : "    -" }
                print("\(mode.padding(toLength: 6, withPad: " ", startingAt: 0)) #\(i) vad_wait=\(ms(t.speechEnd, t.vadEnd)) speech_end→final=\(ms(t.speechEnd, t.final))"
                      + " final→first_tool=\(ms(t.final > 0 ? t.final : t.vadEnd, t.firstTool)) first_tool→call_done=\(ms(t.firstTool, t.toolDone))"
                      + " speech_end→call_done=\(ms(t.speechEnd, t.toolDone)) words_only=\(t.wordsOnly) \(t.usage)"
                      + " partials_before_commit=\(t.partialsBeforeCommit) last_partial_at=\(ms(t.speechEnd, t.lastPartialAt))ms partial=\"\(t.lastPartial)\" heard=\"\(t.text)\" call=\(t.call)")
            }
        }
        print(String(format: "probe spend: $%.4f", budget.spentUSD))
        return 0
    }

    /// Measure transcription only: no model turn, no screenshot, almost no cost.
    nonisolated(unsafe) static var transcribeOnly = false

    private static func turn(mode: String, samples: [Float], jpeg: Data, key: String, budget: LiveBudget) async -> Turn {
        let box = TurnBox()
        let native = mode == "native"
        var config: ModelConfiguration = native ? .realtimeNative : .preferredTerraFast
        config.allowNetworkTransmission = true
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: config, runtimeAPIKey: key)
        adapter.budget = budget
        adapter.onRawEvent = { type, obj in
            let now = LiveClock.monotonicNanoseconds()
            if type == "response.output_item.added", ((obj["item"] as? [String: Any])?["type"] as? String) == "function_call" {
                box.mutate { if $0.firstTool == 0 { $0.firstTool = now } }
            }
            if type == "response.function_call_arguments.done" {
                box.mutate { if $0.toolDone == 0 { $0.toolDone = now; $0.call = obj["arguments"] as? String ?? "" } }
            }
            if type == "response.completed", let u = (obj["response"] as? [String: Any])?["usage"] as? [String: Any] {
                let cached = (u["input_tokens_details"] as? [String: Any])?["cached_tokens"] ?? 0
                let write = (u["input_tokens_details"] as? [String: Any])?["cache_write_tokens"] ?? 0
                box.mutate { $0.usage = "in=\(u["input_tokens"] ?? 0) cached=\(cached) write=\(write) out=\(u["output_tokens"] ?? 0)" }
            }
            if type == "error" || type == "response.failed" { print("  \(type): \(String(describing: obj["error"] ?? (obj["response"] as? [String: Any])?["status_details"]))") }
        }
        if !transcribeOnly {
            await adapter.warmUp()
            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        let transcriber = GPTLiveTranscribeClient(allowNetworkTransmission: true, runtimeAPIKey: key)
        // "gated" sends audio only around speech; every other mode streams all of it.
        transcriber.sendsOnlySpeech = mode == "gated"
        let pipeline = AudioVoicePipeline()
        pipeline.meter.endSilenceMS = mode == "before" ? 800 : VoiceActivityMeter.defaultEndSilenceMS
        if !native {
            transcriber.setHandlers(onDelta: { partial in
                let now = LiveClock.monotonicNanoseconds()
                box.mutate { $0.lastPartial = partial.text; $0.lastPartialAt = now; if !$0.committed { $0.partialsBeforeCommit += 1 } }
                pipeline.meter.transcriptLooksUnfinished = SpeechEndpointer.looksUnfinished(partial.text)
            }, onFinal: { u in
                box.mutate { if $0.final == 0 { $0.final = LiveClock.monotonicNanoseconds(); $0.text = u.text } }
            })
            try? await transcriber.start()
        }

        let obs = screenObservation(jpeg: jpeg)
        pipeline.onAudioChunk = { chunk, onset in
            if onset { box.mutate { $0.onset = chunk.captureMonotonicNS } }
            if native { adapter.streamAudio(chunk, speechOnset: onset) } else { Task { await transcriber.appendAudioChunk(chunk, speechOnset: onset) } }
            if onset && mode != "before" && !transcribeOnly { Task { await adapter.preload(observation: obs.observation, frame: obs.frame) } }
        }
        pipeline.onSpeechEnd = { endNS in
            box.mutate { $0.vadEnd = endNS; $0.speechEnd = endNS - UInt64(pipeline.meter.lastEndSilenceMS) * 1_000_000; $0.committed = true }
            if native {
                Task { await adapter.submitAudioTurn(observation: obs.observation, steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1) }
            } else {
                Task { await transcriber.commitTurn(endedAtMonotonicNS: endNS) }
            }
        }

        // Real-time playback: 20 ms chunks, half a second of room tone first, 1.5 s of silence after.
        let all = [Float](repeating: 0, count: 12_000) + samples + [Float](repeating: 0, count: 36_000)
        let start = LiveClock.monotonicNanoseconds()
        for (k, offset) in stride(from: 0, to: all.count, by: 480).enumerated() {
            pipeline.ingestFloatSamples(Array(all[offset..<min(all.count, offset + 480)]))
            let due = start + UInt64(k + 1) * 20_000_000
            let now = LiveClock.monotonicNanoseconds()
            if due > now { try? await Task.sleep(nanoseconds: due - now) }
        }

        if !native {
            for _ in 0..<300 where box.get().final == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            if box.get().final > 0 && !transcribeOnly {
                box.mutate { $0.wordsOnly = adapter.preloadedFrameID == 1 }
                await adapter.submitInstruction(box.get().text, observation: obs.observation, frame: obs.frame, deicticCrop: nil,
                                                steeringRevision: 1, displayGeneration: 1, connectionNamespace: 1)
            }
        }
        for _ in 0..<1_500 where box.get().toolDone == 0 && !transcribeOnly { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Task.sleep(nanoseconds: 400_000_000)  // let usage arrive for the budget
        await transcriber.stop()
        await adapter.disconnect()
        return box.get()
    }

    private static func screenObservation(jpeg: Data) -> (observation: Observation, frame: CapturedFrame) {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let obs = Observation(
            frameID: 1, epoch: 0, displayGeneration: 0, windowID: 1, windowTitle: "Built-in Display", windowBoundsCG: bounds,
            transform: CoordinateTransform(displayGeneration: 0, displayID: 1, primaryDisplayHeight: 900, targetBoundsCG: bounds,
                                           imagePixelSize: CGSize(width: 1440, height: 900)),
            snapshotID: "probe", regionRevision: 1, targetRegionHash: 1,
            desktopContext: "Displays: Built-in Display (id 1, shown, composer, cursor)\nWindows on Built-in Display: Keynote — \"Q4 Review\"\nRunning apps: Keynote\nFrontmost app: Keynote")
        let frame = CapturedFrame(frameID: 1, width: 1440, height: 900, windowID: 1, windowBoundsCG: bounds, displayID: 1,
                                  displayScale: 2, lumaGrid16x16: [], targetCropHash: 1, jpegData: jpeg)
        return (obs, frame)
    }

    /// 24 kHz mono samples of `text` from `say`.
    private static func say(_ text: String) -> [Float]? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-probe.wav")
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

    /// A plain mock app window with a toolbar of buttons, drawn offscreen.
    private static func mockScreen(tag: String) -> Data? {
        let size = NSSize(width: 1440, height: 900)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(white: 0.93, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor.white.setFill()
        NSRect(x: 120, y: 80, width: 1200, height: 700).fill()
        NSColor(white: 0.85, alpha: 1).setFill()
        NSRect(x: 120, y: 700, width: 1200, height: 80).fill()
        let font = NSFont.systemFont(ofSize: 22, weight: .medium)
        for (i, title) in ["Save Draft", "Export", "Share"].enumerated() {
            let r = NSRect(x: 820 + i * 165, y: 717, width: 150, height: 46)
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            (title as NSString).draw(at: NSPoint(x: r.minX + 22, y: r.minY + 10), withAttributes: [.font: font, .foregroundColor: NSColor.white])
        }
        ("Q4 Review" as NSString).draw(at: NSPoint(x: 150, y: 730), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 26)])
        ("Quarterly review notes: export the final deck and confirm the Q4 milestones." as NSString)
            .draw(at: NSPoint(x: 160, y: 600), withAttributes: [.font: NSFont.systemFont(ofSize: 20)])
        for line in 0..<12 {
            ("\(line + 1). Item \(tag.prefix(8))-\(line * 37 % 11): follow up on milestone \(tag.suffix(4)) \(line)" as NSString)
                .draw(at: NSPoint(x: 160, y: 550 - line * 36), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
        }
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    final class TurnBox: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Turn()
        func get() -> Turn { lock.withLock { t } }
        func mutate(_ body: (inout Turn) -> Void) { lock.withLock { body(&t) } }
    }
}

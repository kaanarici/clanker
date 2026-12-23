import AppKit
import ClankerCore
import ClankerUI
import Foundation

// Developer probes and benchmarks. Not shipped in the app.
let args = CommandLine.arguments
// A probe may read the saved key, but never writes to the person's settings, notes or spending.
UserFiles.useScratch()

if args.contains("--check-local") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await LocalModelCheck.run(args)) }
        NSApplication.shared.run()
    }
}

if args.contains("--step-probe") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await StepProbe.run(args: args)) }
        NSApplication.shared.run()
    }
}

if args.contains("--page-probe") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await PageProbe.run(args: args)) }
        NSApplication.shared.run()
    }
}

if args.contains("--hear") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await HearProbe.run(args: args)) }
        NSApplication.shared.run()
    }
}

if args.contains("--load-wait") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await LoadWaitProbe.run(args: args)) }
        NSApplication.shared.run()
    }
}

if args.contains("--voice-probe") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await VoiceProbe.run(args: args)) }
        NSApplication.shared.run()
    }
}

if let idx = args.firstIndex(of: "--probe-window"), idx + 2 < args.count {
    let prefs = AppLaunch.parsePreferences(args, hasKey: AppLaunch.resolveAPIKey(args) != nil, devFlags: true)
    let instruction = args[idx + 2]
    let logPath: String? = {
        if let li = args.firstIndex(of: "--log-file"), li + 1 < args.count {
            return args[li + 1]
        }
        return nil
    }()
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await runScreenProbe(instruction: instruction, prefs: prefs, logFilePath: logPath)) }
        NSApplication.shared.run()
    }
}

if let idx = args.firstIndex(of: "--probe"), idx + 2 < args.count {
    let prefs = AppLaunch.parsePreferences(args, hasKey: AppLaunch.resolveAPIKey(args) != nil, devFlags: true)
    let image = args[idx + 1], instruction = args[idx + 2]
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await runProbe(imagePath: image, instruction: instruction, prefs: prefs)) }
        NSApplication.shared.run()
    }
}

if let idx = args.firstIndex(of: "--qualify") {
    let outPath = (idx + 1 < args.count) ? args[idx + 1] : FileManager.default.currentDirectoryPath + "/qualification_output"
    let outURL = URL(fileURLWithPath: outPath, isDirectory: true)
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0

    Task { @MainActor in
        do {
            let report = try await QualificationRunner.run(outputDirectory: outURL)
            let allOK = report.scenariosPassed.values.allSatisfy { $0 }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            exitCode = allOK ? 0 : 1
        } catch {
            fputs("Qualification failed: \(error)\n", stderr)
            exitCode = 1
        }
        semaphore.signal()
    }

    // Pump main runloop while MainActor task runs
    while semaphore.wait(timeout: .now() + 0.01) == .timedOut {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    exit(exitCode)
}

MainActor.assumeIsolated { Shots.runIfAsked(args) }

let pictures = MainActor.assumeIsolated { Shots.help }
print("""
clanker-probe: developer checks for Clanker (not part of the app)

  --qualify <dir>                                         Deterministic latency and safety qualification, offline
\(pictures)
    Pictures: CLANKER_SHOT_ONLY=<text> takes matching names, CLANKER_SHOT_BACKDROP=<image> puts a photo behind
  --hear <24 kHz wav> ... | --hear --rewrite <words> ...   Live: how recordings are heard through the real microphone path, or how the pill rewords speech
  --check-local <loopback URL> <model ID> [--workflow]    Test tool calls against generated screens
  --live --probe <image> <instruction>                    One live model turn against a still image
  --live --probe-window frontmost <instruction> [--log-file <path>] [--max-steps <n>]
                                                          One live task on the composer's display through the driver
  --load-wait [--case safari|textedit] [--runs <n>] [--url <base>] [--max-stale <n>] [--shots <dir>]  Stale post-action screenshots on real apps (bench/loadwait)
  --step-probe [--before] [--task <text>] [--detail high|auto|low] [--side <px>] [--effort <e>] [--cap <usd>]
                                                          Live multi-step task: real controller, scripted driver, mock browser
  --voice-probe [--runs <n>] [--modes before,after,native] Live voice latency on synthetic speech and a mock screen
  Model flags: --model <id> --reasoning <none|low|medium|high> --speed <default|fast> --preset <terra|rehearsal>
               --transcriber <appleOnDevice|gptLiveTranscribe|offlineStub> --voice <transcribe|native>
""")
exit(args.count > 1 ? 1 : 0)

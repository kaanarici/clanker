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

// --motion <name> <dir>: record a scripted moment as movies. pill and typing play through the composer,
// dark and light; wave and orb are the cursor's idle wave and its leaving and landing in the orb.
if let idx = args.firstIndex(of: "--motion"), idx + 2 < args.count {
    let name = args[idx + 1], dir = URL(fileURLWithPath: args[idx + 2], isDirectory: true)
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                if name == "labeldrag" {
                    let url = dir.appendingPathComponent("labeldrag.mov")
                    try await LabelReel.record(to: url)
                    print(url.path)
                    exit(0)
                }
                if ["wave", "orb"].contains(name) {
                    for url in try await CursorReel.record(name, to: dir) { print(url.path) }
                    exit(0)
                }
                for light in [false, true] {
                    let url = dir.appendingPathComponent("\(name)_\(light ? "light" : "dark").mov")
                    try await MotionReel.record(name, light: light, to: url)
                    print(url.path)
                }
                exit(0)
            } catch {
                fputs("Motion failed: \(error)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }
}

if let idx = args.firstIndex(where: { ["--design-shots", "--setup-shots", "--glass-shots", "--editor-shots", "--composer-shots", "--flight-reel", "--landing-shots", "--pill-check"].contains($0) }) {
    let flag = args[idx]
    let outPath = (idx + 1 < args.count) ? args[idx + 1] : FileManager.default.currentDirectoryPath + "/design_shots"
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let dir = URL(fileURLWithPath: outPath, isDirectory: true)
                let urls = switch flag {
                case "--setup-shots": try await LiveDesignShots.generateOnboardingShots(in: dir)
                case "--glass-shots": try await LiveDesignShots.generateGlass(in: dir)
                case "--editor-shots": try await LiveDesignShots.generateExpandedComposer(in: dir)
                case "--composer-shots": try await LiveDesignShots.generateComposerShots(in: dir) + LiveDesignShots.generatePillStates(in: dir)
                    + LiveDesignShots.generateVoiceOrbShots(in: dir)
                case "--flight-reel": try await FlightReel.record(in: dir)
                case "--pill-check": try await PillCheck.run(in: dir)
                case "--landing-shots": try await FlightReel.landings(in: dir)
                default: try await LiveDesignShots.generate(in: dir)
                }
                for url in urls {
                    print(url.path)
                }
                exit(0)
            } catch {
                fputs("Design shots failed: \(error)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }
}

print("""
clanker-probe: developer checks for Clanker (not part of the app)

  --qualify <dir>                                         Deterministic latency and safety qualification, offline
  --design-shots <dir>                                    Real windows of each composer state, as PNGs
  --composer-shots <dir>                                  Just the composer and pill states (CLANKER_SHOT_BACKDROP=<image> for a photo behind, CLANKER_SHOT_ONLY=<text> for matching names)
  --hear <24 kHz wav> ... | --hear --rewrite <words> ...   Live: how recordings are heard through the real microphone path, or how the pill rewords speech
  --setup-shots <dir>                                     Just onboarding, the key window and permissions, every state, light and dark
  --flight-reel <dir>                                     The Dock flight stepped at 120 Hz: open, close, reversal, Reduce Motion; typed and voice (run from the repository)
  --landing-shots <dir>                                   The last flying frame against the tile, every icon style and size, with a late Dock (run from the repository)
  --motion <pill|typing|wave|orb|labeldrag> <dir>         Scripted moments as movies: the pill, typing, the cursor's wave and orb landing, a dragged label
  --editor-shots <dir>                                    The expanded editor empty, long Markdown and @ list, light and dark
  --glass-shots <dir>                                     Frost, labels, confirm, helpers and widgets over real windows, light and dark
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

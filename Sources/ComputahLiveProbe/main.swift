import AppKit
import ComputahLiveCore
import ComputahLiveUI
import Foundation

// Developer probes and benchmarks. Not shipped in the app.
let args = CommandLine.arguments

if args.contains("--step-probe") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await StepProbe.run(args: args)) }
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

// --motion <wave|orb> <dir>: record a scripted cursor moment as movies and frame strips.
if let idx = args.firstIndex(of: "--motion"), idx + 2 < args.count {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                for url in try await MotionReel.record(args[idx + 1], to: URL(fileURLWithPath: args[idx + 2], isDirectory: true)) {
                    print(url.path)
                }
                exit(0)
            } catch {
                fputs("motion failed: \(error)\n", stderr)
                exit(1)
            }
        }
        NSApplication.shared.run()
    }
}

if let idx = args.firstIndex(where: { $0 == "--design-shots" || $0 == "--glass-shots" }) {
    let glass = args[idx] == "--glass-shots"
    let outPath = (idx + 1 < args.count) ? args[idx + 1] : FileManager.default.currentDirectoryPath + "/design_shots"
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let dir = URL(fileURLWithPath: outPath, isDirectory: true)
                for url in try await (glass ? LiveDesignShots.generateGlass(in: dir) : LiveDesignShots.generate(in: dir)) {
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
computah-live-probe: developer checks for Computah Live (not part of the app)

  --qualify <dir>                                         Deterministic latency and safety qualification, offline
  --design-shots <dir>                                    Real windows of each composer state, as PNGs
  --motion <wave|orb> <dir>                               Cursor wave and orb leave/land as movies and frame strips
  --glass-shots <dir>                                     Frost, labels, confirm, helpers and widgets over real windows, light and dark
  --live --probe <image> <instruction>                    One live model turn against a still image
  --live --probe-window frontmost <instruction> [--log-file <path>] [--max-steps <n>]
                                                          One live task on the composer's display through the driver
  --step-probe [--before] [--task <text>] [--detail high|auto|low] [--side <px>] [--effort <e>] [--cap <usd>]
                                                          Live multi-step task: real controller, scripted driver, mock browser
  --voice-probe [--runs <n>] [--modes before,after,native] Live voice latency on synthetic speech and a mock screen
  Model flags: --model <id> --reasoning <none|low|medium|high> --speed <default|fast> --preset <terra|rehearsal>
               --transcriber <appleOnDevice|gptLiveTranscribe|offlineStub> --voice <transcribe|native>
""")
exit(args.count > 1 ? 1 : 0)

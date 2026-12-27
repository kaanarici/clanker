import AppKit
import ClankerCore
import ClankerUI
import Foundation

// Developer probes and benchmarks. Not shipped in the app.
let args = CommandLine.arguments
// A probe may read the saved key, but never writes to the person's settings, notes or spending.
UserFiles.useScratch()

private func runProhibited(_ work: @escaping @MainActor () async -> Int32) -> Never {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in exit(await work()) }
        NSApplication.shared.run()
    }
    exit(0)
}

if args.contains("--check-local") { runProhibited { await LocalModelCheck.run(args) } }
if args.contains("--step-probe") { runProhibited { await StepProbe.run(args: args) } }
if args.contains("--page-probe") { runProhibited { await PageProbe.run(args: args) } }
if args.contains("--hear") { runProhibited { await HearProbe.run(args: args) } }
if args.contains("--voice-probe") { runProhibited { await VoiceProbe.run(args: args) } }

if let idx = args.firstIndex(of: "--probe-window"), idx + 2 < args.count {
    guard args[idx + 1] == "frontmost" else {
        print("Usage: --live --probe-window frontmost <instruction>")
        exit(1)
    }
    let prefs = AppLaunch.parsePreferences(args, hasKey: AppLaunch.resolveAPIKey(args) != nil, devFlags: true)
    let instruction = args[idx + 2]
    let logPath = probeArg("--log-file", in: args)
    runProhibited { await runScreenProbe(instruction: instruction, prefs: prefs, logFilePath: logPath) }
}

MainActor.assumeIsolated { Shots.runIfAsked(args) }

let pictures = MainActor.assumeIsolated { Shots.help }
print("""
clanker-probe: developer checks for Clanker (not part of the app)

\(pictures)
    Pictures: CLANKER_SHOT_ONLY=<text> takes matching names, CLANKER_SHOT_BACKDROP=<image> puts a photo behind
  --hear <24 kHz wav> ... | --hear --rewrite <words> ...   Live: how recordings are heard through the real microphone path, or how the pill rewords speech
  --check-local <loopback URL> <model ID> [--workflow]    Test tool calls against generated screens
  --page-probe <page.html> --task <words> [--done <js>] [--instructions <file>]
                                                          Live task against a hidden WKWebView page
  --live --probe-window frontmost <instruction> [--log-file <path>] [--max-steps <n>]
                                                          One live task on the composer's display through the driver
  --step-probe [--task <text>] [--detail high|auto|low] [--side <px>] [--effort <e>] [--cap <usd>]
                                                          Live multi-step task: real controller, scripted driver, mock browser
  --voice-probe [--runs <n>] [--modes before,after,native] [--transcribe-only]
                                                          Live voice latency on synthetic speech and a mock screen
  --probe-window model flags: --model <id> --reasoning <none|low|medium|high> --speed <default|fast> --preset <terra|rehearsal>
                              --transcriber <appleOnDevice|gptLiveTranscribe|offlineStub> --voice <transcribe|native>
""")
exit(args.count > 1 ? 1 : 0)

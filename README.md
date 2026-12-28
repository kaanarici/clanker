<div align="center">

<img src="docs/images/icon.png" width="112" alt="Clanker icon">

# Clanker

A native macOS screen companion you can talk to. Ask a question and it points things out right on your screen, or ask it to do something and it clicks and types, in the background wherever the app allows it, so you can keep using your mouse. Some steps bring a window forward for a moment.

[![CI](https://github.com/kaanarici/clanker/actions/workflows/ci.yml/badge.svg)](https://github.com/kaanarici/clanker/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black.svg)

<br>

<img src="docs/images/hero.png" width="800" alt="Clanker circling the Export button in Keynote, labeling it, and floating above the Dock">

</div>

## About

**Have an older copy?** Choose **Clanker → Check for Updates…** (also in the composer's menu). The 0.1.0 download predates updates: [download the latest release](https://github.com/kaanarici/clanker/releases/latest) once, and later versions install from the app.

Clanker is an open-source macOS screen companion built on standard public model APIs and a native background input driver:

- **Voice:** `gpt-live-transcribe` streams speech to text over WebSockets (with an optional `gpt-realtime-2.1` native audio mode), or **Apple On-Device** transcription runs locally on your Mac with any model provider and no OpenAI key.
- **Vision and planning:** defaults to OpenAI `gpt-6.1-terra` with a single OpenAI API key, and also supports **Anthropic Claude**, **Google Gemini**, **OpenRouter**, and **local OpenAI-compatible servers** (Ollama, LM Studio, vLLM) in onboarding and Settings.
- **Execution:** [`computah`](https://github.com/kaanarici/computah), a Rust computer-use driver, carries out clicks, typing, scrolling, and keystrokes.

## Models and providers

Clanker works out of the box with a single OpenAI API key, and lets you switch providers anytime in **Settings → Change…** or **Model & API Key…**:

| Provider | Transport & streaming | Mid-turn follow-ups | Voice default | Key required |
|---|---|---|---|---|
| **OpenAI (default)** (`gpt-6.1-terra`) | Persistent Responses WebSocket with screen preloading | Native `response.steer` mid-turn | `gpt-live-transcribe` (or On-Device / `gpt-realtime-2.1`) | OpenAI API key |
| **Anthropic** (`claude-sonnet-5-5`, `claude-haiku-5-5`, `claude-opus-5-5`) | Streaming Messages API over HTTPS | Replans during streaming, queues after a complete tool call | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | Anthropic API key |
| **Google Gemini** (`gemini-3.8-flash`, `gemini-4-carbon`, `gemini-4-neon`) | Streaming Gemini API over HTTPS | Replans during streaming, queues after a complete tool call | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | Gemini API key |
| **OpenRouter** (`anthropic/claude-sonnet-5.5`, `google/gemini-3.8-flash`, …) | Streaming Chat Completions over HTTPS | Replans during streaming, queues after a complete tool call | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | OpenRouter API key |
| **Local / Compatible** (Ollama, LM Studio, vLLM) | Streaming Chat Completions over HTTP/HTTPS (bypasses proxy on loopback) | Replans during streaming, queues after a complete tool call | Apple On-Device | None on localhost (optional) |

For a local server, start the server and load a model that supports both images and tool calls. Choose **Local**, enter the server URL and click **Find**. Pick a model from the list, then click **Use**. Discovery checks the model list only. Developers can [test the actual model on generated screens](BENCHMARKS.md#can-a-local-model-see-and-act). Try a simple request in Guide only before allowing clicks.

All providers share the same visual overlay (live-streamed ink, frost spotlights, pressed-well confirmations, and native Liquid Glass widgets) and the same `computah` safety boundaries.

## Controls and guardrails

Clanker uses the bundled [`computah`](https://github.com/kaanarici/computah) driver to interact with apps through macOS Accessibility. Ordinary actions use background control. By default, **Take focus for actions** allows the main task to bring a window forward for a focus click or system shortcut. A desktop switch can move the pointer to the selected display. With that switch off, clicks and keystrokes stay in the background and system shortcuts are blocked. Launching apps and running helpers can still change focus.

Built-in controls and guardrails:

- **Hard-blocked targets:** password managers, password fields, login screens, and system security prompts are refused by the driver no matter what the model asks for. When macOS asks for a permission, only you can answer.
- **Confirmation on risky clicks and shortcuts:** destructive or external clicks (send, delete, purchase, publish), recognized from the button's own name as well as by the model, and shortcuts that quit an app (`⌘Q`), close a window or tab (`⌘W`), delete/empty Trash (`⌘⌫`, `⇧⌘⌫`), or send mail (`⇧⌘D`) pause for approval before running. So do Return in a chat, reply or comment box, where it would send, Return or Space on such a button, Delete in a list, menu commands that send, quit, close or delete, and Replace when a file already has that name. Button and field names are recognized in English, Turkish, Spanish, Portuguese, French, German, Italian, Chinese, Japanese and Korean. Click, press Tab, or answer in your own words ("yeah, go ahead"). Wording that isn't obvious is read by a small OpenAI model that sees only the card and what you said. The agent can never approve its own step.
- **Interrupt a running task.** When the transcriber recognizes “No, the other one” or “actually…” as you speak, Clanker holds the next action for up to three seconds while waiting for the correction. If no correction arrives, work can continue. Press Esc to stop immediately. "And make it bold" joins the task without pausing it. "Wait" pauses until you say "go on". You can also say “Clanker, please stop” while paused. A delayed transcript from an earlier command cannot override a newer spoken request. If streaming recognition fails after a partial “yes”, the approval stays open for a fresh answer until it times out. Cue words are English for now, and these controls need transcribed voice: with the native audio mode, use the keyboard for approvals and Stop.
- **Wake by name.** With the default wake phrase enabled, start with “Computer” or “Hey computer”. Talking about “my computer” won’t wake Clanker.
- **Quick navigation.** When idle, say or type “scroll down”, “scroll up a bit”, “scroll down 5”, “next tab” or “previous tab”. Scroll targets the middle of the chosen display. Tab commands use Control-Tab and Control-Shift-Tab. These exact commands skip the planner and still pass the normal input checks. Longer requests go to your model. Voice transcription still uses your chosen service.
- **Guide-only mode:** flip **Guide only** in Settings or the composer menu to draw, circle, spotlight, label, and show widgets without opening apps, clicking, scrolling or typing. Turning it on stops pending actions. The setting stays on across launches. The `--read-only` flag applies to one launch.
- **Per-app notes:** add short preferences per app in **Settings → App notes** (for example, a sign-off for Mail). Notes are sent only when that app is visible or targeted and never weaken confirmations.
- **Several steps at once:** with OpenAI, Clanker writes a short script when it can plan ahead, and each line runs as it is written: clicks, typing, menu commands by name, placing windows, drawing a curve. Before each later click it checks that the target still looks the same, and stops to look again if it doesn't.
- **Stale-context checks:** if a window moves or changes after the last screenshot, the action is rejected instead of clicking the wrong spot.
- **You always win:** press `Esc` to stop at once, from any app. Clicking or typing in the app it is working in pauses it, and so does moving the mouse while it holds control. It carries on after you have been still for a second; elsewhere you can keep working.

## Getting started

**[Download the latest Clanker for Apple silicon](https://github.com/kaanarici/clanker/releases/latest)** · macOS 26 or later

Unzip the download and move the app to Applications. The driver is included. Releases are not notarized by Apple, so macOS may block the first launch: open **System Settings → Privacy & Security** and choose **Open Anyway**. Each release lists the SHA-256 of its zip.

### Updating

Clanker checks for a new release once a day and asks before installing. Choose **Check for Updates…** to check now. It downloads the new version, checks it against the release's SHA-256, moves the old copy to the Trash and relaunches. Your key and settings stay.

Built from source? Run `scripts/update.sh`. It pulls the latest code, rebuilds and relaunches.

### Build from source

You need **macOS 26+** on **Apple silicon**, **Xcode 26** or newer, **Rust 1.89+**, **Python 3** (included with Xcode Command Line Tools), and **zsh** (the default macOS shell). The first build downloads Rust crates from crates.io and takes around a minute. Building and running tests need no API key.

```bash
git clone https://github.com/kaanarici/clanker.git
cd clanker
scripts/bundle.sh
open build/Clanker.app
```

`scripts/bundle.sh` signs the app with your first local **Apple Development** certificate if one is installed, or falls back to ad-hoc signing (`-`). Set `CODESIGN_IDENTITY="Apple Development: …"` to choose a specific certificate so macOS permissions and Keychain items survive rebuilds; with ad-hoc signing, macOS may require toggling Accessibility off and back on after rebuilding.

On first launch choose a model and grant **Screen Recording** to see your display and **Accessibility** to interact with apps. For voice, grant **Microphone** and, for on-device transcription, **Speech Recognition**. To type without microphone access, choose **Later**, reopen Clanker after granting Screen Recording, and skip voice setup.

No API key handy? Choose **Later** at the key step or launch with `--practice`. Practice uses a scripted model, and automatic update checks stay off.

[How accurate and fast it is, and where it falls short](BENCHMARKS.md). The same page has offline benchmarks that replay action reviews and test voice endpointing without an account.

## Privacy and cost

While a session is active, Clanker sends your chosen model provider a screenshot of the target display, a list of open windows and displays, any matching per-app notes you configured, and your spoken or typed request (plus microphone audio when OpenAI voice transcription is selected; Apple On-Device voice stays on your Mac). For loopback endpoints, the app uses on-device voice and sends frames to your local server. Check whether that server forwards requests to a cloud provider. The app has no analytics or telemetry.

In **Settings → Share**, choose one app or exclude apps from a display. **Now** shows what this session captures. Quit and reopen to apply a new selection. Either restriction locks Guide only on and omits the desktop map and app notes. The app needs a matching window on the chosen display. If none is available, capture stops. Exclusions cover the selected bundle ID and IDs beginning with that ID plus a dot, including helpers. An exclusion wins over a conflicting selection.

**Covered content can appear.** A shared app can expose windows behind other windows. Removing an excluded app from the image can reveal what was behind it. Typed requests and voice settings still apply.

For a single launch, quit the app and run `open -a Clanker --args --share-app com.apple.Safari` (or `open build/Clanker.app --args …` if you built from source and also have a copy in Applications). Add `--exclude-app com.apple.Notes` to exclude an app. You can repeat that flag. Normal launches use your saved selection again.

With **On this Mac** voice, choose a recognition language in Settings. Some languages need a Dictation download. On one Mac running macOS 27, Apple reported recognition was available but returned no words. If you see “Didn’t catch that” repeatedly, type instead or choose GPT transcription with an OpenAI key. **Speak replies** is optional and uses macOS speech. While it speaks, microphone input is silenced to prevent echo. Type a new request or press Stop to interrupt.

The app saves provider keys in private files only your user can read, in `~/Library/Application Support/ComputahLive`, so rebuilding the app never triggers Keychain prompts. Environment variables apply to the current process. Local logs at `~/Library/Logs/ComputahLive/live.log` record timings and status codes only, never prompts, screenshots, or keys.

You pay your model provider directly through your own API key (or `$0` with a local model). Short 1 to 2 step tasks typically cost $0.01 to $0.03 on OpenAI's default model, and the app stops new requests when its usage estimate reaches your limit ($30 by default). Live transcription costs $0.017 a minute while you talk; after ten quiet seconds nothing is sent until you speak. Both that and the small model behind pill labels and approval answers count toward the limit. In-flight requests, missing usage data and custom pricing can put the final bill above that estimate.

## Troubleshooting

- **Can't see the screen:** allow Screen Recording in System Settings, then relaunch the app.
- **Can't click or type:** enable Accessibility in System Settings. After a fresh local rebuild, macOS sometimes keeps a stale permission entry, so toggling Accessibility off and back on usually fixes it.
- **API key rejected:** open **Settings → Change…**, select the provider that issued the key, and check its billing and model access.
- **Model not found:** check the model ID and server address. For a local server, clear the model ID and click **Find** to refresh the list.
- **Model answers but never acts:** check whether Guide only is active and whether your model supports both vision and tool calls. Server discovery alone can’t verify those capabilities.
- **Cargo SSL error during build:** behind a TLS-inspecting proxy, pass your CA bundle via `CARGO_HTTP_CAINFO=/path/to/ca.pem scripts/bundle.sh`.

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md) for development notes and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.

Released under the [MIT License](LICENSE).

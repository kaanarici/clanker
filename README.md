<div align="center">

<img src="docs/images/icon.png" width="112" alt="Computah Live icon">

# Computah Live

A native macOS screen companion you can talk to. Ask a question and it points things out right on your screen, or ask it to do something and it clicks and types in the background without taking over your mouse.

[![CI](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml/badge.svg)](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black.svg)

<br>

<img src="docs/images/hero.png" width="800" alt="Computah Live circling the Export button in Keynote, labeling it, and floating above the Dock">

</div>

## About

Computah Live is an open-source macOS screen companion built on standard public model APIs and a native background input driver:

- **Voice:** `gpt-live-transcribe` streams speech to text over WebSockets (with an optional `gpt-realtime-2.1` native audio mode), or **Apple On-Device** transcription runs locally on your Mac with any model provider and no OpenAI key.
- **Vision and planning:** defaults to OpenAI `gpt-6.1-terra` with a single OpenAI API key, and also supports **Anthropic Claude**, **Google Gemini**, **OpenRouter**, and **local OpenAI-compatible servers** (Ollama, LM Studio, vLLM) in onboarding and Settings.
- **Execution:** [`computah`](https://github.com/kaanarici/computah), a Rust computer-use driver, carries out clicks, typing, scrolling, and keystrokes.

End-to-end latency from finishing a sentence to the first on-screen action is around two seconds with OpenAI's default setup, most of which is waiting on the API.

## Models and providers

Computah Live works out of the box with a single OpenAI API key, and lets you switch providers anytime in **Settings → Change…** or **Model & API Key…**:

| Provider | Transport & streaming | Mid-turn follow-ups | Voice default | Key required |
|---|---|---|---|---|
| **OpenAI (default)** (`gpt-6.1-terra`) | Persistent Responses WebSocket with screen preloading | Native `response.steer` mid-turn | `gpt-live-transcribe` (or On-Device / `gpt-realtime-2.1`) | OpenAI API key |
| **Anthropic** (`claude-sonnet-5-5`, `claude-haiku-5-5`, `claude-opus-5-5`) | Streaming Messages API over HTTPS | Cancels in-flight stream and replans with latest screen | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | Anthropic API key |
| **Google Gemini** (`gemini-3.8-flash`, `gemini-4-carbon`, `gemini-4-neon`) | Streaming Gemini API over HTTPS | Cancels in-flight stream and replans with latest screen | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | Gemini API key |
| **OpenRouter** (`anthropic/claude-sonnet-5.5`, `google/gemini-3.8-flash`, …) | Streaming Chat Completions over HTTPS | Cancels in-flight stream and replans with latest screen | Apple On-Device (or `gpt-live-transcribe` with an OpenAI key) | OpenRouter API key |
| **Local / Compatible** (Ollama, LM Studio, vLLM) | Streaming Chat Completions over HTTP/HTTPS (bypasses proxy on loopback) | Cancels in-flight stream and replans with latest screen | Apple On-Device | None on localhost (optional) |

For a local server, start the server and load a model that supports both images and tool calls. Choose **Local**, enter the server URL and click **Find**. Pick a model from the list, then click **Use**. Discovery checks the model list only. Try a simple request in Guide only before allowing clicks. To disconnect, choose **Switch to offline practice** in Settings.

All providers share the same visual overlay (live-streamed ink, frost spotlights, pressed-well confirmations, and native Liquid Glass widgets) and the same `computah` safety boundaries.

## Controls and guardrails

Instead of hijacking your cursor and warping it across the screen, Computah Live delegates actions to [`computah`](https://github.com/kaanarici/computah) (bundled in `driver/`). `computah` talks to macOS apps directly through Accessibility, so your real mouse stays yours while it works in the background. It only briefly takes focus for system surfaces like Spotlight.

Built-in controls and guardrails:

- **Hard-blocked targets:** password managers, password fields, login screens, and system security prompts are refused by the driver no matter what the model asks for.
- **Confirmation on risky clicks and shortcuts:** destructive or external clicks (send, delete, purchase, publish) and shortcuts that quit an app (`⌘Q`), close a window or tab (`⌘W`), delete/empty Trash (`⌘⌫`, `⇧⌘⌫`), or send mail (`⇧⌘D`) pause for approval before running.
- **Guide-only mode:** flip **Guide only** in Settings or the composer menu to draw, circle, spotlight, label, and show widgets without opening apps, clicking, scrolling or typing. Turning it on stops pending actions. The setting stays on across launches. The `--read-only` flag applies to one launch.
- **Per-app notes:** add short preferences per app in **Settings → App notes** (for example, a sign-off for Mail). Notes are sent only when that app is visible or targeted and never weaken confirmations.
- **Stale-context checks:** if a window moves or changes after the last screenshot, the action is rejected instead of clicking the wrong spot.
- **Instant override:** touch your mouse or keyboard to pause, or press `Esc` to stop immediately.

## Getting started

**[Download Computah Live for Apple silicon](https://github.com/kaanarici/computah-live/releases/download/v0.1.0/ComputahLive-0.1.0-macOS-arm64.zip)** · macOS 26 or later

Unzip the download and move ComputahLive.app to Applications. The driver is included. This first release is ad-hoc signed and hasn’t been notarized by Apple, so macOS may block it on first launch. Read the [installation notes and checksum instructions](https://github.com/kaanarici/computah-live/releases/tag/v0.1.0) before opening it.

Live mode defaults to your OpenAI API key, and also works with Anthropic, Gemini, OpenRouter, or a local model server. You can try practice mode offline without a key.

### Build from source

You need **macOS 26+**, **Xcode 26** or newer, and **Rust**. Building, testing and offline practice need no API key.

```bash
git clone https://github.com/kaanarici/computah-live.git
cd computah-live
scripts/bundle.sh
open build/ComputahLive.app
```

On first launch choose a model and grant **Screen Recording** to see your display and **Accessibility** to interact with apps. For voice, grant **Microphone** and, for on-device transcription, **Speech Recognition**. You can type without either voice permission.

No API key handy? Skip the key step to run in **practice mode**, which plays a scripted local demo and makes zero network requests.

[Run the offline benchmarks](BENCHMARKS.md) to replay action reviews and check interruptions, display mapping, audio and rendering without an account.

## Privacy and cost

While a session is active, Computah Live sends your chosen model provider a screenshot of the target display, a list of open windows and displays, any matching per-app notes you configured, and your spoken or typed request (plus microphone audio when OpenAI voice transcription is selected; Apple On-Device voice stays on your Mac). For loopback endpoints, the app uses on-device voice and sends frames to your local server. Check whether that server forwards requests to a cloud provider. The app has no analytics or telemetry.

For app-only guidance, quit Computah Live first. In Terminal, start a new session with `open -a ComputahLive --args --share-app com.apple.Safari` (replace the bundle identifier to choose another app). The app must have a window on the chosen display. This launch locks Guide only on, shares windows belonging to that bundle on the target display and omits the desktop map and app notes. **All matching windows can appear, including covered content.** If no matching window is available, capture stops. Relaunch normally to restore full-display sharing. This choice does not change microphone or provider settings.

The app saves provider keys in your macOS login Keychain. When you use a provider from an older installation, the app moves its key to Keychain and verifies it before removing the old file. If the move fails, unlock your login Keychain and try again. Environment variables apply to the current process. Local logs at `~/Library/Logs/ComputahLive/live.log` record timings and status codes only, never prompts, screenshots, or keys.

You pay your model provider directly through your own API key (or `$0` with a local model). Short 1 to 2 step tasks typically cost $0.01 to $0.03 on OpenAI's default model, and the app stops new requests when its usage estimate reaches your limit ($30 by default). In-flight requests, missing usage data and custom pricing can put the final bill above that estimate.

## Troubleshooting

- **Can't see the screen:** allow Screen Recording in System Settings, then relaunch the app.
- **Can't click or type:** enable Accessibility in System Settings. After a fresh local rebuild, macOS sometimes keeps a stale permission entry, so toggling Accessibility off and back on usually fixes it.
- **API key rejected:** open **Settings → Change…**, select the provider that issued the key, and check its billing and model access.
- **Model not found:** check the model ID and server address. For a local server, clear the model ID and click **Find** to refresh the list.
- **Model answers but never acts:** check whether Guide only is active and whether your model supports both vision and tool calls. Server discovery alone can’t verify those capabilities.

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md) for development notes and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.

Released under the [MIT License](LICENSE).

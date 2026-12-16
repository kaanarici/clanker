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

Computah Live is an open-source attempt at recreating the idea behind OpenAI's Skydive using only the public OpenAI API.

This isn't a reverse engineering of Skydive, and it doesn't use any of its code, assets, or model. Skydive runs on its own dedicated model built on GPT-6.1 Terra and is noticeably faster. Computah Live approximates that loop with off-the-shelf APIs and a native macOS driver:

- **Voice:** `gpt-live-transcribe` streams speech to text over WebSockets (with an optional `gpt-realtime-2.1` native audio mode).
- **Vision and planning:** `gpt-6.1-terra` receives screenshots of the active display along with a map of your displays and windows, then decides whether to annotate the screen or take action.
- **Execution:** [`computah`](https://github.com/kaanarici/computah), a Rust computer-use driver, carries out clicks, typing, scrolling, and keystrokes.

End-to-end latency from finishing a sentence to the first on-screen action is around two seconds, most of which is waiting on the API.

## Powered by `computah`

Instead of hijacking your cursor and warping it across the screen, Computah Live delegates actions to [`computah`](https://github.com/kaanarici/computah) (bundled in `driver/`). `computah` talks to macOS apps directly through Accessibility, so your real mouse stays yours while it works in the background. It only briefly takes focus for system surfaces like Spotlight.

`computah` also enforces a few guardrails on its own:

- **Hard-blocked targets:** password managers, password fields, login screens, and system security prompts are refused by the driver no matter what the model asks for.
- **Stale-context checks:** if a window moves or changes after the last screenshot, the action is rejected instead of clicking the wrong spot.
- **Instant override:** touch your mouse or keyboard to pause, or press `Esc` to stop immediately.

## Getting started

**[Download Computah Live for Apple silicon](https://github.com/kaanarici/computah-live/releases/download/v0.1.0/ComputahLive-0.1.0-macOS-arm64.zip)** · macOS 26 or later

Unzip the download and move ComputahLive.app to Applications. The driver is included. This first release is ad-hoc signed and hasn’t been notarized by Apple, so macOS may block it on first launch. Read the [installation notes and checksum instructions](https://github.com/kaanarici/computah-live/releases/tag/v0.1.0) before opening it.

Live mode uses your OpenAI API key. You can try practice mode offline without a key.

### Build from source

Requires **macOS 26+**, **Xcode 26**, **Rust**, and an **OpenAI API key**.

```bash
git clone https://github.com/kaanarici/computah-live.git
cd computah-live
scripts/bundle.sh
open build/ComputahLive.app
```

On first launch, Computah Live walks you through adding your API key and granting three macOS permissions: **Screen Recording** (to see your display), **Accessibility** (to interact with apps), and **Microphone** (for voice).

No API key handy? Skip the key step to run in **practice mode**, which plays a scripted local demo and makes zero network requests.

## Privacy and cost

While a session is active, Computah Live sends OpenAI a screenshot of the target display, a list of open windows and displays, and your spoken or typed request (plus microphone audio when voice is enabled). Nothing else leaves your Mac, and there is no analytics or telemetry.

Local logs at `~/Library/Logs/ComputahLive/live.log` record timings and status codes only, never prompts or screenshots.

You pay OpenAI directly through your own API key. Short 1 to 2 step tasks typically cost $0.01 to $0.03, and a built-in spend cap ($30 by default, configurable in Settings) stops requests once reached.

## Troubleshooting

- **Can't see the screen:** allow Screen Recording in System Settings, then relaunch the app.
- **Can't click or type:** enable Accessibility in System Settings. After a fresh local rebuild, macOS sometimes keeps a stale permission entry, so toggling Accessibility off and back on usually fixes it.
- **API key rejected:** verify the key has active billing in your OpenAI dashboard and re-enter it in Settings.

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md) for development notes and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.

Released under the [MIT License](LICENSE).

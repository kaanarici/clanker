<div align="center">

<img src="docs/images/icon.png" width="128" alt="Computah Live icon">

# Computah Live

**Talk to your Mac. It sees your screen, points, draws, and clicks and types for you while you watch.**

[![CI](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml/badge.svg)](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black.svg)
![Status: early](https://img.shields.io/badge/Status-early-yellow.svg)

<img src="docs/images/hero.png" width="760" alt="The agent circles a spot, writes a label and draws an arrow on the screen">

</div>

## What this is

Computah Live is an open-source attempt to recreate **Skydive**, OpenAI's screen companion in the ChatGPT app, using only the public OpenAI API.

It is **not** reverse-engineered. It uses none of Skydive's code, assets or model. Skydive runs on its own model, built on GPT-6.1 Terra for this one job, and it is much faster than anything you can call through the API today. Computah Live gets as close as it can with parts anyone can use:

- **Ears:** GPT-Live-Transcribe turns your voice into text as you speak. An optional native mode streams your audio straight to `gpt-realtime-2.1` instead.
- **Brain:** GPT-6.1 Terra, over one persistent Responses API WebSocket, on the Fast tier. Each step it gets a screenshot plus a short map of your displays and windows, and answers with tool calls.
- **Hands:** [computah](https://github.com/kaanarici/computah), a native computer-use driver. It clicks and types into the right window through macOS Accessibility, usually in the background, without taking over your mouse.

So it is screenshots in, actions out, with a real driver doing the acting instead of synthetic mouse moves.

## How it works

```mermaid
flowchart LR
    you(("You")) -- voice or text --> ears["GPT-Live-Transcribe<br/>speech to text"]
    ears --> brain["GPT-6.1 Terra<br/>Responses API, Fast tier"]
    screen["Screenshot + desk map<br/>displays, windows, focus"] --> brain
    brain -- "tool calls: click, type, key,<br/>scroll, drag, open, look" --> hands["computah driver<br/>Accessibility, background input"]
    brain -- "ink, labels, confirm" --> overlay["Overlay<br/>cursor, drawings, labels"]
    hands --> apps["Your apps"]
    apps --> screen
```

1. You speak or type. The screenshot is sent while you are still talking, so the model already has it when your words arrive.
2. Terra replies with tool calls. Clicks, typing and keys go to computah; drawings and labels go to the overlay.
3. After each action the app takes a fresh screenshot and sends the result back, until the task is done or you stop it.

In our logs, the time from the end of your sentence to the first action is about two seconds. Most of that is the model.

## Built on computah

The hands are [computah](https://github.com/kaanarici/computah), a small Rust driver for native desktop apps. Computah Live ships a copy of it in [`driver/`](driver/) and runs it as a helper process.

- **Background-first:** it acts on a specific window through Accessibility, so your mouse and keyboard stay yours. It briefly takes the foreground only for system shortcuts like `cmd+space`.
- **Checks before acting:** every action targets a fresh snapshot. If the window moved or the element is gone, the action is refused instead of landing somewhere else.
- **Safety floor:** password managers, login and lock screens, system permission prompts and password fields are refused by the driver itself, whatever the model asks for.
- **Every monitor and desktop:** it works across several displays, including rotated ones and displays with negative coordinates. Reaching a window you swiped away to another desktop is in early testing.

## A look around

| | |
| --- | --- |
| <img src="docs/images/composer-thinking.png" alt="The composer while thinking"><br/>**Composer.** Type or talk. While it works, it folds into an orb with a short status line. | <img src="docs/images/composer-listening.png" alt="The composer while listening"><br/>**Listening.** Voice is on; it starts as soon as you stop speaking. |
| <img src="docs/images/orb.png" alt="The frosted glass orb at several sizes"><br/>**The orb.** Frosted glass that reacts gently to your voice. | <img src="docs/images/cursor-hop.png" alt="The agent cursor fading from one display to another"><br/>**Its own cursor.** It flies on one screen and fades across to another. Your real pointer never moves. |

**Labels and drawings.** It can circle, underline, highlight, draw arrows and panels, and write labels in three styles. It can also change a label in place: recolour it, resize it or rewrite it.

<img src="docs/images/drawing-kit.png" alt="Highlights, shapes, labels in several sizes and fonts, and a panel">

<img src="docs/images/label-styles.png" alt="Light, dark and plain label styles on light and dark backgrounds">

<img src="docs/images/label-restyle.png" alt="A label recoloured in place, then made bigger in place">

**It asks first.** Before it sends, posts, deletes or buys anything, a confirm pill appears next to the button. Press Tab, click or say "yes".

<img src="docs/images/confirm.png" alt="The Tab to confirm pill in its states">

| | |
| --- | --- |
| <img src="docs/images/issues.png" alt="Banners for offline, reconnecting, key, limit and permission problems"><br/>**Problems in plain words.** Offline, a slow connection, a rejected key, your spending limit, or a permission switched off. Each has one button that fixes it. | <img src="docs/images/onboarding-permissions.png" alt="The permissions step of onboarding"><br/>**Setup in a minute.** Each permission ticks the moment you grant it.<br/><br/><img src="docs/images/dock-states.png" alt="The Dock icon in each state and icon style"><br/>**Dock icon.** It shows when the orb is out or a task is running, in every icon style. |

## What you need

- A Mac with Apple silicon running macOS 26 or later.
- Xcode 26 (Swift 6.2) and Rust, to build it from source.
- An OpenAI API key. Computah Live sends your screen to OpenAI's GPT-6.1 Terra model, so each step costs money (see Costs).

## Build from source

```bash
git clone https://github.com/kaanarici/computah-live.git
cd computah-live
scripts/bundle.sh          # builds the app and its driver, then signs both
open build/ComputahLive.app
```

`bundle.sh` signs with your Apple Development identity if you have one, so macOS remembers the app's permissions between builds. Without one it signs ad hoc, and you may need to grant permissions again after each build.

## First launch

1. Paste your OpenAI API key when asked. It is saved in `~/Library/Application Support/ComputahLive/openai-api-key`, a file only your user can read.
2. Grant the permissions it asks for. Each has an Allow button that opens the right page in System Settings.

| Permission | Why |
| --- | --- |
| Screen Recording | To see your screen |
| Accessibility | To click and type for you |
| Microphone | To hear you, if you use voice |
| Speech Recognition | To turn your voice into text, if you use voice on this Mac only |

Without a key, the app opens in practice mode: a scripted model works on a practice window, and nothing is sent anywhere.

## Using it

- Type a task in the composer and press Return, or turn on voice and say it.
- While it works, the composer shrinks to an orb with a status line and a Stop button.
- Add to the task at any time ("also make it red"). It carries on with the change.
- Move the mouse or type in the app it is working in, and it pauses, then continues a moment after you stop.
- Esc or the Stop button stops it.

## Privacy

Computah Live sends data only to OpenAI, and only while you use it:

- **When you give it a task:** a screenshot of the display it is working on, a short text description of your displays and windows (window titles, app names, which app is in front), your typed words, and the result of each action it takes. The screenshots never include its own windows or drawings.
- **When voice is on:** your microphone audio, for transcription. In native voice mode, the audio from when you start speaking until you stop goes to the model directly.
- **When you add a key:** the key, once, to check that it works.

Model requests ask OpenAI not to store the conversation; OpenAI's API data policies still apply. Nothing else leaves your Mac: no analytics, no crash reports.

On your Mac it keeps:

- the key, readable only by you;
- the running cost total, in `~/Library/Application Support/ComputahLive/spend.json`;
- a log in `~/Library/Logs/ComputahLive/live.log`, holding timings and result codes only, never what you typed or said and never screenshots. It is capped at 5 MB, with one older copy kept.

## Safety limits

- **Apps it won't touch:** password managers, the Keychain and passwords apps, login and lock screens, and system security and permission prompts. It refuses to act in them.
- **Secure fields:** it does not type into password fields or while macOS has secure input on.
- **Asks first:** before sending, posting, deleting, buying, publishing or transferring anything, it shows a confirmation. Click it, press Tab or say "yes" to approve. If you don't answer, it doesn't go ahead.
- **You come first:** your mouse and keyboard always win. Esc or Stop ends the task.
- **Read-only mode:** start it with `--read-only` and it only points and draws, never clicks or types.
- **Spending limit:** it stops sending at a limit you set ($30 by default) and continues when you raise it.

## Costs

You pay OpenAI for what Computah Live sends. Each step sends a screenshot and gets a short reply back. In our tests a simple task of one or two steps cost one to three cents. Longer tasks cost more, and native voice mode costs more than typing. The app adds up the cost of every reply and stops at your spending limit.

## Troubleshooting

- **It can't see the screen, or screenshots are black:** turn on Screen Recording for Computah Live in System Settings → Privacy & Security, then quit and reopen it.
- **It can't click or type:** turn on Accessibility for Computah Live in the same place. If it is already on, turn it off and on again: rebuilding with a different signature makes macOS forget it.
- **"Your OpenAI key was rejected":** check the key on your OpenAI account page, then add it again.
- **"You're offline":** the task pauses and picks up when your connection is back. If it can't reconnect, press Retry.
- **"Spending limit reached":** raise the limit in Settings. The task continues.
- **Two copies open:** a second launch brings the first one forward and quits, so only one runs at a time.
- **Something else:** the log at `~/Library/Logs/ComputahLive/live.log` shows each step's timing and result code.

## License

MIT. See the [LICENSE](LICENSE) file.

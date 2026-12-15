<div align="center">

<img src="docs/images/icon.png" width="112" alt="">

# Computah Live

Talk to your Mac. It looks at your screen, points things out, and clicks and types for you.

[![CI](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml/badge.svg)](https://github.com/kaanarici/computah-live/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black.svg)

<img src="docs/images/hero.gif" width="760" alt="Computah Live circling an Export button and labelling it">

</div>

## Why this exists

OpenAI built Skydive, a screen companion inside the ChatGPT app. You talk, and it sees your screen and works alongside you. Computah Live is an open-source attempt at the same idea, built only on the public OpenAI API.

It isn't reverse-engineered and doesn't use Skydive's code or model. Skydive runs on its own model, built on GPT-6.1 Terra for this job, and it's a lot faster than anything you can call through the API today. This is the closest we could get with parts anyone can use:

- GPT-Live-Transcribe hears you.
- GPT-6.1 Terra looks at a screenshot of your screen and decides what to do.
- [computah](https://github.com/kaanarici/computah), our computer-use driver, does the clicking and typing.

From the end of your sentence to the first action takes about two seconds. Most of that is the model.

<table>
<tr>
<td width="33%"><img src="docs/images/talk.png" alt="The composer listening"><br><b>Talk</b><br>Say what you want, or type it. Keep talking while it works and it adjusts.</td>
<td width="33%"><img src="docs/images/show.png" alt="A circle, an arrow and a label drawn over an app"><br><b>Show</b><br>It circles, points and writes on your screen, then cleans up after itself.</td>
<td width="33%"><img src="docs/images/do.png" alt="The cursor clicking, with a Tab to confirm prompt"><br><b>Do</b><br>It clicks and types in the background, and asks before anything you can't take back.</td>
</tr>
</table>

## How it acts

Many computer-use agents move your real mouse. Computah Live hands each action to computah instead, which talks to the app through macOS Accessibility. Your pointer stays where it is and you can keep working. It only takes over the screen for a moment for things like Spotlight.

computah also refuses on its own: password managers, login screens, system prompts and password fields are off limits whatever the model asks. If a window moved since the last screenshot, it refuses the action instead of clicking in the wrong place.

Your mouse and keyboard always win. Grab the mouse and it pauses; press Esc and it stops.

## Install

You need a Mac on macOS 26, Xcode 26, Rust, and an OpenAI API key.

```bash
git clone https://github.com/kaanarici/computah-live.git
cd computah-live
scripts/bundle.sh
open build/ComputahLive.app
```

The first launch asks for your key and three permissions: Screen Recording to see, Accessibility to act, and the microphone to hear you. Each one ticks off as soon as you allow it.

Without a key it opens in practice mode, which runs a scripted demo and sends nothing anywhere.

## Privacy and cost

While you use it, Computah Live sends OpenAI a screenshot of the display it's working on, a short list of your open windows, and what you said or typed. When voice is on, your microphone audio goes to OpenAI for transcription. Nothing else leaves your Mac, and there's no analytics.

You pay OpenAI for what it sends. A simple task of a step or two cost us one to three cents. It stops at a spending limit you choose, $30 by default.

The log at `~/Library/Logs/ComputahLive/live.log` keeps timings and result codes, never your words or screenshots.

## If something goes wrong

- It can't see the screen: allow Screen Recording in System Settings, then reopen the app.
- It can't click or type: allow Accessibility. If it's already on, switch it off and on again, since a rebuild can make macOS forget it.
- Your key was rejected: check it on your OpenAI account and enter it again.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Security reports go through [SECURITY.md](SECURITY.md).

MIT licensed.

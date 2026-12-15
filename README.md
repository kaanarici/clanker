# Computah Live

Computah Live is a Mac app you talk or type to. It looks at your screen, points and draws on it, and clicks and types for you while you watch. Move your mouse or press Esc and it gets out of your way.

> Early software. It works on one Mac at a time, on macOS 26 or later.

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

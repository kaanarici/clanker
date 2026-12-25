# Contributing

Thanks for helping. Small, focused changes with tests are easiest to review.

## Build and test

Requires macOS 26+ (Apple silicon), Xcode 26+, Rust 1.89+, Python 3, and zsh. The Swift package is at the top of the repository; the driver it uses is the Rust `computah` crate in `driver/`. It started as the separate [computah](https://github.com/kaanarici/computah) project and is now a smaller, Mac-only copy with its own changes.

```bash
swift build                      # the app (clanker) and the developer probes (clanker-probe)
scripts/check.py                 # everything GitHub checks, side by side: app, offline qualification, driver
scripts/check.py app --only Voice   # just the test classes you're working on
scripts/bundle.sh                # the signed app bundle in build/Clanker.app (override signing with CODESIGN_IDENTITY)
```

A test earns its place by failing when the feature breaks. `scripts/faults.py` plants known faults one at a time and proves the tests notice; add a line there when you test something that matters (privacy, approvals, updates, stopping). Don't test wording, constants or a mock's own behavior. For time, step a `SteppedClock`, `pollPause` or `inputClock` instead of sleeping. `scripts/check.py app --repeat 5` hunts for flaky tests.

`LiveTestCase` starts a whole session on a scripted driver and a mock model; the `Live…Tests` built on it are split by topic.

Tests must not use the network, move the real pointer, type, or capture the screen. Use the mock socket (`MockLiveWebSocketTransport`) and the scripted driver in the tests instead.

## Where to make a change

`Sources/ClankerCore` is everything without a window: `Actions` (the script language, clicks, keys, menus, opening apps), `Screen` (pictures and what the apps say about themselves), `Session` (one task from request to end), `Models` (the providers), `Voice`, `Driver` (talking to the helper), `Drawing` and `Storage`. `Sources/ClankerUI` is what people see, `Sources/ClankerProbe` the developer tools, `driver` the helper that clicks and types.

* **Provider setup** lives in `KeySetup` (the choices and checks), `APIKeyStep` (the rows and the key window), `APIKeyValidator` and `ProviderSetup`. Discovery lists models. Only a successful check of the current selection should change the active model.
* **Model requests** go through `LiveModelAdapter`. The default OpenAI adapter uses a persistent socket. For HTTP providers, `HTTPConversation` owns screenshot retention, `HTTPRequestBody` encodes each provider’s messages, and `HTTPStreamTransport` handles delivery.
* **Actions** pass through `LiveSessionCoordinator`. Previews can change an overlay. Only a validated proposal can go to a driver. When adding an action, test Guide only, interrupted approvals, a changed target and a follow-up on a fresh observation.
* **Presentation** lives in `ClankerUI`. Keep network state and action decisions out of SwiftUI views.

For on-device English speech changes, also run `bench/fast_speech.sh` on a Mac with Samantha and speech recognition already authorized. It writes synthesized recordings to a temporary folder without opening the microphone. Pass that folder as the first argument on a second run to compare the same audio. All eight controls and at least 14 of 16 fast recordings must match word for word, ignoring punctuation and case. The Swift suite checks the request configuration without requiring permission.

## Reproduce a failure offline

```sh
swift test --filter ReviewEnvironmentTests
swift test --filter ProviderSetupTests
swift test --filter HTTPConversationTests
```

[Offline benchmarks](BENCHMARKS.md) explains the simulated display, approval cases, trace checker and voice sweep.

For a new regression, reproduce the event order, record the expected effects after each step and include a successful recovery turn. Keep incorrect clicks in the trace even if a later click reaches the intended destination. Avoid sleeps to simulate event ordering.

## Developer probes

`clanker-probe` holds checks that are not part of the app:

```bash
swift run clanker-probe --qualify /tmp/qualify            # offline latency and safety checks
swift run clanker-probe --step-probe --task "Open the settings page"   # live, mock screen, needs a key
swift run clanker-probe --voice-probe                     # live voice latency on synthetic speech
swift run clanker-probe                                   # lists every probe and flag
```

The offline qualification command writes `qualification_report.json`. It returns a nonzero exit code if a scenario fails. Steering timings cover coordinator cancellation. Overlay timings cover state updates. Neither clock includes provider inference, real desktop actions or display presentation.

Live probes use your API key and cost money. Each has its own spending cap.

## Before a release

`minimums/minimums.py list` prints the least Clanker has to do before a version goes out: it opens every time, typed words land where they belong, nothing is sent and no file replaced without a yes, one yes is enough, Esc stops it, and so on, each with a limit.

Pushing a version tag builds the app, compares it with the last release, and checks the parts that changed harder than the rest. A file nobody has listed counts as a change to everything. The checks run in the real app, on the very build that would ship. One miss and nothing is published. To try it before tagging, run the Release workflow by hand on your branch.

GitHub has no model key, so what needs a real model runs beforehand on a Mac nobody is using:

```bash
scripts/bundle.sh && swift build -c release --product clanker-probe
bench/tasks/everyday.py --record && bench/tasks/web.py --record      # about 35 minutes and 4 dollars
```

They write `minimums/real-model.json`, which names the exact code they ran. Change the core or the driver after that, and the release check asks for a new run.

A new kind of failure becomes a new minimum. Limits are not lowered to get a release out.

## Notarizing (optional)

`scripts/release.sh` signs the app with a Developer ID, notarizes it and staples the ticket. It reads the identity and the notary profile from the environment and never stores them:

```bash
xcrun notarytool store-credentials computah-notary --apple-id you@example.com --team-id TEAMID   # once
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=computah-notary scripts/release.sh
```

Pass `--skip-notarize` to sign only.

## Style

- Plain, short names and comments. Say why, not what.
- Text the user sees is plain English: no error codes, no underscores.
- Keep the app's command-line flags to what users need; developer flags belong in the probe.
- Run `scripts/check.py` before sending a change. Warnings are errors.

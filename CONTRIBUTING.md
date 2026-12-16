# Contributing

Thanks for helping. Small, focused changes with tests are easiest to review.

## Build and test

The Swift package is at the top of the repository; the driver it uses is the Rust `computah` crate in `driver/`.

```bash
swift build                      # the app (computah-live) and the developer probes (computah-live-probe)
swift test                       # unit and behavior tests; no network, no real input, no screen capture
scripts/bundle.sh                # the signed app bundle in build/ComputahLive.app

cargo test --manifest-path driver/Cargo.toml   # the driver
```

Tests must not use the network, move the real pointer, type, or capture the screen. Use the mock socket (`MockLiveWebSocketTransport`) and the scripted driver in the tests instead.

## Where to make a change

* **Provider setup** lives in `APIKeyStep`, `APIKeyValidator` and `ProviderSetup`. Discovery lists models. Only a successful check of the current selection should change the active model.
* **Model requests** go through `LiveModelAdapter`. The default OpenAI adapter uses a persistent socket. For HTTP providers, `HTTPConversation` owns screenshot retention, `HTTPRequestBody` encodes each provider’s messages, and `HTTPStreamTransport` handles delivery.
* **Actions** pass through `LiveSessionCoordinator`. Previews can change an overlay. Only a validated proposal can go to a driver. When adding an action, test Guide only, interrupted approvals, a changed target and a follow-up on a fresh observation.
* **Presentation** lives in `ComputahLiveUI`. Keep network state and action decisions out of SwiftUI views.

## Reproduce a failure offline

```sh
swift test --filter ReviewEnvironmentTests
swift test --filter ProviderSetupTests
swift test --filter HTTPConversationTests
```

The review test runs 162 sequences with a simulated board on a display left of the main display. Each sequence starts with Send or Discard. The board can move controls, show a popup or stay still. The user can change their mind and the app can reconnect or change displays. The test approves by keyboard or voice, or denies the request, tries to reuse the approval, then saves a draft on the new board. The board computes the effect from the proposed screen coordinates. A successful return code alone cannot pass.

For a new regression, reproduce the event order, record the expected effects after each step and include a successful recovery turn. Keep incorrect clicks in the trace even if a later click reaches the intended destination. Avoid sleeps to simulate event ordering.

## Developer probes

`computah-live-probe` holds checks that are not part of the app:

```bash
swift run computah-live-probe --qualify /tmp/qualify            # offline latency and safety checks
swift run computah-live-probe --step-probe --task "Open the settings page"   # live, mock screen, needs a key
swift run computah-live-probe --voice-probe                     # live voice latency on synthetic speech
swift run computah-live-probe                                   # lists every probe and flag
```

The offline qualification command writes `qualification_report.json` and four synthetic images. It returns a nonzero exit code if a scenario fails. Steering timings cover coordinator cancellation. Overlay timings cover state updates. Neither clock includes provider inference, real desktop actions or display presentation.

Live probes use your API key and cost money. Each has its own spending cap.

## Releasing (optional)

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
- Run `swift build` with no warnings before sending a change.

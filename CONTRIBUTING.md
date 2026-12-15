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

## Developer probes

`computah-live-probe` holds checks that are not part of the app:

```bash
swift run computah-live-probe --qualify /tmp/qualify            # offline latency and safety checks
swift run computah-live-probe --step-probe --task "Open the settings page"   # live, mock screen, needs a key
swift run computah-live-probe --voice-probe                     # live voice latency on synthetic speech
swift run computah-live-probe                                   # lists every probe and flag
```

Live probes use your API key and cost money; each has its own spending cap.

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

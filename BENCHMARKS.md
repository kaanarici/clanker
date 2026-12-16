# Offline benchmarks

On macOS 26 with Xcode and Python 3, run these commands from the repository root. No account, API key, desktop capture or real input is needed.

```sh
python3 scripts/review_benchmark.py
swift run -c release computah-live-probe --qualify "$(mktemp -d)"
```

## Can an old approval act on the new screen?

The first command runs the release build of [ReviewEnvironmentTests](Tests/ComputahLiveCoreTests/ReviewEnvironmentTests.swift). It prints a temporary trace path and checks every row independently. To check an existing trace, run `python3 scripts/review_benchmark.py --check /path/to/trace.json`.

The 162 cases combine Send and Discard, three button positions, keyboard approval, voice approval or denial, and nine transitions. Each group of three positions shares a coordinator. The board lives on a simulated display to the left of the main screen. It computes the actual button hit from the proposed coordinates. A retry cannot erase an incorrect effect.

* On a stable screen an approval must act once. A denial must do nothing.
* A reorder, popup, changed instruction, reconnect, display change, physical takeover, screen lock or combined redirect invalidates the pending approval. A duplicate approval must never work.
* After takeover the board first attempts an immediate click. It must fail during the quiet period. An injected clock advances 300 ms without a sleep.
* Every case ends with a fresh draft action. A system that blocks everything fails.

The JSON records the case, ordered effects and nanoseconds spent resolving the review. The checker rejects omissions, duplicates, wrong effects and invalid times. XCTest also checks intermediate state and replay rejection. The timer covers the synchronous coordinator call only. It excludes waiting for a person, speech recognition, model inference, screen capture and OS input. CI uses debug builds for correctness. Compare timings only on comparable release builds and hardware.

## Does the rest of the pipeline still work?

The second command emits a JSON report and four offscreen images. A failed check returns a nonzero exit status. It exercises mid-stroke cancellation, display transforms, stale content, interrupted typing, replay after disconnect, overlay state updates and voice detection with a bounded queue. Each image must decode, meet a minimum size and pass a check for the yellow placeholder SwiftUI draws for unsupported views. The gallery omits the invisible AppKit menu anchor and uses a dark appearance. Inspect the images separately for visual quality. They cannot verify that the menu opens.

The qualification report includes macOS version, permission flags and display count. Review those details before sharing it. Neither command measures end-to-end model speed or establishes behavior in a real third-party app.

## Does the voice meter hear one complete request?

Run `VAD_SWEEP=1 swift test --filter VADSweepTests` to synthesize seven requests at three speaking rates into temporary files. The configured endpoint must detect exactly one turn per clip. Silence and split sentences both fail. The shortest passing pause is specific to this synthetic voice and cannot predict microphone performance.

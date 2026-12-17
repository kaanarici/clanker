# ScreenCapturePipeline real-display benchmark: before vs after `20d3330`

Before = `5a280d0` (parent of `20d3330`), after = `386ac95` (includes `20d3330` `perf(capture): warm SCStream app-level exclusion, idle PTS wake, and live-verified listWindows cache`). Both build `ComputahLiveCore` with `swift build -c release` and compile the same `bench/capture_bench.swift` harness against each build. MacBook Pro built-in display (`CGMainDisplayID()`, `maxSide=1280`, `quality=0.72`), macOS 27.0 (`26A428`, `arm64`), 2026-12-17.

Reproduce: `bench/capture_run.sh` (holds `lockf ~/computah-live-program/screen.lock`).
Raw trials: `results/capture-trials.csv` (every trial, no retries, nothing dropped).

## Method
- Exercises the production call `ScreenCapturePipeline.captureDisplaySnapshot(displayID:maxSide:1280, keepingOwnWindows:[], minFrameNS:quality:0.72)` (the exact path called by `LiveCompanionController.captureScreen`).
- 5 alternating rounds (`before, after` on even rounds; `after, before` on odd rounds), 10 trials per warm scenario per round (`n = 50` per build for `warm_steady`, `post_action_static`, and `own_window_churn`; `n = 5` per build for `cold_first`).
- **Independent verification on every trial:** each returned JPEG is decoded via `CGImageSource`, checked for >1 KB size, exact `(width, height)` match, `max(width, height) <= 1280`, and non-black 16×16 luma (`mean_luma`, `non_black`).
- Scenarios:
  - `cold_first`: first capture on a fresh `ScreenCapturePipeline` (`minFrameNS = 0`).
  - `warm_steady`: 10 consecutive captures (25 ms apart, `minFrameNS = 0`) after 1 warmup capture, no exclusion churn.
  - `post_action_static`: 10 consecutive captures (30 ms apart) passing `minFrameNS = LiveClock.monotonicNanoseconds()` right before each call (models post-action freshness wait).
  - `own_window_churn`: same as `warm_steady`, with a 4×4 clear (`alphaValue = 0.01`) accessory `NSWindow` so WindowServer registers the process in `SCShareableContent.applications` (matching `ComputahLive.app`), calling `setExcludedWindowNumbers` with a changing synthetic own-process window ID before each capture.

## Results (`results/capture-trials.csv`), ms

| scenario | build | n | ok | p50 (ms) | p95 (ms) | min (ms) | max (ms) | median KB |
|---|---|---|---|---|---|---|---|---|
| `cold_first` | before (`5a280d0`) | 5 | 5/5 (100%) | 136.2 | 181.1 | 132.5 | 181.1 | 126.1 |
| `cold_first` | after (`386ac95`) | 5 | 5/5 (100%) | 159.7 | 160.8 | 145.5 | 160.8 | 124.7 |
| `warm_steady` | before (`5a280d0`) | 50 | 50/50 (100%) | 8.6 | 10.5 | 8.1 | 10.8 | 126.1 |
| `warm_steady` | after (`386ac95`) | 50 | 50/50 (100%) | 12.2 | 19.3 | 5.9 | 21.4 | 124.7 |
| `post_action_static` | before (`5a280d0`) | 50 | 50/50 (100%) | 33.3 | 35.6 | 19.5 | 36.9 | 125.4 |
| `post_action_static` | after (`386ac95`) | 50 | 50/50 (100%) | 17.6 | 20.6 | 7.4 | 32.9 | 124.7 |
| `own_window_churn` | before (`5a280d0`) | 50 | 50/50 (100%) | 113.8 | 149.6 | 96.9 | 262.2 | 125.0 |
| `own_window_churn` | after (`386ac95`) | 50 | 50/50 (100%) | 12.4 | 15.2 | 11.2 | 18.4 | 124.5 |

## Takeaways
- **Own-window exclusion churn (`own_window_churn`, n=50):** p50 drops from **113.8 → 12.4 ms** (~9.2× faster; p95 **149.6 → 15.2 ms**). App-level exclusion keeps the warm `SCStream` alive when overlay/label/widget window IDs churn instead of tearing down and restarting capture.
- **Post-action freshness wait (`post_action_static`, n=50):** p50 drops from **33.3 → 17.6 ms** (~1.9× faster; p95 **35.6 → 20.6 ms**) via 60 fps stream pacing and `.idle` PTS confirmation wake.
- **Steady-state warm capture without churn (`warm_steady`, n=50):** p50 increases from **8.6 → 12.2 ms** (+3.6 ms; p95 10.5 → 19.3 ms) because `captureDisplaySnapshot` now delegates to `captureDisplayFrame`, which also materializes `CGImage` and 32×18 + 16×16 luma grids on each uncached frame.
- **Cold first capture (`cold_first`, n=5):** p50 **136.2 → 159.7 ms** (no speedup on initial `SCStream` startup).

Not checked: secondary/external displays, restricted single-app or excluded-app capture (`restricted = true`), `listWindows` cache latency in `ComputahBridge`, or active high-FPS video playback during capture.

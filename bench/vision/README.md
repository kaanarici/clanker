# Replay a screenshot through the first practice click

Run from this directory on an Apple Silicon Mac with the macOS 26 SDK or later, Swift, Python 3 and the local software-factory tools. Supply an existing local Clanker tree and a **new** results path outside any checkout. The normal run uses that tree's source files, including uncommitted edits. The control always comes from pinned Git objects in the public repository. Both builds use the same harness. No checkout setup, live screen or network connection is needed.

```zsh
zsh -f measure.zsh "$HOME/computah-live-wt/frame-reuse" "$(mktemp -d)/results"
# Replace the source argument with the integration tree for the integration comparison.
zsh -f measure.zsh --jpeg "$(mktemp -d)/results"
```

The second command compares pinned main with only the JPEG experiment. It applies jpeg-only.patch to a scratch copy and leaves the tree alone. Set VISION_MAIN to the repository containing the pinned control and VISION_TOOLS to the directory containing bench-verify.py if the defaults differ. The script creates isolated homes, discards the ambient environment and compiles one job at a time. The results path must not exist. Keep the results directory for rechecking.

- summary.json contains milliseconds as [median, minimum, maximum] over the eight per-process medians, pair_ms with one row per pair, paired_gain_pct with positive meaning faster, and actual body and JPEG byte counts.
- Each workload folder contains all per-turn records. Stage clocks and total are nanoseconds. Each warmup output concatenates 12 records, each with the request body, 3072 ROI cells, 10240 registration cells and an eight-byte little-endian confirmation time. Its sidecar gives each body length. The runner independently decodes these outputs. All timed pair outputs are compared by bench-verify.
- The three receipt files time the entire process. They include launch, setup, priming, post-click validation and output. Check those separately from the inner clocks. The receipt gate is 10%. Read summary.json only after the entire run exits successfully. A failure stops the comparison and leaves partial evidence.
- The first click uses a new compatible HTTP adapter and synthetic desktop context on every turn. The fixed in-memory stream sends one center click. Time starts just before delivering prebuilt pixels or an idle confirmation and stops in the practice driver's click callback. The app's private warm branch, status cases and registration method are taken from the supplied sources. The harness provides a mailbox, a fixed desk map and no stream timer. It does not start ScreenCaptureKit, enumerate windows, read accessibility state, use credentials, send HTTP, execute real input, time post-action settling or exercise the default WebSocket.
- Exact parity is intentional. An integration that changes the model instructions, tool schema, rendering or serialization can fail the comparison. Inspect both retained warmup outputs and all failures before interpreting a difference. This is a source subset build. Missing extraction anchors and new dependencies fail closed.

To exercise the seven planted faults after a successful --jpeg run, supply its completed results directory and a new scratch destination. This is a separate debug build and never enters the timing sample.

```zsh
python3 -B counterexamples.py "$jpeg_results" "$(mktemp -d)/faults"
```

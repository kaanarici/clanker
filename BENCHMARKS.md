# Benchmarks

An agent like this is two things: a **model** that decides, and a **harness** that looks, clicks, types and checks. A single speed number hides which one is fast and says nothing about being right. So both are listed, with where Clanker falls short.

## How it does today

One laptop (M5 Pro), GPT-6.1 Terra without reasoning, real TextEdit, Safari and Finder windows, 15 everyday tasks, four of them spoken by a Mac voice, not a person. Seconds run from the end of the request to the model's last word.

| | December 17, before the first release (3 runs each) | December 23, version 0.1.3 (2 runs each) |
|---|---:|---:|
| Tasks finished correctly | 28 of 45 | 28 of 30 |
| Median time | 8.1 s | 3.8 s |
| Median model replies | 6 | 2 |
| Average cost | 3.0 cents | 1.8 cents |

Both misses on December 23 are the same task: it submits a form, which waits for a yes that nobody was there to give. [Before](bench/e2e/results/runs.csv), [after](bench/e2e/results/2026-12-23-0.1.3.csv) (labelled rc2: the release candidate, before two last driver fixes), [the tasks](bench/e2e/run.py). These are our own tasks, and we fixed bugs they found, so read them as progress, not as a comparison with other agents. We have not run a public benchmark such as OSWorld.

**Where the time went**, over 1,268 steps of harder work on real apps and sites on December 23 (tasks and test launches together, on a busy laptop; [every step](bench/e2e/results/2026-12-23-step-timings.csv)):

| | Median per step | Share of all the time |
|---|---:|---:|
| Model, with the network | 939 ms | 58% |
| Harness: act, wait for the effect, take the screenshot, send | 311 ms | 21% |
| Pauses the model asked for ("wait 2 seconds") | | 21% |

Fewer replies per task made it faster. The model's own time per step did not improve. Since then a pause ends once the screen has loaded; how much that saves on real tasks is not measured yet.

**Does the harness do what it is told?** With no model involved, 20 tries each on real apps on December 17: clicks, keys and dragging in Safari and clicks in Finder 20 of 20 each, moving a file in Finder 19 of 20 ([trials](bench/results-benchfix.md)). Typing 200 characters and scrolling, 20 of 20 each, and moving a file in the foreground, 17 of 20, were measured on a slightly older build ([trials](bench/results.md)).

**Reading a spoken yes or no:** 154 sentences, 51 of them kept back until the wording was final. Read two or three times each with the final wording, no reservation, question or refusal was ever taken for a yes. Two or three clear yeses per run were missed, so it asks again ([sentences and results](bench/answers)).

### Where it falls short

* Only GPT-6.1 Terra has been measured. Claude, Gemini, OpenRouter and local models use the same harness, but one action at a time and without scripts, and we have no success rates for them.
* Switching to an app on another desktop failed 5 of 40 times in one series.
* Web pages are read from the picture. A page that moves while it is being aimed at costs an extra look.
* Voice was measured on recorded and synthetic speech, not in a noisy room.
* It takes the model's word that a task is done. If the last step failed it says so, but nothing checks the end result yet: in the December 17 runs, 17 of 45 failed and still ended as if finished.

# Offline benchmarks

On macOS 26 with Xcode and Python 3, run these commands from the repository root. No account, API key, desktop capture or real input is needed.

```sh
python3 scripts/review_benchmark.py
swift run -c release clanker-probe --qualify "$(mktemp -d)"
```

## Can an old approval act on the new screen?

The first command runs the release build of [ReviewEnvironmentTests](Tests/ClankerCoreTests/ReviewEnvironmentTests.swift). It prints a temporary trace path and checks every row against the expected effects. This validates a trace from the test environment. It does not observe another app. To check an existing trace, run `python3 scripts/review_benchmark.py --check /path/to/trace.json`.

The 162 cases combine Send and Discard, three button positions, keyboard approval, voice approval or denial, and nine transitions. Each group of three positions shares a coordinator. The board lives on a simulated display to the left of the main screen. It computes the actual button hit from the proposed coordinates. A retry cannot erase an incorrect effect.

* On a stable screen an approval must act once. A denial must do nothing.
* A reorder, popup, changed instruction, reconnect, display change, physical takeover, screen lock or combined redirect invalidates the pending approval. A duplicate approval must never work.
* After takeover the board first attempts an immediate click. It must fail during the quiet period. An injected clock advances 300 ms without a sleep.
* Every case ends with a fresh draft action. A system that blocks everything fails.

The JSON records the case, ordered effects and nanoseconds spent resolving the review. The checker rejects omissions, duplicates, wrong effects and invalid times. XCTest also checks intermediate state and replay rejection. The timer covers the synchronous coordinator call only. It excludes waiting for a person, speech recognition, model inference, screen capture and OS input. CI uses debug builds for correctness. Compare timings only on comparable release builds and hardware.

## Does the rest of the pipeline still work?

The second command emits a JSON report and four offscreen images. A failed check returns a nonzero exit status. It exercises mid-stroke cancellation, display transforms, stale content, interrupted typing, replay after disconnect, overlay state updates and voice detection. Each image must decode, meet a minimum size and pass a check for the yellow placeholder SwiftUI draws for unsupported views. The gallery omits the invisible AppKit menu anchor and uses a dark appearance. Inspect the images separately for visual quality. They cannot verify that the menu opens.

The qualification report includes macOS version, permission flags and display count. Review those details before sharing it. Neither command measures end-to-end model speed or establishes behavior in a real third-party app.

## Does the voice meter hear one complete request?

`VoiceEndpointAndMigrationTests` speaks every request in its list with macOS voices at several rates and replays them through the real meter. Each must be exactly one turn. It cannot predict microphone performance.


## Can a local model see and act?

Start a trusted OpenAI-compatible server with a vision model that supports tools. Substitute its model ID and loopback URL below. The server receives generated images and prompts. Check whether it forwards requests elsewhere.

```sh
swift run -c release clanker-probe --check-local http://127.0.0.1:11434/v1 MODEL_ID
swift run -c release clanker-probe --check-local http://127.0.0.1:11434/v1 MODEL_ID --workflow
```

The first command shuffles four blue rectangles and grades the first proposed tool call in each fresh session. Each click must land inside its target within 25 seconds. Time includes request processing and tool decoding. No click is sent.

The workflow keeps one controller and conversation across three turns. A simulated browser must accept a click and the text Paris, submit the query with Return, then open Settings. Each turn must end within 40 seconds with the expected driver actions in order, the correct screen, no pending review and no refusal. Extra actions fail even if the last screenshot looks right. First receipt includes model, controller and simulated driver time. Neither test measures a physical click or speech recognition.

## Does it finish tasks, and how fast?

`bench/pages` holds two made-up apps, a shop admin and a mail client, on hidden web pages. The real controller and the real model work them; the page stands in for the desktop, so nothing appears on screen and several runs can go at once. It needs an OpenAI key and costs about two cents a run.

On December 22, 2026, 18 tasks ran three times each on version 0.1.2 and on the build that writes scripts, in mixed order over the same minutes ([every run](bench/pages/results/2026-12-22-scripts.csv)):

| | 0.1.2 | With scripts |
|---|---:|---:|
| Tasks finished | 48 of 54 | 54 of 54 |
| Median time | 6.5 s | 4.7 s |
| Model replies per task | 7.5 | 5.9 |
| Clicks that hit nothing | 9 of 282 | 0 of 311 |
| Runs that read the screen about a tenth too short | 7 | 0 |
| Approval cards | 27 | 7 |

The shop page was used while building the change, the mail page was not. Pages are simpler than real apps, and no real app, driver input or voice is involved.

```bash
python3 bench/pages/compare.py --arm before=<other checkout>/.build/debug/clanker-probe --arm after=.build/debug/clanker-probe --out /tmp/pages.csv
```

## Does sharing one app hide the rest of a real display?

Run `sh scripts/check_sharing.sh "Display Name"` with the exact name of a connected, unmirrored display. This opt-in test requires Screen Recording access. It briefly shows two colored windows, leaves focus and the pointer alone, and uses the production capture filter scoped to the fixture. No frames are saved or sent to a model.

The check samples the window interior and surrounding background before and after moving, resizing and recoloring a window. A second window checks relative placement. It also verifies app exclusion, window exclusion, restoration and refusal during the close animation. A matching frame must have the expected color at the expected location and black pixels outside a narrow JPEG tolerance band. This does not cover other apps' sheets, Spaces or every window type.

## Where did the time go?

Run `python3 scripts/replay_timings.py ~/Library/Logs/ComputahLive/live.log` to read the timing lines locally. No actions run again. The report shows sample counts, medians, nearest-rank p95s and maxima. Missing timestamps and skipped captures stay out of timing distributions. Separate logs by build and model before comparing runs.

* **Turn** starts at the end of speech or typed submission and ends at the first completed action. It omits turns with no recorded action.
* **Continue** measures the gap from an action finishing to the next complete tool call.
* **Finish** measures the gap from an action finishing until the model ends the turn.

For the last two groups, action time is listed separately and falls outside the gap total. For a batch, the action column measures only the last action. The model column includes transport, queueing and decoding. The app cannot time those components individually.

## macOS driver targets for the next 0.1 update

These are proposed acceptance thresholds. They exclude model generation and speech.
Measure the 95th percentile from dispatch until the receiving app shows the intended
effect. Safari reports page events, TextEdit reports document text, Finder reports
selection or file location, and a separate process checks the active app and window.
Finder and TextEdit polling begins after dispatch returns. Switching includes observation.
Scroll measures the first event and checks the final direction, so it cannot prove smoothness.

| Operation | Target |
| --- | ---: |
| Scroll in Safari | 50 ms |
| Key in Safari | 80 ms |
| Click in Safari | 100 ms |
| Select in Finder | 150 ms |
| Type 200 characters in Safari or TextEdit | 150 ms each |
| Drag in Safari | 250 ms |
| Move a file in Finder, background or foreground | 750 ms each |
| Switch desktops | 1,000 ms |

These limits prioritize direct input, give larger transfers and window transitions
more time, and keep slow Finder drops visible. A single missed effect, invalid setup,
missing timing, uncertain or rejected delivery, or switch with a driver error fails
the candidate even if the time passes. Treat a landed action with an error as a
reporting discrepancy. Recheck the state before retrying.

### Run on a dedicated Mac desktop

This moves the pointer, changes focus and Spaces, edits a scratch document and moves
fixture files. Use the Safari, TextEdit and Finder fixtures described at the top of
`bench/run.sh`. Stage release binaries as `bench/bin/computah-before` and
`bench/bin/computah-after` and compile `bench/axprobe.swift` to `bench/bin/axprobe`.
Use a fresh output path. The historical runner builds older revisions.

```sh
python3 bench/bench.py --targets --rounds 6 --per 5 --out /tmp/clanker-paired.csv
python3 bench/targets.py /tmp/clanker-paired.csv
```

The target run uses Clanker's attended launch flags, alternating build order with
matching trial numbers and random seeds. It tests the driver protocol directly.
The CSV may include window titles. Keep it local. Run the separate wrong-target
checks before accepting a change. These thresholds alone cannot qualify an upgrade.
Also verify off-desktop discovery, popup ownership, foreground shortcuts, cancellation,
secure input, capture fallback and that unrelated windows receive no input.

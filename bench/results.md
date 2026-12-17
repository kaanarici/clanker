# Computah driver on real macOS apps: before vs after the typing fix

Before = 01527a7 (parent of the fix), after = 625bfa1 `fix(driver): batch macOS text delivery`. Both built with
`cargo build --profile release-quick`. MacBook Pro built-in display only (display 1, 1800×1169 pt), 2026-12-17.
Reproduce: `bench/run.sh`. Raw trials: `results/*.csv` (every trial, no retries, nothing dropped).

## Method
- One driver process per round; builds alternate order each round (4 rounds × 5 trials = 20 per build per row).
- Dispatch copies the app: observe (with screenshot), then act in background; foreground only on
  `background_unavailable` (never triggered). `drag/finder-fg` takes an explicit foreground lock per action.
- **Success is decided only by an oracle the driver never touches**: DOM events posted by the test page to a local
  HTTP server (Safari), AppleScript `text of document` (TextEdit), AX selected children (Finder), the file system
  (Finder drag), NSWorkspace front app + CGWindowList on-screen window (app switch). Receipts are recorded, not used.
- act = driver round trip for the action. effect = act start → oracle first sees the effect.
- Typing: 200 code points per trial (trial tag, accents, Turkish, CJK, Hangul, Cyrillic, emoji incl. skin tone and ZWJ
  family, symbols); exact string equality required.
- App switch: TextEdit fullscreen on its own Space vs Safari on the desktop Space; observe → foreground → end_foreground
  (the app's open_app path). Each trial must start with the other app in front.
- All measured runs held `lockf ~/computah-live-program/screen.lock` (serialized with other agents). Another agent's
  `computah-live-probe` showed windows on this display without the lock; every trial logs foreign windows on the
  built-in display (`foreign_windows` column; mostly an unrelated Finder "MacBook Pro" window).

## Results (results/trials.csv, results/trials-switch.csv), ms
| action / app | build | n | success | act p50 | act p95 | effect p50 | effect p95 | trials with foreign windows |
|---|---|---|---|---|---|---|---|---|
| click/safari-point | before | 20 | 20/20 (100%) | 25 | 39 | 37 | 48 | 20 |
| click/safari-point | after | 20 | 20/20 (100%) | 24 | 38 | 32 | 44 | 20 |
| click/finder-element | before | 20 | 20/20 (100%) | 31 | 101 | 70 | 142 | 20 |
| click/finder-element | after | 20 | 18/20 (90%) | 32 | 111 | 69 | 142 | 20 |
| type200/textedit | before | 20 | 19/20 (95%) | 323 | 379 | 435 | 492 | 20 |
| type200/textedit | after | 20 | 20/20 (100%) | 57 | 75 | 167 | 190 | 20 |
| type200/safari | before | 20 | 20/20 (100%) | 265 | 286 | 852 | 1048 | 20 |
| type200/safari | after | 20 | 20/20 (100%) | 101 | 111 | 141 | 152 | 20 |
| key/safari | before | 20 | 17/20 (85%) | 3 | 37 | 15 | 30 | 20 |
| key/safari | after | 20 | 18/20 (90%) | 3 | 43 | 12 | 35 | 20 |
| scroll/safari | before | 20 | 20/20 (100%) | 17 | 34 | 23 | 40 | 20 |
| scroll/safari | after | 20 | 20/20 (100%) | 18 | 33 | 22 | 38 | 20 |
| drag/safari | before | 20 | 20/20 (100%) | 122 | 140 | 116 | 135 | 20 |
| drag/safari | after | 20 | 20/20 (100%) | 124 | 140 | 118 | 131 | 20 |
| drag/finder-bg | before | 20 | 0/20 (0%) | – | – | – | – | 20 |
| drag/finder-bg | after | 20 | 0/20 (0%) | – | – | – | – | 20 |
| drag/finder-fg | before | 20 | 18/20 (90%) | 1531 | 1695 | 1552 | 1719 | 20 |
| drag/finder-fg | after | 20 | 17/20 (85%) | 1504 | 2476 | 1512 | 2497 | 20 |
| switch/space | before | 20 | 20/20 (100%) | 1197 | 1351 | 1536 | 1679 | 9 |
| switch/space | after | 20 | 15/20 (75%) | 1188 | 1358 | 1531 | 1744 | 6 |

- click/finder-element / after: 2× no receipt: harness/driver error: observe: {'code': 'permission_denied', 'message': 'window capture failed (grant Screen R
- type200/textedit / before: 1× no receipt: harness/driver error: observe: {'code': 'permission_denied', 'message': 'window capture failed (grant Screen R
- key/safari / before: 2× no receipt: harness/driver error: observe: {'code': 'permission_denied', 'message': 'window capture failed (grant Screen R
- key/safari / before: 1× unverifiable: page keydowns [('Delete', ())] want ('Backspace', ())
- key/safari / after: 2× unverifiable: page keydowns [('Delete', ())] want ('Backspace', ())
- drag/finder-bg / before: 3× unverifiable: file07.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 3× unverifiable: file08.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 3× unverifiable: file10.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 2× unverifiable: file05.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 2× unverifiable: file01.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 2× unverifiable: file12.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 1× unverifiable: file11.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 1× unverifiable: file02.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 1× unverifiable: file04.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 1× unverifiable: file09.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / before: 1× unverifiable: file06.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 5× unverifiable: file04.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 4× unverifiable: file09.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 3× unverifiable: file08.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 2× unverifiable: file02.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 2× unverifiable: file11.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 1× unverifiable: file05.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 1× unverifiable: file10.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 1× unverifiable: file03.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-bg / after: 1× unverifiable: file06.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-fg / before: 2× unverifiable: file06.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-fg / after: 2× unverifiable: file06.txt not in Inbox after 3 s; Inbox=[]
- drag/finder-fg / after: 1× no receipt: harness/driver error: observe has no element labeled 'file08.txt'
- switch/space / after: 5× no receipt: front pid 11228 / window 44148 not on screen in 3 s (want safari)

Switch row with the start-state precondition (results/trials-switch.csv):
| switch/space | before | 20 | 20/20 (100%) | 1215 | 1323 | 1538 | 1631 | 10 |
| switch/space | after | 20 | 20/20 (100%) | 1211 | 1355 | 1544 | 1733 | 10 |

## Notes
- Typing 200 chars: after is ~5.7× faster in TextEdit act (323 → 57 ms) and ~2.6× faster in TextEdit effect
  (435 → 167 ms), and ~6× faster to land in Safari (effect p50 852 → 141 ms). Other actions: no measurable change.
- Finder drag never lands in background on either build (0/40); the driver reports "unverifiable", not a refusal,
  so the app would not fall back to foreground. Foreground Finder drag: 18/20 before, 17/20 after, ~1.5 s.
- `delete` chord: 3 of the 4 `delete` trials the page got forward-Delete instead of Backspace (both builds).
- Observe failed 5× with `permission_denied: window capture failed` (counted as failures).
- First switch run (in trials.csv) lacked the start-state precondition: `after` had 5/20 real failures (Safari never
  came forward — the missing precondition only removes trivial passes and does not explain those 5 failures) plus 4
  trivial ~50 ms passes. The rerun with the precondition (`trials-switch.csv`) was 20/20 before and 20/20 after (40/40
  in that run; combined across both runs, `after` is 35/40).
- Screen capture (`perf(capture)` `20d3330`): see [capture-results.md](capture-results.md) and
  `results/capture-trials.csv` (reproduced via `bench/capture_run.sh`).

## Planted faults (results/faults*.csv, after build) — all must fail
- Wrong button/file/text/key/scroll target/drag source: 21/21 failed. Finder click, both typing rows and key were
  delivered and caught by the oracle; Safari click/drag/scroll faults were refused by the driver (covered_target /
  stale_element), so they do not exercise the oracle.
- Switch to the wrong app: 4/4 failed (results/faults-switch.csv). The first switch fault run passed 2/3 because the
  expected app was already in front; that flaw is what the precondition fixes.

## Discarded
- results/aborted-run1-tab-bug.csv: aborted at trial 175: a `tab` key trial moved focus into Safari's address bar and a
  later `return` navigated the test page away (harness bug; `tab` replaced by `up`). Pilots are not in results/.

Not checked: Notes/Calendar read-only, other displays, foreground variants of click/type/key/scroll, cold driver start.

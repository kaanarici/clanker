# End-to-end suite: baseline

`run.py` runs 15 everyday tasks in TextEdit, Safari (a local practice page and two public sites) and Finder. Each task goes through the real controller, GPT-6.1 Terra (effort none, fast tier), the `computah` driver and real windows on the laptop display. Four tasks are spoken: macOS `say` audio goes through the real voice-activity detector and GPT-Live-Transcribe. Every pass check reads state from outside the agent: TextEdit text or the saved file, the practice page's title (the page writes its state there), Safari's tab URLs, or the file system.

Baseline: main at 386ac95 plus the harness, n=3, 2026-12-17 07:17–07:30, under the screen lock. Seconds run from the end of the typed task or the end of speech to the model's last reply. Raw rows are in `results/runs.csv` and per-run logs in `results/logs/`.

| task | passed, median replies, median seconds |
|---|---|
| te-type | 1/3 6r 8.1s |
| te-replace (spoken) | 3/3 7r 7.8s |
| te-list | 3/3 2r 2.2s |
| te-save | 3/3 6r 6.8s |
| te-caps | 3/3 10r 8.6s |
| sf-url | 2/3 4r 6.7s |
| sf-link (spoken) | 2/3 3r 3.9s |
| sf-plus (spoken) | 3/3 4r 5.3s |
| sf-checks | 3/3 6r 5.9s |
| sf-form | 0/3 5r 9.6s |
| sf-grid | 3/3 3r 3.4s |
| sf-tab | 1/3 9r 12.3s |
| fd-folder (spoken) | 1/3 14r 17.5s |
| fd-rename | 0/3 9r 15.3s |
| fd-move | 0/3 10r 17.6s |

Overall: 28/45 passed. Median 6 replies and 8.1 s per task. 0.86 tool calls per reply, and **0 of 303 replies carried more than one call**. Spend $1.37.

Where the replies went (all 45 runs: 237 action receipts, 61 refused):
- 21 `user_active`: the driver reported a person using the app right after the agent's own input, with nobody at the machine (ISS-07, driver side).
- 15 `no_window_at_point`: mostly `type` with x,y of 0,0 or -1,-1, which the model uses to mean "no point". Fixed on this branch, with a unit test.
- 9 `no_focused_window`: `key` (cmd+l, cmd+t) before any click. Keys only go to a window the agent clicked (a safety rule); the old instructions themselves advised "key cmd+l" first.
- 6 `window_moved`, 4 `off_space`, 3 `covered_target`, 3 `blocked_key_chord` (cmd+c in background mode).
- 10 of 45 runs spent their first reply only on the task title (`status`).
- sf-form fails 3/3 by design: the model asks `confirm` before submitting a form and nobody approves it.

The "after" run (batching instructions plus the no-point fix) is not measured. See the branch report.

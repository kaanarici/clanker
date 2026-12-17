# Real-app benchmark: main (66c1033) vs fix/driver-bench-bugs

Interleaved 4 rounds × 5 trials (n = 20 per build per row) on MacBook Pro built-in display (1800×1169 pt), holding `lockf ~/computah-live-program/screen.lock`, built with `cargo build --profile release-quick`. Raw trials: `results/trials-benchfix.csv`.

## Root causes fixed
1. **Background Finder drag (0/20 on main, falsely reported `unverifiable`)**:
   - `background_drag_motion` jumped straight from `from` to `destination` without a near-source hysteresis breakout move, so Finder never initiated `NSDraggingSession`. Adding a 6 pt breakout move near `from` (still on the source icon) before moving directly to `destination` makes background Finder drag land without focus steal.
   - `perform_drag` previously returned `ActionEffect::Unverifiable { delivery_uncertain: false }`, which `ComputahActionEffect.isAccepted` treats as success. `classify_drag_outcome` now confirms drops via AX readback (including enclosing `AXList`/`AXOutline`/`AXTable`/`AXGrid` child-count drop, since Finder keeps detached `AXImage` handles alive), refuses `background_unavailable` (triggering foreground fallback) when a background element drag starts no session and changes nothing, returns `suspected_noop` when a drag session ran without moving/removing the source, and marks unconfirmable drags `delivery_uncertain: true`.
   - `perform_drag` also now calls `make_key_window` in background mode, fixing the first-trial Safari background drag miss on fresh driver processes (16/20 → 20/20).
2. **Delete key sent forward-Delete**:
   - `macos_virtual_keycode` mapped `"delete"` to `117` (`kVK_ForwardDelete`, DOM `Delete`) instead of `51` (`kVK_Delete`, DOM `Backspace`), and `policy.rs` lacked an explicit `"forward_delete"` key. `"delete"` now maps to `51` on macOS; `"forward_delete"` / `"forward-delete"` / `"forwarddelete"` / `"fwd_delete"` / `"fwddelete"` map to `117` (and `0x2e` / `0xffff` on Windows/Linux), with trash/system chords blocked for both.
3. **Observe `window capture failed` (Finder click 18/20, Safari key 18/20 on main)**:
   - Bare CLI capture fell back from a stalled SkyLight call to a 2.5 s `/usr/sbin/screencapture` call with no `CGWindowListCreateImage` fallback or retry, failing with `permission_denied` during transient `replayd` stalls. Added single-window SkyLight retry when multi-window overlay compositing mismatches, raised CLI timeout to 4.5 s, and added `CGWindowListCreateImage` + bounded CLI retry while preserving `WindowMoved` checks.
4. **Foreground drag mid-drag aborts & stalls**:
   - `perform_drag` now verifies both `from` and `to` with `ensure_foreground_mouse_target` before `LEFT_MOUSE_DOWN`, mid-drag `LEFT_MOUSE_DRAGGED` checks only frontmost PID (avoiding 24× mid-drag activation/AX IPC stalls), `target_hit` checks same-PID overlays before `attached_sheet_window_ids`, and non-blocked click-through floating overlays (`layer > 0`) are skipped only when global AX hit-testing affirmatively hits the leased PID.

## Results (results/trials-benchfix.csv), ms
| action / app | build | n | success | act p50 | act p95 | effect p50 | effect p95 |
|---|---|---|---|---|---|---|---|
| click/safari-point | main | 20 | 20/20 (100%) | 80 | 140 | 92 | 257 |
| click/safari-point | branch | 20 | 20/20 (100%) | 78 | 121 | 91 | 127 |
| click/finder-element | main | 20 | 20/20 (100%) | 38 | 153 | 90 | 203 |
| click/finder-element | branch | 20 | 20/20 (100%) | 40 | 133 | 87 | 183 |
| key/safari | main | 20 | 18/20 (90%) | 76 | 464 | 87 | 477 |
| key/safari | branch | 20 | 20/20 (100%) | 50 | 103 | 57 | 110 |
| drag/safari | main | 20 | 16/20 (80%) | 141 | 174 | 132 | 150 |
| drag/safari | branch | 20 | 20/20 (100%) | 177 | 260 | 168 | 252 |
| drag/finder-bg | main | 20 | 0/20 (0%) | – | – | – | – |
| drag/finder-bg | branch | 20 | 19/20 (95%) | 542 | 2094 | 542 | 2094 |
| drag/finder-fg* | main | 20 | 1/20 (5%) | 1557 | 1557 | 1580 | 1580 |
| drag/finder-fg* | branch | 20 | 1/20 (5%) | 1756 | 1756 | 1756 | 1756 |

\* `drag/finder-fg` ran while the user was actively typing: 18/20 `main` and 19/20 `branch` trials were refused with `user_active` (not driver drops). On the immediately preceding idle 10-trial run (`task-256`), `drag/finder-fg` was 2/10 `main` vs 8/10 `branch`.

## Targeted contract checks on branch
- `press_key("delete")` in Safari → `Backspace`; `press_key("forward_delete")` and `press_key("forward-delete")` → `Delete`.
- `drag/safari` receipt: `effect=unverifiable`, `delivery_uncertain=true` (never reported as accepted success).
- `drag/finder-bg` miss (#32): `effect=suspected_noop` (never `unverifiable`/accepted); lands directly in background when Finder starts the session, and falls back to foreground via `background_unavailable` otherwise (confirmed live on trial #34).

Not checked: `type200/textedit`, `type200/safari`, `scroll/safari`, `switch/space`, idle n=20 `drag/finder-fg` rerun (user active on laptop), live Finder planted-fault drag receipt after user switched Spaces.

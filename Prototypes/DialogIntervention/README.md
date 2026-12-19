# Dialog handoff

This standalone macOS prototype shows which dialog needs attention, lets the person check again or stop, and returns to a working pill after a verified dismissal. It has no provider or driver connection. Neither button operates the other app.

## Verification

Run `zsh verify.zsh` on macOS with the Swift toolchain. The script builds in a temporary directory, runs the model tests, exercises an offscreen AppKit window, and prints the path to the captured PNGs. A fresh run must produce all required frames. No screen contents from other apps are used.

The test changes one behavior at a time in temporary copies. Each broken copy must fail for the expected reason. A crash or unrelated test failure cannot pass the check. The render tests cover placement, pill edges, legibility and motion with and without Reduce Motion. The fixed-height example deliberately shows an overlap. The other bottom-edge examples must stay clear.

The demo captures twelve states in light and dark appearances. `legibility.txt` lists sampled ink and fill colors, and `legibility-light.png` and `legibility-dark.png` show where each reading came from. The check measures repeated colors in a visible run, including button text against its own fill. It requires 4.5∶1 for text and 3∶1 for small marks. It skips decorative app tiles and the working dot. These checks cannot tell whether an entire word went missing, so inspect the clean frames too.

The motion filenames give the requested sample times. The filmstrips and log report actual capture start times from a monotonic clock. The demo takes extra samples every 20 ms during the fade and encodes all images after the last sample. It checks for working text in the otherwise empty strip next to the app name. The samples cannot establish display-rate smoothness.

## Keyboard focus

The card leaves focus with its host. A passive panel should leave keystrokes with the other app’s dialog. When the card has keyboard focus, the ring marks the button Space will press. If macOS initially focuses Stop, the ring belongs on Stop. Return requests a check and Escape stops the task.

The demo checks Return and Escape. To test focus separately, use a key window with keyboard navigation enabled. Tab to Check again, press Space and keep the verification pending. Press Space twice more before tabbing away. The disabled button should lose its ring, and the view should have sent exactly one request. Count calls to `onRecheck` because the model independently rejects duplicate requests. Tab should now focus only Stop. After a still-open result, Return should start one new check.

## Connecting a verifier

- Start each task with an increasing epoch, the number that identifies that task.
- Send `dialogBlocked` once when a window first blocks work. A replacement is a new block, even if the title and instructions are identical. Periodic observations of the same open window belong to the verifier. Reposting the block would cancel its pending check.
- Keep a dismissal check tied to both the dialog and its parent window. Check again only requests verification. Only a current ticket with a confirmed dismissal can resume work. If a new block supersedes the check, discard the old result. Stop cancels any pending check and prevents subsequent results for the stopped task from resuming it.
- Measure the current card with `DialogInterventionView.cardSize(for:icon:)` before positioning it. Remeasure after a change to the dialog or the available screen. The placement helper assumes top-left coordinates and reserves space for the tallest card state.

## Limits

The demonstrator uses scripted results and sends keyboard equivalents to its own window. An inactive panel may treat Return, Escape and default buttons differently. Real key focus, VoiceOver output and interaction with a live sheet remain untested.

The colored placement tests inspect light-mode pixels. Both appearances have static captures. The edge scenes reuse a generic document sheet to stress different card lengths. A screen with no space beside the dialog still needs a different presentation before integration. The prototype uses standalone SwiftUI styles and a fixed blue action color. The disabled action and the Stopped pill still have readable text.

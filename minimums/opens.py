#!/usr/bin/env python3
"""Asked to open an app and write in it, Clanker gets there however that app was left, against a scripted model.

  minimums/opens.py build/Clanker.app [rounds]

Only on GitHub's machines: it ends TextEdit without saving, over and over.
"""
import os, shutil, subprocess, sys, time
from pathlib import Path
from model import Script
from rig import HERE, ID, TMP, allow, front, key, keys, open_app, osa, quit_app, record, shot, until

if not os.environ.get("GITHUB_ACTIONS"): sys.exit("only on GitHub's machines")
ROUNDS, EDIT = int(sys.argv[2]) if len(sys.argv) > 2 else 2, "com.apple.TextEdit"
(TMP / "Library/Application Support/ComputahLive").mkdir(parents=True)
shutil.copy(HERE / "preferences.json", TMP / "Library/Application Support/ComputahLive")
for setting, on in (("ApplePersistenceIgnoreState", "true"), ("NSShowAppCentricOpenPanelInsteadOfUntitledFile", "false")):
    subprocess.run(["defaults", "write", EDIT, setting, "-bool", on], check=True)
model = Script({"write in textedit": [("open", {"app": "TextEdit"}), ("type", {"text": "I got here"})]})


def edit(what): return osa(f'tell application "System Events" to tell process "TextEdit" to {what}')
def text(): return edit("return value of text area 1 of scroll area 1 of window 1")
def finder(): subprocess.run(["open", "-a", "Finder", "/"]); until(10, lambda: front() == "com.apple.finder"); time.sleep(1)
def fill(on): edit(f'set value of attribute "AXFullScreen" of window 1 to {on}'); time.sleep(3)


# How the app was left, beginning with one empty document in front.
LEFT = {
    "not running": lambda: subprocess.run(["pkill", "-9", "-x", "TextEdit"]),
    "behind another app": finder,
    "hidden": lambda: (finder(), osa('tell application "System Events" to set visible of process "TextEdit" to false')),
    "minimized": lambda: (edit('set value of attribute "AXMinimized" of window 1 to true'), time.sleep(1), finder()),
    "without a window": lambda: (edit('click button 1 of window 1'), time.sleep(1), finder()),
    "full screen on another desktop": lambda: (fill("true"), finder()),
}


def one(how):
    subprocess.run(["pkill", "-9", "-x", "TextEdit"]); time.sleep(.5)
    shutil.rmtree(Path.home() / "Library/Containers/com.apple.TextEdit/Data/Library/Autosave Information", ignore_errors=True)
    subprocess.run(["open", "-a", "TextEdit"], check=True); until(15, lambda: front() == EDIT); time.sleep(1.5)
    LEFT[how](); time.sleep(.5); open_app(TMP); until(10, lambda: front() == ID); time.sleep(3.5)
    if front() != ID: raise SystemExit(f"stopped, typed nothing: {front()} is in front")
    begun = len(model.log); keys("Write in TextEdit"); time.sleep(.3); key(36)
    until(40, lambda: model.seen(begun, "end")); time.sleep(1); got, ahead = text(), front()
    ok = got == "I got here" and ahead == EDIT
    if not ok: shot(f"opens {how}")
    said = " > ".join(w[:200] for _, w in model.log[begun:] if w.startswith("answer"))
    if "full screen" in how: fill("false")   # or it opens that way from now on
    quit_app(); return ok, f"{how} | {got[-60:]!r}, {ahead} in front" + ("" if ok else f" | {said}")


try:
    for _ in range(4):   # macOS asks about each new build
        one("behind another app")
        if not allow(): break
    for r in range(ROUNDS):
        for how in LEFT:
            ok, what = one(how); print(r, "ok" if ok else "MISSED", what, flush=True); record("opens apps", ok)
finally:
    quit_app(); subprocess.run(["pkill", "-9", "-x", "TextEdit"])
    for f in (TMP / "Library/Logs/ComputahLive").glob("*.log"): shutil.copy(f, HERE.parent / ".build/check")

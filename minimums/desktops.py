#!/usr/bin/env python3
"""Someone switches to another desktop halfway through a task: Clanker finishes in the window they left, against a scripted model.

  minimums/desktops.py build/Clanker.app [rounds]
"""
import os, shutil, subprocess, sys, time
from model import Script
from rig import HERE, ID, TMP, allow, front, helper, key, keys, open_app, osa, quit_app, record, shot, until

if not os.environ.get("GITHUB_ACTIONS"): sys.exit("only on GitHub's machines")
ROUNDS, FILE = int(sys.argv[2]) if len(sys.argv) > 2 else 4, TMP / "left.txt"
(TMP / "Library/Application Support/ComputahLive").mkdir(parents=True)
shutil.copy(HERE / "preferences.json", TMP / "Library/Application Support/ComputahLive")
APP, spots = helper("LeftBehind"), []
BUTTON, FIELD, TICK, COLOUR, LIST = range(5)


def use(control, tool="click", **how): return lambda: (tool, {"x": spots[2 * control], "y": spots[2 * control + 1], **how})
def arrive():
    """Opening Clanker showed the first desktop, so back to the window's own."""
    osa('tell application "System Events" to set frontmost of process "LeftBehind" to true'); time.sleep(2.5); return "wait", {"seconds": 1}
def leave(): subprocess.run(["open", "-a", "Finder", "/"]); time.sleep(2.5); return "wait", {"seconds": 1}


model = Script({"press count twice": [arrive, use(BUTTON), leave, use(BUTTON), use(FIELD, "type", text="from afar"), use(TICK),
                                    use(COLOUR, option="Green"), use(LIST, "scroll", direction="down")]})


def one_round(r):
    left = subprocess.Popen([APP, str(FILE)], stdout=subprocess.PIPE, text=True)
    try:
        spots[:] = map(float, left.stdout.readline().split()); time.sleep(1)
        open_app(TMP); until(10, lambda: front() == ID); time.sleep(3.5)
        if front() != ID: raise SystemExit(f"stopped, typed nothing: {front()} is in front")
        begun = len(model.log); keys("Press count twice"); time.sleep(.3); key(36)
        until(30, lambda: model.seen(begun, "end")); time.sleep(1); got = FILE.read_text()
        if not got.startswith(("1", "2")): shot(f"desktops {r} never began"); return None, f"the first press never landed: {got!r} " + told(begun)
        ok = got == "2|from afar|true|Red|true" and "picking from a pop-up can't reach" in told(begun)
        if not ok: shot(f"desktops {r}")
        return ok, f"{got!r} " + ("" if ok else told(begun))
    finally: quit_app(); left.kill(); time.sleep(1.5)


def told(begun): return " > ".join(w[:200] for _, w in model.log[begun:] if w.startswith("answer"))


try:
    for _ in range(4):   # macOS asks about each new build
        one_round(-1)
        if not allow(): break
    for r in range(ROUNDS):
        ok, what = one_round(r); print(r, "ok" if ok else "MISSED", what, flush=True); record("other desktop", bool(ok))
finally:
    for f in (TMP / "Library/Logs/ComputahLive").glob("*.log"): shutil.copy(f, HERE.parent / ".build/check")

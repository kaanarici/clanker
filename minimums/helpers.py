#!/usr/bin/env python3
"""Two helpers fill in two apps at once while someone types in a third, against a scripted model.

  minimums/helpers.py build/Clanker.app [rounds] [seconds between letters]

The helpers have to finish. The person must not lose the front, a letter or the pointer.
"""
import json, os, subprocess, sys, time
from model import Script
from rig import HERE, ID, TMP, allow, front, helper, key, keys, open_app, osa, quit_app, record, shot, until

if not os.environ.get("GITHUB_ACTIONS"): sys.exit("only on GitHub's machines")
ROUNDS, PACE, PAD = int(sys.argv[2]) if len(sys.argv) > 2 else 4, float(sys.argv[3]) if len(sys.argv) > 3 else .03, helper("Pad")
settings = TMP / "Library/Application Support/ComputahLive"; settings.mkdir(parents=True)
(settings / "preferences.json").write_text(json.dumps({**json.loads((HERE / "preferences.json").read_text()), "enableHelpers": True}))
TYPED, spots = "the quick brown fox jumps over the lazy dog and then it runs back again while two helpers fill in what they were asked to", {}


def type_out(words, pace):
    """Letter by letter. Nobody keeps up 30 ms a letter, about 400 words a minute, but two keys in a row do come that close."""
    for word in words.split(" "):
        osa(f'tell application "System Events"\nrepeat with letter in characters of "{word} "\nkeystroke letter\ndelay {pace}\nend repeat\nend tell')


def work(side):
    def do(tool, what, **how): return lambda: (tool, {"x": spots[side][2 * what], "y": spots[side][2 * what + 1], **how})
    turn = lambda n: [do("click", 0), do("type", 1, text=f"{side} {n} "), do("click", 0)]
    return [*turn(1), *turn(2), *turn(3), ("ink", {"strokes": [{"shape": "label", "points": [[.8, .9]], "text": "All set"}]})]


model = Script({"helper update": [], "split this up": [("spawn_helper", {"name": "Left", "task": "Fill in the left pad"}), ("spawn_helper", {"name": "Right", "task": "Fill in the right pad"})],
                "fill in the left pad": work("left"), "fill in the right pad": work("right")})


def one_round(r):
    files = {side: TMP / f"{side}.txt" for side in ("left", "right", "mine")}
    pads = {side: subprocess.Popen([PAD, f"{side} pad", *map(str, at), str(files[side])], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
            for side, at in (("left", (40, 150)), ("right", (380, 150)), ("mine", (200, 430)))}
    try:
        for side, pad in pads.items(): spots[side] = [float(n) for n in pad.stdout.readline().split()]
        time.sleep(1); open_app(TMP); until(10, lambda: front() == ID); time.sleep(3.5)
        if front() != ID: raise SystemExit(f"stopped, typed nothing: {front()} is in front")
        begun = len(model.log); keys("Split this up"); time.sleep(.3); key(36)
        until(5, lambda: model.seen(begun, "asks spawn_helper"))
        osa(f'tell application "System Events" to set frontmost of (first process whose unix id is {pads["mine"].pid}) to true'); time.sleep(.3)
        pads["mine"].stdin.write("start\n"); time.sleep(.1)
        type_out(TYPED, PACE)
        done = until(25, lambda: all(files[s].read_text().startswith(f"6|{s} 1 {s} 2 {s} 3 |") for s in ("left", "right"))) is not None
        time.sleep(1); got = {s: files[s].read_text() for s in files}
        _, text, lost, moved = got["mine"].split("|")
        kept = text.strip() == TYPED and lost == "0" and moved == "0"
        if not (done and kept):
            shot(f"helpers {r}")
            for side, f in files.items(): (HERE.parent / f".build/check/helpers-{r}-{side}.log").write_text(f.with_name(f.name + ".log").read_text())
        said = " > ".join(w[:170] for _, w in model.log[begun:] if w.startswith("answer") and '"ok":false' in w)
        if not kept:   # does this machine lose letters with nobody around?
            osa('tell application "System Events" to keystroke "a" using command down'); type_out(TYPED, PACE); time.sleep(1)
            said = f"[typed alone: {files['mine'].read_text()}] {said}"
        return done, kept, f"{got} {said}"
    finally:
        quit_app(); [p.kill() for p in pads.values()]; time.sleep(1)


try:
    for _ in range(4):   # macOS asks about each new build
        one_round(-1)
        if not allow(): break
    for r in range(ROUNDS):
        done, kept, what = one_round(r); record("helpers finish", done); record("person undisturbed", kept)
        print(r, "helpers", "ok" if done else "MISSED", "| person", "ok" if kept else "MISSED", what, flush=True)
finally:
    for f in (TMP / "Library/Logs/ComputahLive").glob("*.log"): (HERE.parent / ".build/check" / f.name).write_bytes(f.read_bytes())

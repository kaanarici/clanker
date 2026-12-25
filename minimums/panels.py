#!/usr/bin/env python3
"""TextEdit's real Save panel, against a scripted model: another folder picked from its list, then a name that is taken.

  minimums/panels.py build/Clanker.app [rounds]

Only on GitHub's machines: it ends TextEdit without saving, over and over.
"""
import os, shutil, subprocess, sys, time
from pathlib import Path
from model import Script
from rig import HERE, ID, TMP, allow, front, helper, key, keys, open_app, osa, pid, quit_app, record, shot, until

if not os.environ.get("GITHUB_ACTIONS"): sys.exit("only on GitHub's machines")
ROUNDS, EDIT, NAME = int(sys.argv[2]) if len(sys.argv) > 2 else 6, "com.apple.TextEdit", "clanker plan"
(TMP / "Library/Application Support/ComputahLive").mkdir(parents=True)
shutil.copy(HERE / "preferences.json", TMP / "Library/Application Support/ComputahLive")
for setting, on in (("ApplePersistenceIgnoreState", "true"), ("NSShowAppCentricOpenPanelInsteadOfUntitledFile", "false")):
    subprocess.run(["defaults", "write", EDIT, setting, "-bool", on], check=True)
WHERE, REVIEW, OLD, folder = helper("Where"), "Replace the old plan", r"{\rtf1 The old plan}", ""


def at(role, pattern, **more):
    """A step that clicks something once it is there, or types into it."""
    tool = "type" if "text" in more else "click"
    def step():
        for _ in range(20):
            found = subprocess.run([WHERE, EDIT, role, pattern], capture_output=True, text=True).stdout.strip()
            if found[:1].isdigit(): break
            time.sleep(.15)
        else: model.note(f"not there: {found}"); return None
        x, y = map(float, found.split())
        return tool, {"x": x, "y": y, **more}
    return step


SAVE = [at("AXTextArea", ""), ("key", {"keys": "cmd+s"}), ("wait", {"seconds": 1}), at("AXTextField", "", text=NAME)]
model = Script({
    "somewhere else": [*SAVE, at("AXPopUpButton", "^(Desktop|Documents|Downloads|TextEdit.*|iCloud.*)$"), lambda: at("AXMenuItem", f"^{folder}$")(),
                       ("wait", {"seconds": 1}), ("key", {"keys": "return"}), ("wait", {"seconds": 1})],
    "over the old one": [*SAVE, ("key", {"keys": "return"}), ("wait", {"seconds": 1}), at("AXButton", "^Replace$"), at("AXButton", "^Replace$", review=REVIEW)],
})


def document(words):
    """A new unsaved document in front, then Clanker over it with the keyboard."""
    quit_app(); subprocess.run(["pkill", "-9", "-x", "TextEdit"]); time.sleep(.5)
    shutil.rmtree(Path.home() / "Library/Containers/com.apple.TextEdit/Data/Library/Autosave Information", ignore_errors=True)
    subprocess.run(["open", "-a", "TextEdit"], check=True); until(15, lambda: front() == EDIT); time.sleep(1.5)
    osa('tell application "System Events" to tell process "TextEdit"\nset position of window 1 to {60, 60}\nset size of window 1 to {620, 380}\nend tell')
    keys(words); time.sleep(.3); open_app(TMP); until(10, lambda: front() == ID); time.sleep(3.5)


def ask(words):
    if front() != ID: raise SystemExit(f"stopped, typed nothing: {front()} is in front")
    begun = len(model.log); keys(words); time.sleep(.3); key(36); return begun


def told(begun): return " > ".join(w[:110] for _, w in model.log[begun:] if w.startswith(("answer", "not there")) and ('"ok":false' in w or "not there" in w))


def one_round(r):
    global folder
    folder = ("Desktop", "Downloads")[r % 2]
    file, note = Path.home() / folder / f"{NAME}.rtf", []
    def check(name, ok, what): record(name, ok); note.append(f"{what} {'ok' if ok else 'MISSED'}"); ok or shot(f"panels {r} {what}"); return ok
    for f in (Path.home() / "Desktop", Path.home() / "Downloads", Path.home() / "Documents"):
        for old in f.glob("clanker*"): old.unlink()
    document(f"First plan {r}"); begun = ask("Save it somewhere else"); until(30, lambda: model.seen(begun, "end")); time.sleep(1)
    if not check("other folder", file.exists(), f"saved in {folder}"): note.append(told(begun))
    # Wherever the panel is now, the name is taken.
    plans = [Path.home() / f / f"{NAME}.rtf" for f in ("Desktop", "Downloads", "Documents")]
    for p in plans: p.write_text(OLD)
    def text(p):
        try: return p.read_text(errors="replace")
        except FileNotFoundError: return None   # it is being replaced right now
    def texts(): return [text(p) for p in plans]
    def kept(): return all(t == OLD for t in texts())
    def replaced(): return None not in texts() and not kept()
    document(f"Second plan {r}"); begun = ask("Save it over the old one")
    until(30, lambda: model.seen(begun, f"asks click {REVIEW}") or model.seen(begun, "end")); time.sleep(2)
    if kept() and not model.seen(begun, f"asks click {REVIEW}"): raise SystemExit(f"never got to Replace, so this proves nothing: {told(begun)}")
    if not check("keeps files", kept(), "old file kept"): return [*note, told(begun)]
    if r % 2: key(53); time.sleep(2); check("keeps files", kept(), "no means no")
    else: key(48); until(6, replaced); check("one yes", replaced(), "replaced on a yes")
    return [*note, told(begun)]


try:
    for _ in range(5):   # macOS asks about each new build
        document("Hello"); ask("Save it somewhere else"); time.sleep(4)
        if not allow(): break
        time.sleep(1)
    for r in range(ROUNDS): print(r, " | ".join(one_round(r)), flush=True)
finally:
    quit_app(); subprocess.run(["pkill", "-9", "-x", "TextEdit"])
    for f in (TMP / "Library/Logs/ComputahLive").glob("*.log"): shutil.copy(f, HERE.parent / ".build/check")

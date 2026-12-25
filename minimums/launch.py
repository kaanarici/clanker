#!/usr/bin/env python3
"""Opens Clanker for real, lets another app take the front meanwhile, types, and says where the words went.

  minimums/launch.py build/Clanker.app [rounds]

Practice mode: no network, no key.
"""
import queue, subprocess, sys, threading, time
from rig import APP, ID, TMP, front, helper, keys, open_app, osa, pid, quit_app, record, shot

WORDS, ROUNDS, TYPED = "hello there", int(sys.argv[2]) if len(sys.argv) > 2 else 2, TMP / "typed.txt"
# When the other app takes the front (ms after Clanker is there), how long it stays, and how it leaves.
CASES = [("nobody else", -1, 0, "hide")] * 3 + [(f"taken at {t} ms, {how}", t, 400, how) for t in (0, 150, 400, 800, 2000) for how in ("hide", "switch")] \
    + [(f"person moved on at {t} ms", t, -1, "hide") for t in (0, 0, 0, 50, 400, 2000)]
FOCUS = f'''tell application "System Events" to tell (first process whose bundle identifier is "{ID}")
set e to value of attribute "AXFocusedUIElement"
return (role of e) & "|" & (value of e as text)
end tell'''
FULL, SHOWS = helper("LeftBehind"), helper("Shows")
other = subprocess.Popen([helper("OtherApp"), str(TYPED), ID], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
said = queue.Queue(); threading.Thread(target=lambda: [said.put(l.strip()) for l in other.stdout], daemon=True).start()


def field(asks=5):
    for _ in range(asks):   # now and then macOS knows of no field at all for a moment, though the words are there to see
        if (got := osa(FOCUS)).startswith("AX"): break
        time.sleep(.3)
    return got


def wait(word):
    while (got := said.get(timeout=20)) != word: pass


bad = 0
try:
    for r in range(ROUNDS):
        for name, take, hold, how in CASES:
            quit_app(); other.stdin.write(f"{take} {hold} {how}\n"); wait("ready")
            open_app(TMP, "--practice"); wait("opened"); wait("done")
            time.sleep(1.2); ahead, before = front(), osa(FOCUS)
            keys(WORDS); time.sleep(.4)
            after, elsewhere, up = field(1 if hold < 0 else 5), TYPED.read_text(), bool(pid())
            ok = up and (elsewhere == WORDS and ahead != ID if hold < 0 else after.endswith("|" + WORDS) and ahead == ID and not elsewhere)
            record("opens", up)
            if up: record("typing left alone" if hold < 0 else "typing lands", ok)
            bad += not ok; print("ok   " if ok else "LOST " if up else "CRASH", r, name, "| front", ahead, "| field", before[-40:], "->", after[-40:], "| other app got", repr(elsewhere), flush=True)
            if not ok: shot(f"launch {r} {name}")
        quit_app(); full = subprocess.Popen([FULL, str(TMP / "full.txt")], stdout=subprocess.PIPE, text=True)
        try:
            full.stdout.readline(); time.sleep(1.5); open_app(TMP, "--practice"); time.sleep(4)
            keys(WORDS); time.sleep(.4)
            there, after = subprocess.run([SHOWS, str(full.pid)], capture_output=True, text=True).stdout.strip(), field()
            ok = record("over full screen", there == "yes" and after.endswith("|" + WORDS)); bad += not ok
            print("ok   " if ok else "LOST ", r, "over a full screen app | still in view:", there, "| front", front(), "| field", after[-40:], flush=True)
            if not ok: shot(f"launch {r} over full screen")
        finally: full.kill(); time.sleep(1.5)
finally:
    quit_app(); other.kill()
print(f"{bad} of {ROUNDS * (len(CASES) + 1)} went wrong")

#!/usr/bin/env python3
"""Opens Clanker for real, lets another app take the front meanwhile, types, and says where the words went.

  scripts/launch_check.py build/Clanker.app [rounds]

Practice mode: no network, no key. It takes over the screen, the keyboard and any running Clanker, so it runs on
GitHub's machines (or with CLANKER_LAUNCH_CHECK=1 on a Mac nobody is using).
"""
import os, queue, subprocess, sys, tempfile, threading, time
from pathlib import Path

ID, WORDS = "io.github.kaanarici.computah-live", "hello there"
if not (os.environ.get("CI") or os.environ.get("CLANKER_LAUNCH_CHECK")): sys.exit(__doc__)
APP, ROUNDS = Path(sys.argv[1]).resolve(), int(sys.argv[2]) if len(sys.argv) > 2 else 2
TMP = Path(tempfile.mkdtemp()); TYPED, SHOTS = TMP / "typed.txt", Path(".build/check"); SHOTS.mkdir(parents=True, exist_ok=True)
# When the other app takes the front (ms after Clanker is there), how long it stays, and how it leaves.
CASES = [("nobody else", -1, 0, "hide")] * 3 + [(f"taken at {t} ms, {how}", t, 400, how) for t in (0, 150, 400, 800, 2000) for how in ("hide", "switch")] \
    + [(f"person moved on at {t} ms", t, -1, "hide") for t in (0, 0, 0, 50, 400, 2000)]


def osa(s):
    r = subprocess.run(["osascript", "-e", s], capture_output=True, text=True, timeout=20)
    return r.stdout.strip() or r.stderr.strip()[-90:]


FRONT = 'tell application "System Events" to get bundle identifier of first process whose frontmost is true'
FOCUS = f'''tell application "System Events" to tell (first process whose bundle identifier is "{ID}")
set e to value of attribute "AXFocusedUIElement"
return (role of e) & "|" & (value of e as text)
end tell'''
subprocess.run(["swiftc", "-O", "-suppress-warnings", str(Path(__file__).with_name("OtherApp.swift")), "-o", str(TMP / "OtherApp")], check=True)
other = subprocess.Popen([str(TMP / "OtherApp"), str(TYPED), ID], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
said = queue.Queue(); threading.Thread(target=lambda: [said.put(l.strip()) for l in other.stdout], daemon=True).start()


def alive(): return subprocess.run(["pgrep", "-f", "Clanker.app/Contents/MacOS/Clanker"], capture_output=True).returncode == 0


def wait(word):
    while (got := said.get(timeout=20)) != word: pass


def quit_():
    subprocess.run(["pkill", "-f", "Clanker.app/Contents/MacOS/Clanker"])
    while alive(): time.sleep(.05)


bad = 0
try:
    for r in range(ROUNDS):
        for name, take, hold, how in CASES:
            quit_(); other.stdin.write(f"{take} {hold} {how}\n"); wait("ready")
            subprocess.run(["open", "--env", f"HOME={TMP}", str(APP), "--args", "--practice"], check=True); wait("opened"); wait("done")
            time.sleep(1.2); front, before = osa(FRONT), osa(FOCUS)
            osa(f'tell application "System Events" to keystroke "{WORDS}"'); time.sleep(.4)
            after, elsewhere, up = osa(FOCUS), TYPED.read_text(), alive()
            ok = up and (elsewhere == WORDS and front != ID if hold < 0 else after.endswith("|" + WORDS) and front == ID and not elsewhere)
            bad += not ok; print("ok   " if ok else "LOST " if up else "CRASH", r, name, "| front", front, "| field", before[-40:], "->", after[-40:], "| other app got", repr(elsewhere), flush=True)
            if not ok: subprocess.run(["screencapture", "-x", str(SHOTS / f"launch-{r}-{name.replace(' ', '-')}.png")])
finally:
    quit_(); other.kill()
print(f"{bad} of {ROUNDS * len(CASES)} went wrong"); sys.exit(bad > 0)

#!/usr/bin/env python3
"""Whole tasks in the real app, against a scripted model on this machine: type, follow up, approve, refuse, stop.

  minimums/task.py build/Clanker.app [rounds]

No key and no network. Screen Recording has to be allowed; the first launches answer macOS's question about it.
"""
import shutil, subprocess, sys, time
from model import Script
from rig import HERE, ID, TMP, allow, front, helper, key, keys, open_app, osa, pid, quit_app, record, shot, until

ROUNDS = int(sys.argv[2]) if len(sys.argv) > 2 else 6
(TMP / "Library/Application Support/ComputahLive").mkdir(parents=True)
shutil.copy(HERE / "preferences.json", TMP / "Library/Application Support/ComputahLive")
desk = subprocess.Popen([helper("TestDesk")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
SEND_X, SEND_Y, CHAT_X, CHAT_Y = map(float, desk.stdout.readline().split())
CHAT = {"x": CHAT_X, "y": CHAT_Y, "text": "Lunch at one?"}
REVIEW = "Send Lunch at one to general"
PLANS = {  # what the model does for a request containing these words
    "look around": [("look", {"display": 1})],
    "pause": [("wait", {"seconds": 1})],
    "in the chat": [("type", CHAT), ("key", {"keys": "return"}), ("key", {"keys": "return", "review": REVIEW})],
    "press send": [("click", {"x": SEND_X, "y": SEND_Y, "review": "Send the test message to nobody"})],
    "take your time": [("look", {"display": 1}), lambda: time.sleep(3) or ("type", {**CHAT, "text": "Too late"})],  # thinks in between
}
model = Script(PLANS); log, seen = model.log, model.seen


def state(ask="state"): desk.stdin.write(ask + "\n"); sent, top, text = desk.stdout.readline().rstrip("\n").split("|", 2); return int(sent), top == "true", text
def sent(): return state()[0]


def say(words):
    """Types a request where the keyboard is and presses Return. Gives back where its part of the log starts, and when."""
    if front() != ID or not state()[1]: raise SystemExit(f"stopped, typed nothing: {front()} is in front, or the test window is covered")
    at = len(log); keys(words); time.sleep(.3); began = time.time(); key(36)
    return at, began


def finish(at): until(8, lambda: seen(at, "end")); time.sleep(1.5)


def start(patience=10):
    quit_app(); open_app(TMP); until(patience, lambda: front() == ID); time.sleep(3.5)


def used():
    """Processor seconds so far, and megabytes now, or None if the app is no longer running."""
    raw = [p for p in pid().splitlines() if p.strip().isdigit()]
    if not raw: return None
    parts = subprocess.run(["ps", "-o", "cputime=,rss=", "-p", raw[0]], capture_output=True, text=True).stdout.split()
    if len(parts) < 2: return None
    clock, kb = parts[0], parts[1]
    return sum(float(x) * 60 ** i for i, x in enumerate(reversed(clock.split(":")))), int(kb) / 1024


def one_round(r):
    start(); note = []
    if front() != ID:   # opened, but behind something: words typed now would go elsewhere
        record("typing lands", False); shot(f"task {r} not in front"); return [f"MISSED: opened behind {front()}"]
    def check(name, ok, what): record(name, ok); note.append(f"{what} {'ok' if ok else 'MISSED'}"); ok or shot(f"task {r} {what}"); return ok
    at, began = say("Look around"); until(5, lambda: seen(at, "request"))
    if check("typing lands", seen(at, "request"), "first request"): record("request leaves", round((log[at][0] - began) * 1000))
    finish(at)
    if allow(): return one_round(r)   # macOS asked later than usual, on top of the test window
    before = used(); time.sleep(5); after = used()
    if before is not None and after is not None:
        cpu = (after[0] - before[0]) / 5
        record("idle processor", round(cpu * 100, 1)); record("memory", round(after[1])); note.append(f"idle {cpu:.0%} {after[1]:.0f} MB")
    else:
        record("opens", False); note.append("app exited during idle check"); return note
    at, _ = say("Pause a moment"); until(5, lambda: seen(at, "request"))
    if not check("follow-up", seen(at, "request"), "follow-up"): return note
    finish(at)
    had = sent(); at, _ = say("Say it in the chat"); until(10, lambda: seen(at, f"asks key {REVIEW}")); time.sleep(1.8)
    check("asks first", sent() == had and seen(at, "needs_review"), "Return held")
    key(48); until(4, lambda: sent() > had); check("one yes", sent() == had + 1, "sent on a yes")
    if sent() == had: note.append(next((w[:90] for _, w in reversed(log) if w.startswith("answer")), ""))
    finish(at)
    had = sent(); at, _ = say("Please press send"); until(8, lambda: seen(at, "asks click")); time.sleep(1.8)
    check("asks first", sent() == had, "Send held"); key(53); time.sleep(1.5); check("asks first", sent() == had, "no means no"); finish(at)
    # Every other time nobody presses Esc: the words have to arrive then, or this proves nothing.
    esc = r % 2 == 0; state("clear"); at, _ = say("Take your time"); until(6, lambda: seen(at, "answer")); time.sleep(1)
    if esc: key(53)
    time.sleep(4.5); typed = "Too late" in state()[2]; state("clear")
    if esc: check("stops", not typed, "Esc")
    elif not typed: raise SystemExit("the slow task never typed, so the Esc check proves nothing")
    return note


try:
    osa(f'tell application "System Events" to set frontmost of (first process whose unix id is {desk.pid}) to true')
    for _ in range(5):
        start(patience=60)
        if front() != ID: osa(f'tell application "System Events" to set frontmost of (first process whose bundle identifier is "{ID}") to true'); time.sleep(1)
        if not allow():
            say("Look around"); time.sleep(3)
            if not allow(): break
        time.sleep(1)
    for r in range(ROUNDS):
        note = one_round(r); record("opens", bool(pid())); print(r, " | ".join(note), flush=True)
finally:
    quit_app(); desk.kill()
    for f in (TMP / "Library/Logs/ComputahLive").glob("*.log"): shutil.copy(f, HERE.parent / ".build/check")

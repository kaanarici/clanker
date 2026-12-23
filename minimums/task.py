#!/usr/bin/env python3
"""Whole tasks in the real app, against a scripted model on this machine: type, follow up, approve, refuse, stop.

  minimums/task.py build/Clanker.app [rounds]

No key and no network. Screen Recording has to be allowed; the first launches answer macOS's question about it.
"""
import json, shutil, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from rig import HERE, ID, TMP, front, helper, key, keys, open_app, osa, pid, quit_app, record, shot, until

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
    "take your time": [("look", {"display": 1}), ("type", {**CHAT, "text": "Too late"})],  # thinks for three seconds in between
}
log = []  # (time, what the model was asked or told)


class Model(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b"{}")

    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        def words(m): return m["content"] if isinstance(m.get("content"), str) else " ".join(p.get("text", "") for p in m.get("content") or [])
        start = max(i for i, m in enumerate(messages) if m["role"] == "user" and any(k in words(m).lower() for k in PLANS))
        name = next(k for k in PLANS if k in words(messages[start]).lower())
        answers = [words(m) for m in messages[start:] if m["role"] == "tool"]
        log.append((time.time(), f"answer {answers[-1]}" if answers else "request"))
        if name == "take your time" and answers: time.sleep(3)
        if len(answers) < len(PLANS[name]):
            tool, args = PLANS[name][len(answers)]
            log.append((time.time(), f"asks {tool} {args.get('review', '')}"))
            delta = {"tool_calls": [{"index": 0, "id": f"c{time.time_ns()}", "type": "function", "function": {"name": tool, "arguments": json.dumps(args)}}]}
        else:
            delta = {"content": "OK"}; log.append((time.time(), "end"))
        try: self.stream(delta)
        except OSError: pass   # stopped by Esc, it no longer listens

    def stream(self, delta):
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for part in ({"choices": [{"delta": delta}]}, {"choices": [{"delta": {}, "finish_reason": "stop"}]}, None):
            self.wfile.write(b"data: " + (json.dumps(part).encode() if part else b"[DONE]") + b"\n\n")


threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", 8977), Model).serve_forever, daemon=True).start()


def state(ask="state"): desk.stdin.write(ask + "\n"); sent, top, text = desk.stdout.readline().rstrip("\n").split("|", 2); return int(sent), top == "true", text
def sent(): return state()[0]
def seen(at, what): return any(what in w for _, w in log[at:])


def say(words):
    """Types a request where the keyboard is and presses Return. Gives back where its part of the log starts, and when."""
    if front() != ID or not state()[1]: raise SystemExit(f"stopped, typed nothing: {front()} is in front, or the test window is covered")
    at = len(log); keys(words); time.sleep(.3); began = time.time(); key(36)
    return at, began


def finish(at): until(8, lambda: seen(at, "end")); time.sleep(1.5)


def start(patience=10):
    quit_app(); open_app(TMP); until(patience, lambda: front() == ID); time.sleep(3.5)


def allow():
    """macOS asks once for each new build whether it may see the screen."""
    return "button" in osa('tell application "System Events" to tell process "UserNotificationCenter" to click button "Allow" of window 1')


def used():
    """Processor seconds so far, and megabytes now."""
    clock, kb = subprocess.run(["ps", "-o", "cputime=,rss=", "-p", pid()], capture_output=True, text=True).stdout.split()
    return sum(float(x) * 60 ** i for i, x in enumerate(reversed(clock.split(":")))), int(kb) / 1024


def one_round(r):
    start(); note = []
    if front() != ID:   # opened, but behind something: words typed now would go elsewhere
        record("typing lands", False); shot(f"task {r} not in front"); return [f"MISSED: opened behind {front()}"]
    def check(name, ok, what): record(name, ok); note.append(f"{what} {'ok' if ok else 'MISSED'}"); ok or shot(f"task {r} {what}"); return ok
    at, began = say("Look around"); until(5, lambda: seen(at, "request"))
    if check("typing lands", seen(at, "request"), "first request"): record("request leaves", round((log[at][0] - began) * 1000))
    finish(at); before, _ = used(); time.sleep(5); after, mb = used()
    record("idle processor", round((after - before) / 5 * 100, 1)); record("memory", round(mb)); note.append(f"idle {(after - before) / 5:.0%} {mb:.0f} MB")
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

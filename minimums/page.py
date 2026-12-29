#!/usr/bin/env python3
"""Types into five kinds of web field in Chrome the way Clanker does, and asks the page what it was told.

  minimums/page.py build/Clanker.app
"""
import itertools, json, queue, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from rig import APP, HERE, TMP, record, results, shot

LONG = "Hi Sam, the train leaves at 9:40 from platform 3, so let's meet at 9:15 by the café. Bring the blue folder, please! 🚆 Görüşürüz."
CASES = [("short", "", None, "Hello there Sam", "Hello there Sam"), ("accents, emoji", "", None, "ş ğ 👍 ok", "ş ğ 👍 ok"), ("long", "", None, LONG, LONG),
         ("signs", "", None, 'say "it\'s" -- a...  b', 'say "it\'s" -- a...  b'), ("signs, one space", "", None, '"it\'s" -- a...', '"it\'s" -- a...'),
         ("adds to text", "Dear Sam,", "cmd+down", " hello", "Dear Sam, hello"), ("replaces text", "old words", "cmd+a", "new", "new")]
asks, answers = queue.Queue(), queue.Queue()


class Page(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, body, kind): self.send_response(200); self.send_header("Content-Type", kind); self.end_headers(); self.wfile.write(body)

    def do_GET(self):
        if self.path != "/ask": return self.reply((HERE / "page.html").read_bytes(), "text/html")
        try: ask = asks.get(timeout=5)
        except queue.Empty: ask = None
        self.reply(json.dumps(ask).encode(), "application/json")

    def do_POST(self): answers.put(json.loads(self.rfile.read(int(self.headers["Content-Length"])))); self.reply(b"", "text/plain")


def page(js): asks.put(js); return answers.get(timeout=30)


class Driver:
    def __init__(self):
        self.p = subprocess.Popen([str(APP / "Contents/Helpers/computah"), "--attended"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.n = 0

    def call(self, method, **params):
        self.n += 1; self.p.stdin.write(json.dumps({"request_id": str(self.n), "method": method, "params": params}) + "\n"); self.p.stdin.flush()
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError(f"computah driver exited unexpectedly (rc={self.p.poll()}) while waiting for {method}")
            r = json.loads(line)
            if r.get("request_id") == str(self.n): return r

    def work_in(self, title):
        self.w = next(w for w in self.call("windows")["result"] if title in w["title"] and w["on_screen"])
        lease = self.call("start", session_id="page", pid=self.w["pid"], window_id=self.w["window_id"], delivery_mode="background", reset_user_stop=True)["result"]
        self.lease = {"lease_id": lease["lease_id"], "generation": lease["generation"]}

    def go(self, mode):
        self.mode = mode
        if mode == "foreground": self.call("foreground", **self.lease, window_id=self.w["window_id"], reason="page check", max_duration_ms=5000)
        else: self.call("end_foreground", lease_id=self.lease["lease_id"])

    def act(self, **kind):
        for _ in range(30):   # while Chrome is stuck, as on a slow machine it can be, the driver says so and does nothing
            did = self.call("observe", **self.lease, window_id=self.w["window_id"], include_screenshot=False)
            if "result" in did:
                did = self.call("act", **self.lease, snapshot_id=did["result"]["snapshot_id"], delivery_mode=self.mode, kind=kind)
                result = did.get("result", {})
                if result.get("effect") != "refused" or not result["reason"].startswith("app_unresponsive"): break
            print("Chrome is stuck:", json.dumps(did)[:300], flush=True); time.sleep(.5)
        return did


server = ThreadingHTTPServer(("127.0.0.1", 0), Page); threading.Thread(target=server.serve_forever, daemon=True).start()
chrome = subprocess.Popen(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", f"--user-data-dir={TMP / 'chrome'}", "--no-first-run", "--no-default-browser-check",
                           "--use-mock-keychain", "--window-position=120,80", "--window-size=760,640", f"http://127.0.0.1:{server.server_port}/"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
driver, clean, right = Driver(), lambda s: s.replace("\xa0", " ").strip(), 0
try:
    page("1"); time.sleep(1.5); driver.work_in("editors ready")
    for mode, (what, before, chord, text, want) in itertools.product(("background", "foreground"), CASES):
        for field in ("rich", "area", "line", "box", *(["keys"] if what == "short" else [])):
            driver.go(mode)
            x, y = page(f"start('{field}', {json.dumps(before)})")
            clicked = driver.act(action="click", target={"kind": "point", "x": x, "y": y}); time.sleep(.12)
            moved = None
            if chord:
                moved = driver.act(action="press_key", chord="cmd+right" if (field, chord) == ("line", "cmd+down") else chord)
                time.sleep(.08)
            typed = driver.act(action="type_text", text=text)
            for _ in range(15):   # a slow page takes in long text for a while
                time.sleep(.2); heard, shown = map(clean, page(f"look('{field}')"))
                if heard == want: break
            ok = record("page hears", heard == want == shown); right += ok
            print("ok  " if ok else "LOST", mode, what, field, "" if ok else f"page heard {heard[:60]!r}, shows {shown[:60]!r}", flush=True)
            if not ok: shot(f"page {mode} {what} {field}"); print("the driver said:", json.dumps([clicked, moved, typed])[:2400], flush=True)
finally:
    for proc in (driver.p, chrome):
        proc.terminate()
        try: proc.wait(timeout=3)
        except subprocess.TimeoutExpired: proc.kill(); proc.wait(timeout=2)
print(f"{right} of {len(results)} right")

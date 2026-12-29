"""What the task suites share: a scratch Chrome, scratch files, and asking Clanker to do something.

Everything happens in windows these scripts open. Clanker is kept out of every other app (`--only-apps`), Chrome runs
in a profile of its own without accounts, and nothing is asked of Chrome through AppleScript: macOS would ask the person.
Needs an OpenAI key in Clanker, Google Chrome, Node, and a Mac nobody is using.
"""
import functools, http.server, json, os, re, subprocess, sys, threading, time, urllib.parse, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORK = Path("/tmp/clanker-tasks")
APPS = "google chrome,textedit,finder,calculator,preview,numbers,keynote,system settings"
WORK.mkdir(exist_ok=True)


def sh(*cmd, timeout=20):
    try:
        return subprocess.run([str(c) for c in cmd], capture_output=True, text=True, timeout=timeout).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


def locked(): return '"IOConsoleLocked" = Yes' in sh("ioreg", "-n", "Root", "-d1")


def script(text):
    # Keys and clicks would go to the password field.
    if locked(): sys.exit("The screen is locked, so nothing was done.")
    return sh("osascript", "-e", text)


def events(text): return script(f'tell application "System Events" to {text}')


class Ask:
    """One request to the real controller, driver and model. What came of it is for the caller to check."""

    def __init__(self, words, app, logs, name, minutes=1.0, approve=False, speak=False):
        if locked(): sys.exit("The screen is locked, so nothing was asked.")
        self.log = logs / f"{name}.txt"
        env = dict(os.environ, COMPUTAH_BINARY=str(app / "Contents/Helpers/computah"), COMPUTAH_LIVE_LOG=str(logs / "live.log"))
        cap = float(os.environ.get("CLANKER_TASK_CAP_USD", "20"))
        if not 0 < cap <= 20: sys.exit("Task cap must be above zero and at most $20.")
        ledger = logs / "budget.json"
        before = json.loads(ledger.read_text())["spent_usd"] if ledger.exists() else 0
        if not 0 <= before < cap: sys.exit(f"Stopped before {name}: shared task budget exhausted.")
        speed = os.environ.get("CLANKER_TASK_SPEED", "fast")
        if speed not in ("default", "fast"): sys.exit("Choose default or fast for CLANKER_TASK_SPEED.")
        cmd = [ROOT / ".build/release/clanker-probe", "--preset", "terra", "--speed", speed, "--live", "--transcriber", "gptLiveTranscribe",
               "--budget-file", ledger, "--cap", cap, "--max-steps", "60", "--minutes", minutes, "--log-file", self.log,
               "--only-apps", APPS, *(["--approve"] if approve else []), *(["--speak"] if speak else []), "--probe-window", "frontmost", words]
        run = subprocess.Popen([str(c) for c in cmd], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
        stop = threading.Timer(minutes * 60 + 50, run.kill)
        stop.start()
        self.out, self.began = "", time.time()
        for line in run.stdout:
            self.out += line
            if "task_start" in line: self.began = time.time()
        run.wait(); stop.cancel()
        # Nothing after this would reach the model, and a suite of empty runs looks like a bad score.
        if "spend_limit_exceeded" in self.out or "insufficient_quota" in self.out: sys.exit(f"Stopped at {name}: the key has reached its spending limit. Go on with --resume once it is raised.")
        if "BUDGET GUARD: shared" in self.out: sys.exit(f"Stopped at {name}: shared task budget exhausted.")
        if "CLANKER_TASK_CAP_USD" in os.environ:
            if "spent_total=" not in self.out or not ledger.exists():
                sys.exit(f"Stopped at {name}: no complete spending record. Check the probe log.")
            after = json.loads(ledger.read_text())["spent_usd"]
            if not before < after or abs(self._number(r"spent_total=\$([\d.]+)") - after) > 0.0001:
                sys.exit(f"Stopped at {name}: spending did not reconcile. Check the probe log.")
        # A run that never got an answer proves nothing, however things look afterwards.
        self.ran = run.returncode == 0 and "reply 1 " in self.out
        self.said = ("" if self.ran else f"DID NOT RUN (exit {run.returncode}) ") + " / ".join(re.findall(r"on screen: \w+ \S+ (.+)", self.out))
        self.seconds = round((self._number(r"([\d.]+) ms  task_end") - self._number(r"([\d.]+) ms  task_start")) / 1000, 1)
        self.replies, self.actions = int(self._number(r"replies=(\d+)")), int(self._number(r"receipts=(\d+)"))
        self.cost = self._number(r"spent_run=\$([\d.]+)")
        self.refused = [r for r in re.findall(r"refusal=(\w+)", self.out) if r != "none"]

    def _number(self, pattern): return float((re.search(pattern, self.out) or [0, 0])[1])


class Chrome:
    """Read and set up over Chrome's own debugging port; Clanker only ever sees the window."""
    TALK = """const [ws,...x]=process.argv.slice(1),w=new WebSocket(ws),out=[];let i=0;await new Promise(r=>w.onopen=r);
      const next=()=>i>=x.length?process.stdout.write(JSON.stringify(out),()=>process.exit()):w.send(JSON.stringify({id:++i,...JSON.parse(x[i-1])}));
      w.onmessage=m=>{const d=JSON.parse(m.data);if(d.id===i){out.push(d.result??d.error);next()}};next();setTimeout(()=>process.exit(3),9000)"""

    def __init__(self, port, zoom=1.0, frame=(60, 50, 1380, 900)):
        self.port, self.profile = port, WORK / f"chrome-{port}"
        if not self.tabs():
            settings = self.profile / "Default/Preferences"
            settings.parent.mkdir(parents=True, exist_ok=True)
            level = __import__("math").log(zoom) / __import__("math").log(1.2)
            settings.write_text(json.dumps({"partition": {"default_zoom_level": {"x": level}}, "credentials_enable_service": False}))
            x, y, width, height = frame
            sh("open", "-na", "Google Chrome", "--args", f"--user-data-dir={self.profile}", f"--remote-debugging-port={port}", "--remote-allow-origins=*",
               "--no-first-run", "--no-default-browser-check", "--disable-session-crashed-bubble", "--disable-features=Translate", "--lang=en-US",
               f"--window-position={x},{y}", f"--window-size={width},{height}", "about:blank")
            for _ in range(80):
                if self.tabs(): break
                time.sleep(0.25)

    def tabs(self):
        try:
            return [t for t in json.load(urllib.request.urlopen(f"http://127.0.0.1:{self.port}/json", timeout=3)) if t["type"] == "page"]
        except OSError:
            return []

    def talk(self, *calls):
        out = sh("node", "--input-type=module", "-e", self.TALK, "--", self.tabs()[0]["webSocketDebuggerUrl"], *map(json.dumps, calls))
        return json.loads(out) if out else [{}] * len(calls)

    def js(self, code):
        return self.talk({"method": "Runtime.evaluate", "params": {"expression": code, "returnByValue": True, "awaitPromise": True}})[0].get("result", {}).get("value")

    def go(self, url, wait=0.6):
        """In the same tab, the way the address bar does it, so Back has somewhere to go."""
        self.talk({"method": "Page.navigate", "params": {"url": url, "transitionType": "typed"}})
        time.sleep(wait)

    def fresh(self, url, wait=2.5):
        """One tab, nothing to go back to, in front."""
        old = [t["id"] for t in self.tabs()]
        urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{self.port}/json/new?{urllib.parse.quote(url, safe='')}", method="PUT"))
        for tab in old: urllib.request.urlopen(f"http://127.0.0.1:{self.port}/json/close/{tab}")
        time.sleep(wait)
        self.front()

    @property
    def pid(self): return sh("pgrep", "-f", f"MacOS/Google Chrome --user-data-dir={self.profile}").split("\n")[0]

    def front(self):
        events(f"set frontmost of (first process whose unix id is {self.pid}) to true")
        time.sleep(0.5)
        if events("get unix id of first process whose frontmost is true") != self.pid:
            sys.exit("Stopped: another app keeps the front, so somebody may be using this Mac.")

    def place(self, x, y, width, height):
        events(f'''tell (first process whose unix id is {self.pid})
            set value of attribute "AXFullScreen" of window 1 to false
            set value of attribute "AXMinimized" of window 1 to false
            delay 1.2
            set position of window 1 to {{{x}, {y}}}
            set size of window 1 to {{{width}, {height}}}
        end tell''')

    def picture(self, path):
        import base64
        shot = self.talk({"method": "Page.captureScreenshot", "params": {"format": "jpeg", "quality": 60}})[0].get("data")
        if shot: path.write_bytes(base64.b64decode(shot))

    def quit(self): sh("pkill", "-f", f"user-data-dir={self.profile}")


def serve(folder, port):
    """The folder's files on 127.0.0.1, for as long as this script runs."""
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *_): pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Quiet, directory=str(folder)))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{port}"


def record(suite, rows, right):
    """Notes how this very code did, for the release check. Only a whole suite on committed code counts."""
    sys.path.insert(0, str(ROOT / "minimums")); import minimums
    if subprocess.run(["git", "-C", ROOT, "diff", "--quiet", "HEAD", "--", *minimums.THINKS]).returncode: sys.exit("Commit first: a record is about committed code.")
    noted = json.loads(minimums.REAL.read_text()) if minimums.REAL.exists() else {}
    if noted.get("code") != minimums.code(): noted = {"code": minimums.code()}
    noted[suite] = {"day": time.strftime("%Y-%m-%d"), "right": sum(right), "of": len(rows), "missed": [r["task"] for r, ok in zip(rows, right) if not ok], "dollars": round(sum(r["cost"] for r in rows), 2)}
    minimums.REAL.write_text(json.dumps(noted, indent=1) + "\n")
    print(f"Recorded in {minimums.REAL.relative_to(ROOT)}")

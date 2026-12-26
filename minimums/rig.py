"""What the on-screen checks share: the real app, a helper app beside it, and a list of results for minimums.py."""
import atexit, json, os, shutil, signal, subprocess, sys, tempfile, time, uuid
from pathlib import Path

ID, HERE = "io.github.kaanarici.computah-live", Path(__file__).resolve().parent
if not (os.environ.get("CI") or os.environ.get("CLANKER_ON_SCREEN")):
    sys.exit("This takes over the screen, the keyboard and any running Clanker, so it runs on GitHub's machines\n"
             "(or with CLANKER_ON_SCREEN=1 on a Mac nobody is using).")
if '"IOConsoleLocked" = Yes' in subprocess.run(["ioreg", "-n", "Root", "-d1"], capture_output=True, text=True).stdout:
    sys.exit("The screen is locked: every key would go to the password field.")
APP, TMP = Path(sys.argv[1]).resolve(), Path(tempfile.mkdtemp())
SHOTS, RESULTS = HERE.parent / ".build/check", HERE.parent / ".build/minimums"
for d in (SHOTS, RESULTS): d.mkdir(parents=True, exist_ok=True)
results = []


@atexit.register
def save():
    (RESULTS / f"{Path(sys.argv[0]).stem}-{uuid.uuid4().hex[:8]}.json").write_text(json.dumps(results))
    shutil.rmtree(TMP, ignore_errors=True)


def record(name, value): results.append((name, value)); return value


def osa(s):
    r = subprocess.run(["osascript", "-e", s], capture_output=True, text=True, timeout=20)
    return r.stdout.strip() or r.stderr.strip()[-90:]


def front(): return osa('tell application "System Events" to get bundle identifier of first process whose frontmost is true')
def keys(words): osa(f'tell application "System Events" to keystroke "{words}"')
def key(code): osa(f'tell application "System Events" to key code {code}')
def allow():
    """macOS asks once for each new build whether it may see the screen."""
    return "button" in osa('tell application "System Events" to tell process "UserNotificationCenter" to click button "Allow" of window 1')


def shot(name): subprocess.run(["screencapture", "-x", str(SHOTS / f"{name.replace(' ', '-')}.png")])
def pid(): return subprocess.run(["pgrep", "-f", "Clanker.app/Contents/MacOS/Clanker"], capture_output=True, text=True).stdout.strip()


def quit_app():
    def pids(): return [int(p) for p in pid().splitlines() if p.strip().isdigit()]
    for p in pids():
        try: os.kill(p, signal.SIGTERM)
        except ProcessLookupError: pass
    deadline = time.time() + 5.0
    while (alive := pids()) and time.time() < deadline:
        time.sleep(.05)
    for p in alive:
        try: os.kill(p, signal.SIGKILL)
        except ProcessLookupError: pass
    while pids() and time.time() < deadline + 2.0:
        time.sleep(.05)


def open_app(home, *args): subprocess.run(["open", "--env", f"HOME={home}", str(APP), *(["--args", *args] if args else [])], check=True)


def until(seconds, done):
    began = time.time()
    while time.time() - began < seconds:
        if done(): return time.time() - began
        time.sleep(.03)


def helper(name):
    subprocess.run(["swiftc", "-O", "-suppress-warnings", str(HERE / f"{name}.swift"), "-o", str(TMP / name)], check=True)
    return str(TMP / name)

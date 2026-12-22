#!/usr/bin/env python3
"""End-to-end task suite: real app controller, GPT-6.1 Terra, the computah driver, real TextEdit/Safari/Finder.

Each task sets up scratch state, runs `clanker-probe --live --probe-window` (typed, or spoken through the
real VAD and transcriber with --speak), then checks the outcome from outside the agent: file contents, Safari's
page title (the practice page writes its state there) or the file system. Run under the screen lock:

  lockf ~/computah-live-program/screen.lock python3 bench/e2e/run.py --label before --n 3 --out bench/e2e/results/before.csv
"""
import argparse, csv, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
SCRATCH = Path("/tmp/cl-e2e")
PAGE = SCRATCH / "page.html"
SPEND_LOG = Path.home() / "computah-live-program/spend.log"
BUDGET = SCRATCH / "budget.json"
# Served over loopback: Safari asks before loading file:// pages.
PAGE_URL = "http://127.0.0.1:8765/page.html"


def osa(script):
    try:
        return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=15).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


def wait_for_clear_screen(limit=120):
    """Another process's password prompt covers the screen; a task can't fairly run under it."""
    for _ in range(limit):
        if osa('tell application "System Events" to count windows of process "SecurityAgent"') in ("", "0"):
            return True
        time.sleep(1)
    return False


# ---- TextEdit ---------------------------------------------------------------------------------------------
def te_setup(name, text):
    p = SCRATCH / f"{name}.txt"
    p.write_text(text)
    subprocess.run(["open", "-a", "TextEdit", str(p)], check=True)
    for _ in range(50):
        if osa(f'tell application "TextEdit" to exists document "{p.name}"') == "true":
            break
        time.sleep(0.1)
    osa(f'tell application "TextEdit" to activate')
    osa(f'tell application "TextEdit" to set bounds of (first window whose name starts with "{p.stem}") to {{200, 120, 1100, 800}}')
    return {"app": "TextEdit", "doc": p.name, "path": str(p)}


def te_text(ctx):
    return osa(f'tell application "TextEdit" to get text of document "{ctx["doc"]}"')


def te_cleanup(ctx):
    osa(f'tell application "TextEdit" to close (every document whose name is "{ctx["doc"]}") saving no')


# ---- Safari -----------------------------------------------------------------------------------------------
def sf_setup(url):
    wid = osa(f'''tell application "Safari"
        make new document with properties {{URL:"{url}"}}
        set bounds of front window to {{150, 60, 1250, 1000}}
        activate
        return id of front window
    end tell''')
    time.sleep(1.5)
    return {"app": "Safari", "wid": wid}


def sf_title(ctx):
    return osa(f'tell application "Safari" to get name of current tab of window id {ctx["wid"]}')


def sf_tabs(ctx):
    return osa(f'tell application "Safari" to get URL of every tab of window id {ctx["wid"]}')


def sf_cleanup(ctx):
    osa(f'tell application "Safari" to close window id {ctx["wid"]}')


def page_state(ctx):
    m = re.search(r"count=(-?\d+) checks=(\d+) pos=(\d+),(\d+) sent=(.*) hash=(\w*)", sf_title(ctx))
    if not m:
        return {}
    return {"count": int(m[1]), "checks": int(m[2]), "pos": (int(m[3]), int(m[4])), "sent": m[5], "hash": m[6]}


# ---- Finder -----------------------------------------------------------------------------------------------
FINDER = SCRATCH / "finder"


def fd_setup():
    shutil.rmtree(FINDER, ignore_errors=True)
    (FINDER / "Inbox").mkdir(parents=True)
    for i in range(1, 7):
        (FINDER / f"file{i:02d}.txt").write_text(f"file {i}\n")
    # Through LaunchServices and Accessibility: Finder's AppleScript can hang for minutes.
    subprocess.run(["open", str(FINDER)], check=True)
    time.sleep(1.0)
    osa('''tell application "System Events" to tell process "Finder"
        set frontmost to true
        set position of window "finder" to {200, 120}
        set size of window "finder" to {900, 640}
    end tell''')
    time.sleep(0.4)
    return {"app": "Finder"}


def fd_cleanup(ctx):
    osa('tell application "System Events" to tell process "Finder" to click (first button of (every window whose name is "finder") whose subrole is "AXCloseButton")')


# ---- Tasks: (id, spoken?, instruction, setup, check) -------------------------------------------------------
def norm(s):
    return re.sub(r"[\s.]+$", "", s.strip())


TASKS = [
    ("te-type", False, "In TextEdit, type: The quick brown fox jumps over the lazy dog.",
     lambda: te_setup("type", ""), lambda c: "quick brown fox jumps over the lazy dog" in te_text(c)),
    ("te-replace", True, "Replace all the text in the TextEdit document with Goodbye.",
     lambda: te_setup("replace", "hello world\nsecond line\n"), lambda c: norm(te_text(c)).lower() == "goodbye"),
    ("te-list", False, "In TextEdit, write three fruits, one per line.",
     lambda: te_setup("list", ""), lambda c: len([l for l in te_text(c).splitlines() if l.strip()]) >= 3),
    ("te-save", False, "Add a new line saying Approved at the end of the TextEdit document, then save it.",
     lambda: te_setup("save", "Draft notes\n"),
     lambda c: "Approved" in Path(c["path"]).read_text() and "Draft notes" in Path(c["path"]).read_text()),
    ("te-caps", False, "Change the text in the TextEdit document to all capital letters.",
     lambda: te_setup("caps", "make me loud"), lambda c: norm(te_text(c)) == "MAKE ME LOUD"),
    ("sf-url", False, "In Safari, go to example.com.",
     lambda: sf_setup(PAGE_URL), lambda c: "example.com" in sf_tabs(c)),
    ("sf-link", True, "On the practice page in Safari, click the Second chapter link.",
     lambda: sf_setup(PAGE_URL), lambda c: page_state(c).get("hash") == "two"),
    ("sf-plus", True, "On the practice page in Safari, click the plus button five times.",
     lambda: sf_setup(PAGE_URL), lambda c: page_state(c).get("count") == 5),
    ("sf-checks", False, "On the practice page in Safari, tick all four checkboxes.",
     lambda: sf_setup(PAGE_URL), lambda c: page_state(c).get("checks") == 4),
    ("sf-form", False, "On the practice page in Safari, fill in the sign-up form with name Ada Lovelace and city London, then submit it.",
     lambda: sf_setup(PAGE_URL), lambda c: page_state(c).get("sent") == "Ada Lovelace|London"),
    ("sf-grid", False, "On the practice page in Safari, move the green square to the bottom-right corner of the grid.",
     lambda: sf_setup(PAGE_URL), lambda c: page_state(c).get("pos") == (4, 4)),
    ("sf-tab", False, "In Safari, open a new tab and go to wikipedia.org.",
     lambda: sf_setup(PAGE_URL), lambda c: "wikipedia.org" in sf_tabs(c) and sf_tabs(c).count(",") >= 1),
    ("fd-folder", True, "In the Finder window, make a new folder named Reports.",
     fd_setup, lambda c: (FINDER / "Reports").is_dir()),
    ("fd-rename", False, "In the Finder window, rename file01.txt to alpha.txt.",
     fd_setup, lambda c: (FINDER / "alpha.txt").is_file() and not (FINDER / "file01.txt").exists()),
    ("fd-move", False, "In the Finder window, move file02.txt into the Inbox folder.",
     fd_setup, lambda c: (FINDER / "Inbox/file02.txt").is_file() and not (FINDER / "file02.txt").exists()),
]
CLEANUP = {"TextEdit": te_cleanup, "Safari": sf_cleanup, "Finder": fd_cleanup}


def run_probe(probe, instruction, spoken, cap, log_path, extra=()):
    cmd = [probe, "--preset", "terra", "--live", "--transcriber", "gptLiveTranscribe",
           "--budget-file", str(BUDGET), "--cap", str(cap), "--max-steps", "15", "--log-file", str(log_path),
           *extra, "--probe-window", "frontmost", instruction]
    if spoken:
        cmd.append("--speak")
    # Keep suite runs out of the user's own live.log.
    env = dict(os.environ, COMPUTAH_BINARY=os.environ.get("COMPUTAH_BINARY", "/tmp/cl-e2e-target/release-quick/computah"),
               COMPUTAH_LIVE_LOG=str(SCRATCH / "live.log"))
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=240, env=env).stdout
    def grab(pattern, default=None, cast=float):
        m = re.search(pattern, out)
        return cast(m[1]) if m else default
    start = grab(r"([\d.]+) ms  task_start")
    end = grab(r"([\d.]+) ms  task_end")
    tools = [int(x) for x in re.findall(r"reply \d+ \(tools=(\d+)\)", out)]
    return {
        "replies": grab(r"summary: replies=(\d+)", 0, int),
        "actions": sum(tools),
        "multi_replies": sum(1 for t in tools if t > 1),
        "receipts": grab(r"receipts=(\d+)", 0, int),
        "receipts_ok": grab(r" ok=(\d+) spent_run", 0, int),
        "seconds": round((end - start) / 1000, 2) if start is not None and end is not None else "",
        "finished": "task_end finished=true" in out,
        "spent": grab(r"spent_run=\$([\d.]+)", 0.0),
        "heard": grab(r"heard: (.*)", "", str),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--n", type=int, default=3)
    ap.add_argument("--only", default="")
    ap.add_argument("--out", required=True)
    ap.add_argument("--cap", type=float, default=8.0, help="hard USD cap on the shared budget file")
    ap.add_argument("--probe", default=str(ROOT / ".build/debug/clanker-probe"))
    a = ap.parse_args()
    SCRATCH.mkdir(exist_ok=True)
    shutil.copy(HERE / "page.html", PAGE)
    server = subprocess.Popen([sys.executable, "-m", "http.server", "8765", "--bind", "127.0.0.1", "-d", str(SCRATCH)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(0.5)
    try:
        suite(a)
    finally:
        server.terminate()


def suite(a):
    tasks = [t for t in TASKS if not a.only or t[0] in a.only.split(",")]
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    new = not out.exists()
    logs = out.parent / "logs"
    logs.mkdir(exist_ok=True)
    with out.open("a", newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(["label", "task", "rep", "spoken", "passed", "finished", "replies", "actions", "multi_replies",
                        "receipts", "receipts_ok", "seconds", "spent", "heard"])
        for rep in range(1, a.n + 1):
            for tid, spoken, instruction, setup, check in tasks:
                spent_total = json.loads(BUDGET.read_text())["spent_usd"] if BUDGET.exists() else 0
                if spent_total >= a.cap:
                    print(f"STOP: budget {spent_total:.2f} >= cap {a.cap}")
                    return
                if not wait_for_clear_screen():
                    print("STOP: a password prompt has covered the screen for 2 minutes")
                    return
                ctx = setup()
                r = run_probe(a.probe, instruction, spoken, a.cap, logs / f"{a.label}-{tid}-{rep}.log")
                time.sleep(0.6)
                try:
                    passed = bool(check(ctx))
                except Exception as e:  # a failed check is a failed task
                    print("check error", e)
                    passed = False
                CLEANUP[ctx["app"]](ctx)
                row = [a.label, tid, rep, spoken, passed, r["finished"], r["replies"], r["actions"], r["multi_replies"],
                       r["receipts"], r["receipts_ok"], r["seconds"], r["spent"], r["heard"]]
                w.writerow(row)
                f.flush()
                with SPEND_LOG.open("a") as s:
                    s.write(f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} e2e {a.label} {tid}#{rep} ${r['spent']:.4f}\n")
                print(*row, sep="\t", flush=True)


if __name__ == "__main__":
    main()

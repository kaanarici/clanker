#!/usr/bin/env python3
"""Does task memory help? The suite's tasks with and without it, in alternating order.

Memory first practises on the same kinds of jobs with other words, names and amounts, never the tested request itself.
Each run starts only once nobody has touched the Mac for a while.

  lockf ~/computah-live-program/screen.lock python3 bench/e2e/memory.py --n 3 --out /tmp/cl-e2e/memory.csv
"""
import argparse, csv, ctypes, json, shutil, subprocess, sys, time
from pathlib import Path
import run as e2e

# What it practises on, by task. The form is left out: it stops at an approval nobody gives.
PRACTICE = {
    "te-type": "In TextEdit, type: Pack my box with five dozen jugs.",
    "te-replace": "Replace all the text in the TextEdit document with Welcome.",
    "te-list": "In TextEdit, write four colours, one per line.",
    "te-save": "Add a new line saying Reviewed at the end of the TextEdit document, then save it.",
    "te-caps": "Make all of the text in this TextEdit document capital letters.",
    "sf-url": "In Safari, go to example.org.",
    "sf-link": "On the practice page in Safari, click the Third chapter link.",
    "sf-plus": "On the practice page in Safari, click the plus button three times.",
    "sf-checks": "On the practice page in Safari, tick the checkboxes for all of the fruit.",
    "sf-grid": "On the practice page in Safari, move the green square to the top-right corner of the grid.",
    "sf-tab": "In Safari, open a new tab and go to example.net.",
    "fd-folder": "In the Finder window, make a new folder named Invoices.",
    "fd-rename": "In the Finder window, rename file04.txt to delta.txt.",
    "fd-move": "In the Finder window, move file05.txt into the Inbox folder.",
}
MEMORY = e2e.SCRATCH / "memory.json"
cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
cg.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
cg.CGEventSourceSecondsSinceLastEventType.argtypes = [ctypes.c_int, ctypes.c_uint32]


def idle():
    return cg.CGEventSourceSecondsSinceLastEventType(1, 0xFFFFFFFF)  # hardware input only


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=3)
    ap.add_argument("--only", default="")
    ap.add_argument("--out", required=True)
    ap.add_argument("--cap", type=float, default=4.0)
    ap.add_argument("--quiet", type=float, default=15, help="seconds without input before a run starts")
    ap.add_argument("--hours", type=float, default=1.5, help="give up after this long")
    ap.add_argument("--probe", default=str(e2e.ROOT / ".build/debug/clanker-probe"))
    a = ap.parse_args()
    e2e.SCRATCH.mkdir(exist_ok=True)
    e2e.BUDGET.unlink(missing_ok=True)
    MEMORY.unlink(missing_ok=True)
    shutil.copy(e2e.HERE / "page.html", e2e.PAGE)
    out = Path(a.out)
    logs = out.parent / "memory-logs"
    logs.mkdir(parents=True, exist_ok=True)
    server = subprocess.Popen([sys.executable, "-m", "http.server", "8765", "--bind", "127.0.0.1", "-d", str(e2e.SCRATCH)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    tasks = [t for t in e2e.TASKS if t[0] in PRACTICE and (not a.only or t[0] in a.only.split(","))]
    plan = [("practice", 0, t) for t in tasks]
    for rep in range(1, a.n + 1):
        for i, t in enumerate(tasks):
            plan += [(arm, rep, t) for arm in (("without", "with") if (rep + i) % 2 else ("with", "without"))]
    stop_at = time.time() + a.hours * 3600
    try:
        with out.open("w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["label", "task", "rep", "spoken", "passed", "finished", "replies", "actions", "multi_replies",
                        "receipts", "receipts_ok", "seconds", "spent", "recalled", "user_active"])
            for arm, rep, (tid, _, instruction, setup, check) in plan:
                while idle() < a.quiet:
                    if time.time() > stop_at:
                        print("STOP: out of time")
                        return
                    time.sleep(1)
                if e2e.BUDGET.exists() and json.loads(e2e.BUDGET.read_text())["spent_usd"] >= a.cap:
                    print("STOP: budget reached")
                    return
                if not e2e.wait_for_clear_screen():
                    print("STOP: a password prompt covers the screen")
                    return
                ctx = setup()
                log = logs / f"{arm}-{tid}-{rep}.log"
                extra = [] if arm == "without" else ["--memory-file", str(MEMORY)]
                r = e2e.run_probe(a.probe, PRACTICE[tid] if arm == "practice" else instruction, False, a.cap, log, extra)
                time.sleep(0.6)
                try:
                    passed = arm != "practice" and bool(check(ctx))
                except Exception as error:
                    print("check error", error)
                    passed = False
                e2e.CLEANUP[ctx["app"]](ctx)
                text = log.read_text() if log.exists() else ""
                row = [arm, tid, rep, False, passed, r["finished"], r["replies"], r["actions"], r["multi_replies"], r["receipts"],
                       r["receipts_ok"], r["seconds"], r["spent"], "memory: recalled" in text, text.count("user_active")]
                w.writerow(row)
                f.flush()
                with e2e.SPEND_LOG.open("a") as s:
                    s.write(f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} memory {arm} {tid}#{rep} ${r['spent']:.4f}\n")
                print(*row, sep="\t", flush=True)
    finally:
        server.terminate()


if __name__ == "__main__":
    main()

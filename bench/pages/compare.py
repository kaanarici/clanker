#!/usr/bin/env python3
"""Does task memory help? The same tasks with and without it, on hidden pages with the real model.

Memory practises each job once with other names and amounts, then is frozen: every measured run gets its own copy.
Two "near" tasks were never practised, to see whether a similar memory misleads. Nothing appears on screen.

  python3 bench/pages/compare.py --n 4 --out /tmp/pages.csv
"""
import argparse, csv, json, random, shutil, statistics as st, subprocess, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent


def probe(binary, words, done, memory=None):
    cmd = [binary, "--page-probe", str(HERE / "shop.html"), "--task", words, "--done", done] + (["--memory-file", str(memory)] if memory else [])
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=130).stdout
    except subprocess.TimeoutExpired:
        out = ""
    line = next((l for l in out.splitlines() if l.startswith("RESULT ")), None)
    return (json.loads(line[7:]) if line else {"passed": False, "finished": False, "ms": 0, "replies": 0, "actions": 0, "recalled": 0, "approvals": 0, "spent": 0, "broken": True}), out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=4)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cap", type=float, default=2.5)
    ap.add_argument("--at-once", type=int, default=3)
    ap.add_argument("--probe", default=str(HERE.parent.parent / ".build/debug/clanker-probe"))
    a = ap.parse_args()
    tasks = json.loads((HERE / "tasks.json").read_text())
    folder = Path(tempfile.mkdtemp(prefix="pages-"))
    memory, spent = folder / "memory.json", 0.0
    for t in tasks:
        if t["practice"]:
            r, _ = probe(a.probe, t["practice"], "true", memory)
            spent += r["spent"]
            print("practice", t["id"], r["replies"], "replies", flush=True)
    for route in json.loads(memory.read_text()) if memory.exists() else []:
        print("  learned:", route["request"], "|", " → ".join(route["steps"]), flush=True)
    jobs = [(t, arm, rep) for rep in range(a.n) for t in tasks for arm in ("without", "with")]
    random.Random(1).shuffle(jobs)

    def one(job):
        nonlocal spent
        t, arm, rep = job
        if spent >= a.cap:
            return None
        own = None
        if arm == "with" and memory.exists():
            own = folder / f"{t['id']}-{rep}.json"
            shutil.copy(memory, own)
        r, out = probe(a.probe, t["task"], t["done"], own)
        (folder / f"{arm}-{t['id']}-{rep}.log").write_text(out)
        spent += r["spent"]
        return {"task": t["id"], "arm": arm, "rep": rep, **{k: r[k] for k in ("passed", "finished", "ms", "replies", "actions", "recalled", "approvals", "spent")}}

    with ThreadPoolExecutor(a.at_once) as pool:
        rows = [r for r in pool.map(one, jobs) if r]
    with open(a.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    print(f"{'task':15} {'without':>24} {'with':>24}")
    for t in [x["id"] for x in tasks] + ["ALL"]:
        cells = []
        for arm in ("without", "with"):
            rs = [r for r in rows if r["arm"] == arm and t in (r["task"], "ALL")]
            cells.append(f"{sum(r['passed'] for r in rs)}/{len(rs)} {st.median(r['replies'] for r in rs):g}r {st.median(r['ms'] for r in rs) / 1000:.1f}s" if rs else "-")
        print(f"{t:15} {cells[0]:>24} {cells[1]:>24}")
    print(f"spent ${spent:.2f}; logs {folder}")


if __name__ == "__main__":
    main()

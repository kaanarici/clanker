#!/usr/bin/env python3
"""The same tasks with two builds, on hidden pages with the real model. Nothing appears on screen.

  python3 bench/pages/compare.py --arm before=<other checkout>/.build/debug/clanker-probe --arm after=.build/debug/clanker-probe --out /tmp/pages.csv
"""
import argparse, csv, json, random, shlex, statistics as st, subprocess, tempfile, threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
KEEP = ("passed", "finished", "ms", "replies", "actions", "approvals", "spent")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--arm", action="append", required=True, help="name=path of a clanker-probe, with any options")
    ap.add_argument("--n", type=int, default=3)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cap", type=float, default=1.5, help="dollars; no new run starts past it")
    ap.add_argument("--at-once", type=int, default=6)
    ap.add_argument("--only", default="")
    ap.add_argument("--page", nargs="+", default=["shop", "mail"])
    a = ap.parse_args()
    arms = dict(x.split("=", 1) for x in a.arm)
    tasks = [{**t, "page": page} for page in a.page for t in json.loads((HERE / f"{page}.json").read_text()) if a.only in t["id"]]
    folder, lock, spent = Path(tempfile.mkdtemp(prefix="pages-")), threading.Lock(), [0.0]
    jobs = [(t, arm, rep) for rep in range(a.n) for t in tasks for arm in arms]
    random.Random(1).shuffle(jobs)

    def one(job):
        t, arm, rep = job
        if spent[0] >= a.cap:
            return None
        cmd = [shlex.split(arms[arm])[0], "--page-probe", str(HERE / f"{t['page']}.html"), "--task", t["task"], "--done", t["done"], "--verbose", *shlex.split(arms[arm])[1:]]
        try:
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=100).stdout
        except subprocess.TimeoutExpired as e:
            out = (e.stdout or b"").decode()
        (folder / f"{arm}-{t['id']}-{rep}.log").write_text(out)
        line = next((l for l in out.splitlines() if l.startswith("RESULT ")), None)
        if not line:
            print("no result:", arm, t["id"], out.strip()[-200:], flush=True)
            return {"task": t["id"], "arm": arm, "rep": rep, "broken": True}
        r = json.loads(line[7:])
        with lock:
            spent[0] += r["spent"]
        return {"task": t["id"], "arm": arm, "rep": rep, "broken": False, **{k: r[k] for k in KEEP}}

    with ThreadPoolExecutor(a.at_once) as pool:
        rows = [r for r in pool.map(one, jobs) if r]
    with open(a.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["task", "arm", "rep", "broken", *KEEP])
        w.writeheader()
        w.writerows(rows)
    print(f"{'passed, replies, actions, seconds':34}" + "".join(f"{arm:>28}" for arm in arms))
    for t in [x["id"] for x in tasks] + ["ALL"]:
        line = f"{t:34}"
        for arm in arms:
            rs = [r for r in rows if r["arm"] == arm and t in (r["task"], "ALL") and not r["broken"]]
            m = lambda k: st.mean(r[k] for r in rs)
            line += f"{sum(r['passed'] for r in rs)}/{len(rs)} {m('replies'):.1f}r {m('actions'):.1f}a {m('ms') / 1000:.1f}s".rjust(28) if rs else "-".rjust(28)
        print(line)
    print(f"{len(rows)} of {len(jobs)} runs, spent ${spent[0]:.2f}; logs {folder}")


if __name__ == "__main__":
    main()

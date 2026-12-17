"""Summarize bench/results/capture-trials.csv into a markdown table. Every trial is counted."""
import csv
import math
import sys
from collections import defaultdict


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    k = max(0, min(len(xs) - 1, math.ceil(q / 100 * len(xs)) - 1))
    return xs[k]


def fmt(v):
    return "–" if v is None else f"{v:.1f}"


def summarize(path):
    with open(path, newline="") as f:
        rows = list(csv.DictReader(f))
    by = defaultdict(list)
    order = []
    for r in rows:
        sc = r["scenario"]
        if sc not in order:
            order.append(sc)
        by[(sc, r["build"])].append(r)

    lines = [
        "| scenario | build | n | ok | p50 (ms) | p95 (ms) | min (ms) | max (ms) | median KB |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    fails = []
    for sc in order:
        for b in ("before", "after"):
            rs = by.get((sc, b), [])
            if not rs:
                continue
            ok_rs = [r for r in rs if r["ok"] == "1"]
            ms = [float(r["capture_ms"]) for r in ok_rs]
            kb = [float(r["jpeg_bytes"]) / 1024.0 for r in ok_rs]
            lines.append(
                f"| {sc} | {b} | {len(rs)} | {len(ok_rs)}/{len(rs)} ({100*len(ok_rs)/len(rs):.0f}%) "
                f"| {fmt(pct(ms, 50))} | {fmt(pct(ms, 95))} "
                f"| {fmt(min(ms) if ms else None)} | {fmt(max(ms) if ms else None)} "
                f"| {fmt(pct(kb, 50))} |"
            )
            for r in rs:
                if r["ok"] != "1":
                    fails.append(f"- {sc} / {b} r{r['round']} t{r['trial']}: {r['error']}")
    return "\n".join(lines), "\n".join(fails)


if __name__ == "__main__":
    table, fails = summarize(sys.argv[1])
    print(table)
    if fails:
        print("\nFailures:\n" + fails)

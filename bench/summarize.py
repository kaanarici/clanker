"""Summarize bench CSVs into markdown tables. Every row of the CSV is counted; nothing is filtered but `fault`."""
import csv, sys
from collections import defaultdict


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    k = max(0, min(len(xs) - 1, -(-q * len(xs) // 100) - 1))  # nearest rank
    return xs[k]


def fmt(v):
    return "–" if v is None else f"{v:.0f}"


def table(path, fault):
    rows = [r for r in csv.DictReader(open(path)) if r["fault"] == str(int(fault))]
    by = defaultdict(list)
    order = []
    for r in rows:
        if r["row"] not in order:
            order.append(r["row"])
        by[(r["row"], r["build"])].append(r)
    out = ["| action / app | build | n | success | act p50 | act p95 | effect p50 | effect p95 | trials with foreign windows |",
           "|---|---|---|---|---|---|---|---|---|"]
    fails = []
    for row in order:
        for b in ("before", "after"):
            rs = [r for r in by.get((row, b), []) if r.get("invalid", "0") != "1"]
            if not by.get((row, b)):
                continue
            ok = sum(r["ok"] == "1" for r in rs)
            act = [float(r["act_ms"]) for r in rs if r["ok"] == "1" and r["act_ms"]]
            eff = [float(r["effect_ms"]) for r in rs if r["ok"] == "1" and r["effect_ms"]]
            foreign = sum(bool(r.get("foreign_windows")) for r in rs)
            inv = len(by[(row, b)]) - len(rs)
            out.append(f"| {row} | {b} | {len(rs)}{f' (+{inv} invalid)' if inv else ''} | {ok}/{len(rs)} ({100*ok/len(rs):.0f}%) | {fmt(pct(act,50))} | {fmt(pct(act,95))} "
                       f"| {fmt(pct(eff,50))} | {fmt(pct(eff,95))} | {foreign} |")
            reasons = defaultdict(int)
            for r in rs:
                if r["ok"] != "1":
                    reasons[(r["receipt_effect"] or "no receipt") + ": " + r["reason"][:110]] += 1
            for reason, c in sorted(reasons.items(), key=lambda x: -x[1]):
                fails.append(f"- {row} / {b}: {c}× {reason}")
    return "\n".join(out), "\n".join(fails)


if __name__ == "__main__":
    t, f = table(sys.argv[1], fault=len(sys.argv) > 2 and sys.argv[2] == "--fault")
    print(t)
    print()
    print(f or "- none")

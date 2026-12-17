#!/usr/bin/env python3
"""Per-task and overall table from run.py's CSV: pass rate, median replies and seconds, actions per reply, spend."""
import csv, statistics as st, sys
from collections import defaultdict

rows = list(csv.DictReader(open(sys.argv[1])))
labels = list(dict.fromkeys(r["label"] for r in rows))
tasks = list(dict.fromkeys(r["task"] for r in rows))
by = defaultdict(list)
for r in rows:
    by[(r["label"], r["task"])].append(r)


def cell(rs):
    if not rs:
        return "-"
    p = sum(r["passed"] == "True" for r in rs)
    reps = st.median(int(r["replies"]) for r in rs)
    secs = st.median(float(r["seconds"]) for r in rs if r["seconds"])
    return f"{p}/{len(rs)} {reps:g}r {secs:.1f}s"


print("| task | " + " | ".join(labels) + " |")
print("|---|" + "---|" * len(labels))
for t in tasks:
    spoken = " (spoken)" if any(r["spoken"] == "True" for r in rows if r["task"] == t) else ""
    print(f"| {t}{spoken} | " + " | ".join(cell(by[(l, t)]) for l in labels) + " |")
for l in labels:
    rs = [r for r in rows if r["label"] == l]
    reps = [int(r["replies"]) for r in rs]
    secs = [float(r["seconds"]) for r in rs if r["seconds"]]
    acts = sum(int(r["actions"]) for r in rs)
    multi = sum(int(r["multi_replies"]) for r in rs)
    print(f"\n**{l}**: passed {sum(r['passed'] == 'True' for r in rs)}/{len(rs)}; replies per task median {st.median(reps):g} "
          f"(mean {st.mean(reps):.2f}); seconds per task median {st.median(secs):.1f} (mean {st.mean(secs):.1f}); "
          f"tool calls per reply {acts / max(1, sum(reps)):.2f}; replies with >1 call {multi}/{sum(reps)}; "
          f"spend ${sum(float(r['spent']) for r in rs):.2f}")

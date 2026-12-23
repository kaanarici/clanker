#!/usr/bin/env python3
"""Where clicks landed in the logs of a compare.py run: misses, and how far from the middle of the target."""
import collections, re, statistics as st, sys
from pathlib import Path

arms = collections.defaultdict(list)
for f in Path(sys.argv[1]).glob("*.log"):
    for line in f.read_text().splitlines():
        if m := re.match(r"AIM (hit|miss),(-?\d+),(-?\d+),(-?\d+),(\d+),(.*)", line):
            arms[f.name.split("-")[0]].append((f.name, m[1], *map(int, m.groups()[1:5]), m[6]))
for arm, v in arms.items():
    off = [abs(x[4]) for x in v]
    scale = collections.defaultdict(list)
    for x in v:
        if x[3] > 60: scale[x[0]].append(x[2] / x[3])
    print(f"{arm:12} {len(v)} clicks, {sum(x[1] == 'miss' for x in v)} missed, off-centre median {st.median(off):.0f} pt, p90 {sorted(off)[int(len(off) * .9)]} pt; height scale per run",
          " ".join(f"{st.median(s):.2f}" for s in scale.values() if s))

#!/bin/sh
# Reproduce every number in results.md. Needs: Safari showing /tmp/clbench/page.html in a window titled "bench",
# TextEdit with /tmp/clbench/scratch.rtf, a Finder window on /tmp/clbench/finder (file01..12.txt + Inbox/), all
# placed on the built-in display by the harness. Builds bin/computah-{before,after} from 01527a7 and 625bfa1.
set -e
cd "$(dirname "$0")"
L=~/computah-live-program/screen.lock
mkdir -p bin
for b in before:01527a7 after:625bfa1; do
  n=${b%%:*}; c=${b#*:}; w=/tmp/cl-bench-$n
  [ -d $w ] || git worktree add --detach $w $c
  (cd $w/driver && CARGO_TARGET_DIR=/tmp/cl-bench-target-$n cargo build --profile release-quick --bin computah)
  cp /tmp/cl-bench-target-$n/release-quick/computah bin/computah-$n
done
swiftc -O axprobe.swift -o bin/axprobe
lockf $L python3 bench.py --rounds 4 --per 5 --rows click/safari-point,click/finder-element,type200/textedit,type200/safari,key/safari,scroll/safari,drag/safari,drag/finder-bg,drag/finder-fg --out results/trials.csv
lockf $L python3 bench.py --rounds 4 --per 5 --rows switch/space --out results/trials-switch.csv
lockf $L python3 bench.py --fault --rounds 1 --per 3 --builds after --rows click/safari-point,click/finder-element,type200/textedit,type200/safari,key/safari,scroll/safari,drag/safari --out results/faults.csv
lockf $L python3 bench.py --fault --rounds 1 --per 4 --builds after --rows switch/space --out results/faults-switch.csv
python3 summarize.py results/trials.csv; python3 summarize.py results/trials-switch.csv
python3 summarize.py results/faults.csv --fault; python3 summarize.py results/faults-switch.csv --fault

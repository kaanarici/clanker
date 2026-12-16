"""Summarize recorded timings without showing prompts or replaying actions."""
import argparse
from collections import defaultdict
import math
from pathlib import Path
import re
from statistics import median

ROW = re.compile(r"^(?:\d{4}-\d\d-\d\dT\S+Z )?(turn|step) (.*)$")
FIELDS = {
    "turn": ("speech_end→final", "final→first_tool", "first_tool→action_done", "total"),
    "step": ("action", "capture", "sent", "model", "total"),
}


def read_timings(lines):
    """Count timed rows only and keep missing measurements out of quantiles.

    >>> rows, values = read_timings(["turn ended: no more actions",
    ...     "turn mode=typed vad=-ms final→first_tool=12ms total=19ms",
    ...     "step text actions=1 capture=skipped sent=+2ms model=8ms total=10ms next=done",
    ...     "step click actions=1 capture=4ms sent=+1ms model=8ms total=13ms next=type"])
    >>> dict(rows)
    {'turn': 1, 'finish': 1, 'continue': 1}
    >>> values["turn", "total"], values["finish", "sent"], values["continue", "capture"]
    ([19], [2], [4])
    >>> ("finish", "capture") in values
    False
    """
    samples = defaultdict(list)
    rows = defaultdict(int)
    for line in lines:
        match = ROW.match(line)
        if not match:
            continue
        category, body = match.groups()
        if (category == "turn" and not body.startswith("mode=")) or (category == "step" and " actions=" not in body):
            continue
        values = dict(re.findall(r"(\S+)=\+?(\d+)ms(?:\s|$)", body))
        if category == "step":
            category = "finish" if body.rstrip().endswith(" next=done") else "continue"
        rows[category] += 1
        for key in FIELDS[match[1]]:
            if key in values:
                samples[category, key].append(int(values[key]))
    return rows, samples


def report(lines):
    rows, samples = read_timings(lines)
    print(f"{'Phase':<10} {'Interval':<24} {'Measured':>11} {'Median ms':>11} {'P95 ms':>10} {'Max ms':>10}")
    for category in ("turn", "continue", "finish"):
        if not rows[category]:
            continue
        for key in FIELDS["turn" if category == "turn" else "step"]:
            ordered = sorted(samples[category, key])
            n = len(ordered)
            count = f"{n}/{rows[category]}"
            values = (f"{median(ordered):11.1f} {ordered[math.ceil(.95 * n) - 1]:10d} {ordered[-1]:10d}"
                      if n else f"{'-':>11} {'-':>10} {'-':>10}")
            print(f"{category:<10} {key:<24} {count:>11} {values}")
    if not samples or not any(samples.values()):
        raise SystemExit("No timing measurements found")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    with parser.parse_args().log.open(encoding="utf-8", errors="replace") as stream:
        report(stream)

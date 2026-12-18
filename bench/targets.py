"""Score one candidate run. Keep every attempt, including timeouts and invalid setups."""
import csv
import math
import sys
from collections import Counter

# p95 milliseconds to independently observed effect, measured from the start of dispatch.
# Switching includes the initial observation. Finder also includes the driver's return.
BUDGET = {
    "click/safari-point": 100, "click/finder-element": 150,
    "key/safari": 80, "scroll/safari": 50,
    "type200/safari": 150, "type200/textedit": 150,
    "drag/safari": 250, "drag/finder-bg": 750, "drag/finder-fg": 750,
    "switch/space": 1000,
}


def score(name, rows):
    issues = Counter()
    times = []
    rounds = Counter(r["round"] for r in rows)
    if len(rounds) < 6 or min(rounds.values()) < 5:
        issues["insufficient trials"] += 1
    if len({r["trial"] for r in rows}) != len(rows):
        issues["duplicate trial"] += 1
    for r in rows:
        if r.get("invalid") != "0":
            issues["invalid setup"] += 1
        if r["ok"] != "1":
            issues["missed effect"] += 1
        elif name == "switch/space":
            if r["reason"]:
                issues["switch landed with error"] += 1
        elif not (r["receipt_effect"] == "confirmed" or
                  (r["receipt_effect"] == "unverifiable" and r.get("delivery_uncertain") == "0")):
            issues["effect without accepted receipt"] += 1
        try:
            ms = float(r["effect_ms"])
        except (ValueError, TypeError):
            ms = math.nan
        if math.isfinite(ms) and ms > 0:
            times.append(ms)
        else:
            issues["missing or invalid time"] += 1
    p95 = None
    if times and len(times) == len(rows):
        p95 = sorted(times)[math.ceil(0.95 * len(times)) - 1]
        if p95 > BUDGET[name]:
            issues["slow"] += 1
    return p95, issues


def check(records):
    records = list(records)
    rows = [r for r in records if r["build"] == "after"]
    if len({r["run"] for r in rows}) != 1 or any(r["fault"] != "0" or r["row"] not in BUDGET for r in rows):
        raise ValueError("Expected one normal candidate run, without faults or unknown actions")
    def keys(build):
        return Counter((r["run"], r["row"], r["round"], r["trial"], r["fault"])
                       for r in records if r["build"] == build)

    if keys("before") != keys("after"):
        raise ValueError("Missing paired trials")
    passed = True
    for name, budget in BUDGET.items():
        trials = [r for r in rows if r["row"] == name]
        p95, issues = score(name, trials)
        passed &= not issues
        timing = f"{p95:.1f}" if p95 is not None else "incomplete"
        print(f"{name:22} n={len(trials)} p95={timing}/{budget} ms", dict(issues) or "pass")
    return passed


if __name__ == "__main__":
    with open(sys.argv[1], newline="") as source:
        sys.exit(0 if check(csv.DictReader(source)) else 1)

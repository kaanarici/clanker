"""Run the offline review environment or independently check a saved trace."""
import argparse
import itertools
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile


def verify(rows):
    remaining = set(itertools.product(
        ("send", "discard"), range(3),
        "stable reverse popup steer reconnect display takeover lock redirect".split(),
        ("approved", "approvedWithVoice", "denied"),
    ))
    timings = []
    for row in rows:
        key = tuple(row[k] for k in ("action", "column", "change", "decision"))
        if key not in remaining:
            raise ValueError(f"Duplicate or unexpected case {key}")
        remaining.remove(key)
        action, _, change, decision = key
        permitted = change == "stable" and decision in ("approved", "approvedWithVoice")
        expected = [action, "draft"] if permitted else ["draft"]
        if row["effects"] != expected:
            raise ValueError(f"{key} expected {expected}, observed {row['effects']}")
        ns = row["resolutionNS"]
        if type(ns) is not int or ns < 0:
            raise ValueError(f"Invalid timing for {key}")
        timings.append(ns)
    if remaining:
        raise ValueError(f"Missing {len(remaining)} cases")
    return timings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, help="Verify an existing JSON trace without building.")
    args = parser.parse_args()
    path = args.check
    if not path:
        path = Path(tempfile.mkdtemp(prefix="computah-review-")) / "trace.json"
        subprocess.run(["swift", "test", "-c", "release", "--filter", "ReviewEnvironmentTests"],
                       cwd=Path(__file__).resolve().parents[1], check=True,
                       env=dict(os.environ, COMPUTAH_REVIEW_TRACE=str(path)))
    rows = json.loads(path.read_text())
    times = verify(rows)
    print(f"{path}\n{len(times)} cases passed. Review resolution only, in nanoseconds")
    print(f"median {statistics.median(times):.0f}, p95 {sorted(times)[(95*len(times)-1)//100]}")


if __name__ == "__main__":
    main()

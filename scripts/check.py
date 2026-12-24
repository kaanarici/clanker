#!/usr/bin/env python3
"""Every check this repository has, run side by side. GitHub runs the same script.

  scripts/check.py                 app tests, offline qualification, driver tests
  scripts/check.py app             only the app (also: driver, release)
  scripts/check.py app --only Voice,Cursor     test classes whose name contains one of these
  scripts/check.py app --repeat 5  look for flaky or order-dependent tests: each round mixes them differently

Tests are dealt out over several processes. The run fails unless every listed test reported a result.
Full output goes to .build/check/; only what failed is printed.
"""
import argparse, collections, hashlib, json, os, re, subprocess, sys, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOGS = ROOT / ".build/check"
STRICT = ["-Xswiftc", "-warnings-as-errors"]
CASE = re.compile(r"Test Case '-\[(\S+) (\w+)\]' (passed|failed|skipped) \(([\d.]+)")
START = time.time()


def say(text):
    print(f"[{time.time() - START:5.0f}s] {text}", flush=True)


def run(name, cmd, env=None):
    """Runs one command with its output in a log. On failure prints the lines that matter."""
    began = time.time()
    log = LOGS / f"{name}.log"
    with log.open("w") as out:
        code = subprocess.run(cmd, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT, env={**os.environ, **(env or {})}).returncode
    if code:
        text = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
        lines = [l for l in text.splitlines() if re.search(r"error(\[|:)|FAILED|panicked|^failures:|Error", l)] or text.splitlines()[-15:]
        say(f"FAILED {name} (exit {code}), full log {log}")
        for line in list(dict.fromkeys(lines))[:20]:
            print("   ", line[:400])
    else:
        say(f"ok {name} in {time.time() - began:.0f}s")
    return code == 0


def together(*jobs):
    results = [False] * len(jobs)
    def work(i): results[i] = jobs[i]()
    threads = [threading.Thread(target=work, args=(i,)) for i in range(len(jobs))]
    [t.start() for t in threads], [t.join() for t in threads]
    return all(results)


def workers():
    """As many as there are free cores, within reason: a crowded Mac makes timing tests lie."""
    cores = os.cpu_count() or 2
    if os.environ.get("CI"):  # Nobody else is on this machine; its load is the build that just ended.
        return cores
    return max(2, min(6, cores, round(cores - os.getloadavg()[0])))


def tests(only, rounds, trace):
    listed = subprocess.run(["swift", "test", "--skip-build", "list"], cwd=ROOT, capture_output=True, text=True).stdout
    names = [l.strip() for l in listed.splitlines() if re.match(r"^\w+\.\w+/\w+$", l.strip())]
    if only:
        names = [n for n in names if any(o.lower() in n.split("/")[0].lower() for o in only)]
    bundles = [p for p in (ROOT / ".build").rglob("*.xctest") if "debug" in str(p).lower() and "dSYM" not in str(p)]
    if not names or not bundles:
        say("FAILED tests: nothing to run")
        return False
    bundle, count, good = max(bundles, key=lambda p: p.stat().st_mtime), workers(), True
    for r in range(rounds):
        began = time.time()
        # Dealt out like cards, so slow neighbours in one class land in different processes.
        hands = [h for k in range(count) if (h := [n for i, n in enumerate(names) if (i * (2 * r + 1)) % len(names) % count == k])]
        logs = [LOGS / f"tests-{r}-{k}.log" for k in range(len(hands))]
        env = {**os.environ, **({"COMPUTAH_REVIEW_TRACE": str(trace)} if trace else {})}
        procs = [subprocess.Popen(["xcrun", "xctest", "-XCTest", ",".join(h), str(bundle)], cwd=ROOT, env=env,
                                  stdout=l.open("w"), stderr=subprocess.STDOUT) for h, l in zip(hands, logs)]
        codes = [p.wait() for p in procs]
        text = "\n".join(l.read_text(errors="replace") for l in logs)
        done = {f"{c}/{m}": (how, float(s)) for c, m, how, s in CASE.findall(text)}
        failed = [n for n, (how, _) in done.items() if how == "failed"]
        missing = [n for n in names if n not in done]
        good &= not failed and not missing and not any(codes)
        how = collections.Counter(h for h, _ in done.values())
        say(f"{'ok' if not failed and not missing and not any(codes) else 'FAILED'} tests: {len(names)} listed, {how['passed']} passed, "
            f"{how['failed']} failed, {how['skipped']} skipped, {len(missing)} missing, {len(procs)} processes, {time.time() - began:.0f}s")
        for line in list(dict.fromkeys(re.findall(r"^.*: error: .*$", text, re.M)))[:20]:
            print("   ", line.replace(str(ROOT) + "/", "")[:500])
        if missing:
            print("    no result (crashed?):", ", ".join(missing[:8]))
        if r == rounds - 1:
            slow = sorted(((s, n) for n, (_, s) in done.items()), reverse=True)[:5]
            print("    slowest:", ", ".join(f"{n.split('/')[1]} {s:.1f}s" for s, n in slow))
    return good


def driver_binary():
    """The app's tests talk to the real driver too, so it is built beside them, unless this very one was built last."""
    source, stamp = hashlib.sha256(), LOGS / "driver.stamp"
    for f in sorted(p for p in (ROOT / "driver").rglob("*") if p.is_file() and "target" not in p.relative_to(ROOT).parts):
        source.update(str(f).encode() + f.read_bytes())
    # Checkouts can share a build folder, so the binary has to be the one built here.
    def seal(binary): return f"{source.hexdigest()} {binary.stat().st_mtime_ns} {binary}"
    last = Path(stamp.read_text().split(" ", 2)[2]) if stamp.exists() else None
    if not (last and last.exists() and stamp.read_text() == seal(last)):
        if not run("driver-build", ["cargo", "build", "--manifest-path", "driver/Cargo.toml", "-p", "computah", "--message-format=json-render-diagnostics"]):
            return False
        built = [json.loads(l) for l in (LOGS / "driver-build.log").read_text().splitlines() if l.startswith("{")]
        last = Path([b["executable"] for b in built if b.get("executable")][-1])
        stamp.write_text(seal(last))
    os.environ["COMPUTAH_BINARY"] = str(last)
    return True


def app(args):
    if not together(lambda: run("build", ["swift", "build", "--build-tests", *STRICT]), driver_binary):
        return False
    if args.only:
        return tests(args.only.split(","), args.repeat, None)
    trace = LOGS / "reviews.json"
    trace.unlink(missing_ok=True)
    return together(
        lambda: tests([], args.repeat, trace) and run("review-trace", [sys.executable, "scripts/review_benchmark.py", "--check", str(trace)]),
        lambda: run("qualification", ["swift", "run", "--skip-build", "clanker-probe", "--qualify", str(LOGS / "qualification")]),
        lambda: run("faults-match", [sys.executable, "scripts/faults.py", "--stale"]),
        lambda: run("doctest", [sys.executable, "-m", "doctest", "scripts/replay_timings.py"]))


def driver():
    """One after the other: they share a build folder and would only wait for each other."""
    crate = ["--manifest-path", "driver/Cargo.toml"]
    return all([run("driver-format", ["cargo", "fmt", *crate, "--check"]),
                run("driver-lint", ["cargo", "clippy", *crate, "--all-targets", "--", "-D", "warnings"]),
                run("driver", ["cargo", "test", *crate, "--no-fail-fast"])])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", nargs="*", choices=["app", "driver", "release", []], default=["app", "driver"])
    parser.add_argument("--only", default="")
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()
    LOGS.mkdir(parents=True, exist_ok=True)
    jobs = {"app": lambda: app(args),
            "driver": driver,
            "release": lambda: run("release", ["swift", "build", "-c", "release", "--product", "clanker", *STRICT])}
    what = args.what or ["app", "driver"]
    # Two Swift builds can't share .build at once, so a release build follows the app.
    swift = [w for w in what if w != "driver"]
    good = together(*([lambda: all([jobs[w]() for w in swift])] if swift else []), *([jobs["driver"]] if "driver" in what else []))
    say("everything passed" if good else "FAILED")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())

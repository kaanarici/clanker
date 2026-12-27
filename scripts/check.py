#!/usr/bin/env python3
"""Every check this repository has, run side by side. GitHub runs the same script.

  scripts/check.py                 app tests, fault match check, driver tests
  scripts/check.py app             only the app (also: driver, release)
  scripts/check.py app --only Voice,Cursor     test classes whose name contains one of these
  scripts/check.py app --repeat 5  look for flaky or order-dependent tests: each round mixes them differently

Tests are dealt out over several processes, longest first when cached timings exist.
The run fails unless every listed test reported an expected result.
Full output goes to .build/check/; only what failed is printed.
"""
import argparse, collections, contextlib, hashlib, json, os, random, re, subprocess, sys, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOGS = ROOT / ".build/check"
TIMINGS = LOGS / "timings.json"
STRICT = ["-Xswiftc", "-warnings-as-errors"]
CASE = re.compile(r"Test Case '-\[(\S+) (\w+)\]' (passed|failed|skipped) \(([\d.]+)")
START = time.time()

# Opt-in live-hardware or GPU-only tests allowed to skip when their precondition is absent.
ALLOWED_SKIPS = (
    "RealStepCheckDemoTests/",
    "SpokenSteeringAudioTests/",
    "VoiceOnlyOrbTests/testTheOrbsColour",
)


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


def test_bundle():
    """Locates the exact debug .xctest bundle built by swift build --build-tests."""
    res = subprocess.run(["swift", "build", "--show-bin-path"], cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        return None
    bin_dir = Path(res.stdout.strip())
    bundles = sorted(p for p in bin_dir.glob("*.xctest") if "dSYM" not in p.name)
    return bundles[0] if len(bundles) == 1 else (max(bundles, key=lambda p: p.stat().st_mtime) if bundles else None)


def deal_shards(names, count, round_idx, saved_timings):
    """Longest-processing-time-first balancing on round 0; randomized order on repeat rounds."""
    if round_idx == 0 and saved_timings:
        ordered = sorted(names, key=lambda n: saved_timings.get(n, 0.05), reverse=True)
        loads = [0.0] * count
        buckets = [[] for _ in range(count)]
        for name in ordered:
            i = min(range(count), key=loads.__getitem__)
            buckets[i].append(name)
            loads[i] += saved_timings.get(name, 0.05)
        return [b for b in buckets if b]
    if round_idx > 0:
        shuffled = list(names)
        random.Random(round_idx * 9973 + len(names)).shuffle(shuffled)
        return [h for k in range(count) if (h := shuffled[k::count])]
    return [h for k in range(count) if (h := names[k::count])]


def tests(only, rounds):
    if rounds < 1:
        say("FAILED tests: --repeat must be at least 1")
        return False
    listed = subprocess.run(["swift", "test", "--skip-build", "list"], cwd=ROOT, capture_output=True, text=True)
    if listed.returncode != 0:
        say(f"FAILED tests: discovery exited {listed.returncode}")
        for line in (listed.stderr or listed.stdout).splitlines()[:15]:
            print("   ", line[:400])
        return False
    names = [l.strip() for l in listed.stdout.splitlines() if re.match(r"^\w+\.\w+/\w+$", l.strip())]
    if only:
        names = [n for n in names if any(o.lower() in n.split("/")[0].split(".")[-1].lower() or o.lower() in n.split("/")[1].lower() for o in only)]
    bundle = test_bundle()
    if not names or not bundle:
        say("FAILED tests: nothing to run" if not names else "FAILED tests: .xctest bundle not found")
        return False
    saved_timings = {}
    if TIMINGS.exists():
        try:
            saved_timings = json.loads(TIMINGS.read_text())
        except Exception:
            saved_timings = {}
    count, good = workers(), True
    for r in range(rounds):
        began = time.time()
        hands = deal_shards(names, count, r, saved_timings)
        logs = [LOGS / f"tests-{r}-{k}.log" for k in range(len(hands))]
        with contextlib.ExitStack() as stack:
            procs = [subprocess.Popen(["xcrun", "xctest", "-XCTest", ",".join(h), str(bundle)], cwd=ROOT,
                                      stdout=stack.enter_context(l.open("w")), stderr=subprocess.STDOUT) for h, l in zip(hands, logs)]
            codes = [p.wait() for p in procs]
        text = "\n".join(l.read_text(errors="replace") for l in logs)
        done = {f"{c}/{m}": (how, float(s)) for c, m, how, s in CASE.findall(text)}
        failed = [n for n, (how, _) in done.items() if how == "failed"]
        skipped = [n for n, (how, _) in done.items() if how == "skipped"]
        unexpected_skips = [n for n in skipped if not any(tok in n for tok in ALLOWED_SKIPS)]
        missing = [n for n in names if n not in done]
        round_ok = not failed and not missing and not unexpected_skips and not any(codes)
        good &= round_ok
        how = collections.Counter(h for h, _ in done.values())
        say(f"{'ok' if round_ok else 'FAILED'} tests: {len(names)} listed, {how['passed']} passed, "
            f"{how['failed']} failed, {how['skipped']} skipped, {len(missing)} missing, {len(procs)} processes, {time.time() - began:.0f}s")
        for line in list(dict.fromkeys(re.findall(r"^.*: error: .*$", text, re.M)))[:20]:
            print("   ", line.replace(str(ROOT) + "/", "")[:500])
        if unexpected_skips:
            print("    unexpected skips:", ", ".join(unexpected_skips[:8]))
        if missing:
            print("    no result (crashed?):", ", ".join(missing[:8]))
        if round_ok:
            if not only:
                saved_timings = {n: round(s, 3) for n, (_, s) in done.items()}
            else:
                for n, (_, s) in done.items():
                    saved_timings[n] = round(s, 3)
            TIMINGS.write_text(json.dumps(saved_timings, sort_keys=True))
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
    parts = stamp.read_text().split(" ", 2) if stamp.exists() else []
    last = Path(parts[2]) if len(parts) == 3 else None
    if not (last and last.exists() and stamp.read_text() == seal(last)):
        if not run("driver-build", ["cargo", "build", "--manifest-path", "driver/Cargo.toml", "-p", "computah", "--message-format=json-render-diagnostics"]):
            return False
        built = [json.loads(l) for l in (LOGS / "driver-build.log").read_text().splitlines() if l.startswith("{")]
        last = Path([b["executable"] for b in built if b.get("executable")][-1])
        stamp.write_text(seal(last))
    os.environ["COMPUTAH_BINARY"] = str(last)
    return True


# Allowed process-global test hooks remaining in UI/log tests; growing this set fails check.py.
ALLOWED_STATIC_WRITES = {
    "ComposerPanelController.rehearsal",
    "DockIcon.folder",
    "DockIcon.forcedStyle",
    "OrbRenderer.broken",
    "RecordingVisibility.isOn",
    "LiveCompanionController.logWatch",
}
STATIC_WRITE_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]*\.[a-z][A-Za-z0-9_]*)\s*=(?!=)")


STRING_OR_COMMENT_RE = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\n]*')


def static_writes_check():
    """Fails if Tests/ writes to any unapproved Type.member static global."""
    bad = []
    for f in sorted((ROOT / "Tests").rglob("*.swift")):
        stripped = STRING_OR_COMMENT_RE.sub(lambda m: "\n" * m.group(0).count("\n"), f.read_text(errors="replace"))
        for lineno, code in enumerate(stripped.splitlines(), 1):
            for m in STATIC_WRITE_RE.finditer(code):
                target = m.group(1)
                if target not in ALLOWED_STATIC_WRITES and not target.startswith("Self."):
                    bad.append(f"{f.relative_to(ROOT)}:{lineno}: {target} =")
    if bad:
        say(f"FAILED static-writes: {len(bad)} disallowed global write(s) in Tests/")
        for item in bad[:15]:
            print("   ", item)
        return False
    say("ok static-writes in 0s")
    return True


def app(args):
    if not together(lambda: run("build", ["swift", "build", "--build-tests", *STRICT]), driver_binary):
        return False
    if args.only:
        return tests(args.only.split(","), args.repeat)
    return together(
        lambda: tests([], args.repeat),
        static_writes_check,
        lambda: run("faults-match", [sys.executable, "scripts/faults.py", "--stale", "--check-tests"]),
        lambda: run("doctest", [sys.executable, "-m", "doctest", "scripts/replay_timings.py"]))


def driver():
    """One after the other: they share a build folder and would only wait for each other."""
    crate = ["--manifest-path", "driver/Cargo.toml"]
    return all([run("driver-format", ["cargo", "fmt", *crate, "--check"]),
                run("driver-lint", ["cargo", "clippy", *crate, "--all-targets", "--features", "test-hooks", "--", "-D", "warnings"]),
                run("driver-lint-prod", ["cargo", "clippy", *crate, "--bin", "computah", "--", "-D", "warnings"]),
                run("driver", ["cargo", "test", *crate, "--features", "test-hooks", "--no-fail-fast"])])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", nargs="*", metavar="{app,driver,release}", default=[])
    parser.add_argument("--only", default="")
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be at least 1")
    LOGS.mkdir(parents=True, exist_ok=True)
    jobs = {"app": lambda: app(args),
            "driver": driver,
            "release": lambda: run("release", ["swift", "build", "-c", "release", "--product", "clanker", *STRICT])}
    bad = [w for w in args.what if w not in jobs]
    if bad:
        parser.error(f"invalid choice: {bad[0]!r} (choose from 'app', 'driver', 'release')")
    what = args.what or ["app", "driver"]
    # Two Swift builds can't share .build at once, so a release build follows the app.
    swift = [w for w in what if w != "driver"]
    good = together(*([lambda: all([jobs[w]() for w in swift])] if swift else []), *([jobs["driver"]] if "driver" in what else []))
    say("everything passed" if good else "FAILED")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())

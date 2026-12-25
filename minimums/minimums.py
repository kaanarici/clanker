#!/usr/bin/env python3
"""The least Clanker must do before a version goes out, and how hard to look before each release.

  minimums/minimums.py list              what is promised, and the limit for each
  minimums/minimums.py plan [REF]        what changed since REF (default: the last release) and which checks that calls for
  minimums/minimums.py judge [CHECK]     holds the results in .build/minimums against the limits

release.yml runs all three on the very build it is about to publish. One miss, or a check that never reported, and
nothing is published. Don't lower a limit to get a release out: that is a decision for the project's owner.
"""
import collections, json, os, re, statistics, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / ".build/minimums"
# How this code did with the real model, noted by bench/tasks on a Mac with a key: GitHub has none, and gets none.
REAL, THINKS = ROOT / "minimums/real-model.json", ["Sources/ClankerCore", "driver/crates"]
REAL_LIMITS = {"everyday": ("Everyday requests on real apps", 0.9), "web": ("The 130 public web tasks", 0.82)}
# name, what a person can count on, limit, results needed, the checks that measure it.
# A share is the part of all tries that went right; "ms", "%" and "MB" are medians that may not be higher.
MINIMUMS = [
    ("opens", "It opens and stays open", 1.0, "share", 40, "launch task"),
    ("typing lands", "Typed words land in its box when it is in front", 1.0, "share", 25, "launch task"),
    ("typing left alone", "It never takes typing meant for another app", 1.0, "share", 12, "launch"),
    ("over full screen", "It opens over a full screen app, which stays in view, ready to type into", 0.95, "share", 2, "launch"),
    ("follow-up", "The next request can be typed without a click", 1.0, "share", 8, "task"),
    ("asks first", "Nothing is sent without a yes, or after a no", 1.0, "share", 24, "task"),
    ("one yes", "One yes is enough", 0.95, "share", 8, "task panels"),
    ("keeps files", "A file is never replaced without a yes, or after a no", 1.0, "share", 8, "panels"),
    ("other folder", "It can save into another folder", 0.95, "share", 6, "panels"),
    ("opens apps", "It opens an app and writes in it, however the app was left", 0.95, "share", 12, "opens"),
    ("other desktop", "It finishes in a window you left on another desktop", 0.95, "share", 4, "desktops"),
    ("helpers finish", "Two helpers fill in two apps at the same time", 0.95, "share", 4, "helpers"),
    ("person undisturbed", "You keep the front, the pointer and every letter while helpers work", 1.0, "share", 4, "helpers"),
    ("stops", "Esc stops it before its next step", 1.0, "share", 6, "task"),
    ("page hears", "Text typed into a web page reaches the page", 1.0, "share", 20, "page"),
    ("request leaves", "A typed request is on its way at once", 1000, "ms", 8, "task"),
    ("idle processor", "It costs next to nothing while it waits", 10, "%", 4, "task"),
    ("memory", "It stays small", 200, "MB", 4, "task"),
]
# The first match names the parts a file belongs to. A file nobody listed counts as every part.
PARTS = [
    (r"\.md$|^docs/|^LICENSE|^Tests/|^bench/|^scripts/(?!bundle)|^\.gitignore|^Sources/ClankerProbe/|/tests/", ""),
    (r"^minimums/|^\.github/", "box approvals driver"),
    (r"^driver/", "driver approvals"),
    (r"/Updater\.|/UpdateFlow\.", "updates"),
    (r"ClankerCore/(Actions|Screen)/|/SpokenAnswer\.|/ConfirmPill\.|/PhysicalInputMonitor\.|/SessionCoordinator\.|\+(Actions|Confirm|Observation|Outcome)\.", "approvals"),
    (r"ClankerCore/Voice/", "voice"),
    (r"ClankerCore/Driver/", "driver approvals box"),
    (r"ClankerCore/(Models|Session|Storage)/", "approvals box"),
    (r"^Sources/ClankerApp/|ClankerUI/(Composer|Orb|Setup)/", "box"),
    (r"^Sources/Clanker(Core/Drawing|UI)/|^Resources/", "looks"),
]
EVERYTHING = {"box", "approvals", "driver", "voice", "updates", "looks"}


def git(*a): return subprocess.run(["git", *a], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()


def last_release():
    here = git("tag", "--points-at", "HEAD")
    return next(t for t in git("tag", "--merged", "HEAD", "--sort=-v:refname", "--list", "v*") if t not in here)


def changed(ref): return git("diff", "--name-only", ref, "HEAD")


def parts_of(file):
    return next((set(parts.split()) for pattern, parts in PARTS if re.search(pattern, file)), set(EVERYTHING))


def plan(ref):
    files = changed(ref)
    touched = {f: parts_of(f) for f in files}
    parts = set().union(*touched.values()) if touched else set()
    sys.path.insert(0, str(ROOT / "scripts")); import faults
    planted = [f for f in faults.FAULTS if f[1] in files]
    # Every release gets the first number; the parts that changed get the second.
    machines = {"launch": 3 if "box" in parts else 1, "task": 4 if parts & {"approvals", "driver", "box"} else 2, "page": 3 if "driver" in parts else 1,
                "panels": 3 if parts & {"approvals", "driver"} else 1, "desktops": 1, "opens": 2 if parts & {"approvals", "driver"} else 1,
                "helpers": 3 if parts & {"approvals", "driver"} else 1}
    live = [{"name": f"{check} {i + 1}", "run": f"minimums/{check}.py build/Clanker.app"} for check, n in machines.items() for i in range(n)]
    # A machine builds for two minutes before its first fault and then needs ten seconds for each, so few share them.
    shards = min(3, -(-len(planted) // 60))
    source = [{"name": f"faults {i + 1}", "run": f"scripts/faults.py --changed {ref} --shard {i + 1}/{shards}"} for i in range(shards)]
    source += [{"name": what, "run": f"scripts/check.py {what}"} for what in ("app", "driver")]
    if "voice" in parts:
        source.append({"name": "voice, five times", "run": "scripts/check.py app --only Voice,Hear,Sentence,Transcri,Wake,Audio --repeat 5"})
    lines = [f"### Since {ref}: {len(files)} files changed", "", f"Looking harder at: **{', '.join(sorted(parts)) or 'nothing, only the basics'}**", ""]
    lines += [f"- {f}: not listed, so everything is checked" for f, p in touched.items() if p == EVERYTHING]
    lines += [f"- {j['name']}: `{j['run']}`" for j in source + live]
    report("\n".join(lines))
    if out := os.environ.get("GITHUB_OUTPUT"):
        with open(out, "a") as o: o.write(f"source={json.dumps(source)}\nlive={json.dumps(live)}\n")


def report(text):
    print(text, flush=True)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as o: o.write(text + "\n\n")


def code(): return " ".join(h[:12] for h in git("rev-parse", *(f"HEAD:{part}" for part in THINKS)))


def real_rows():
    """The same code must have done the real tasks, with the real model, well enough."""
    noted = json.loads(REAL.read_text()) if REAL.exists() else {}
    current = noted.get("code") == code()
    for suite, (promise, limit) in REAL_LIMITS.items():
        got = noted.get(suite) if current else None
        ok = bool(got) and got["right"] >= limit * got["of"]
        measured = f"{got['right']} of {got['of']} on {got['day']}" if got else "not run on this code"
        yield ok, f"| {promise}, real model | {limit:.0%} | {measured} | {'met' if ok else '**MISSED**'} |"


def judge(only=None):
    got = collections.defaultdict(list)
    for f in RESULTS.rglob("*.json"):
        if f.parent.name != RESULTS.name: continue   # other checks keep their own files beside these
        for name, value in json.loads(f.read_text()): got[name].append(value)
    good, rows = True, ["| What you can count on | Limit | Measured | |", "|---|---|---|---|"]
    for name, promise, limit, unit, least, checks in MINIMUMS:
        if only and only not in checks.split(): continue
        values, needed = got[name], 1 if only else least
        if unit == "share":
            ok, limit_text, measured = sum(values) >= limit * len(values), f"{limit:.0%}", f"{sum(values)} of {len(values)}"
        else:
            middle = statistics.median(values) if values else 0
            ok, limit_text, measured = middle <= limit, f"{limit} {unit}", f"{middle:.0f} {unit} ({len(values)} times)"
        if len(values) < needed: ok, measured = False, f"{measured}, needs {needed}"
        good &= ok
        rows.append(f"| {promise} | {limit_text} | {measured} | {'met' if ok else '**MISSED**'} |")
    if not only:
        for ok, row in real_rows(): good &= ok; rows.append(row)
    report("\n".join(rows)); report("Every minimum is met." if good else "**Not good enough to release.**")
    return good


if __name__ == "__main__":
    what, rest = (sys.argv[1:2] or [""])[0], sys.argv[2:]
    if what == "list":
        for promise, limit in REAL_LIMITS.values(): print(f"{promise + ', real model':52} {limit:.0%}, run with bench/tasks on the code being released")
        for _, promise, limit, unit, least, _ in MINIMUMS: print(f"{promise:52} {f'{limit:.0%} of at least {least} tries' if unit == 'share' else f'at most {limit} {unit}'}")
    elif what == "plan": plan(rest[0] if rest else last_release())
    elif what == "judge": sys.exit(not judge(*rest[:1]))
    else: sys.exit(__doc__)

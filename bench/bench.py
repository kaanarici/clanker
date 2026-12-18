"""Real-app benchmark of the Computah driver: before vs after the typing fix.

Every trial is checked by an oracle the driver never touches: DOM events posted by the test page to a local
server, TextEdit's AppleScript text, Finder's AX selection, the file system, and AX focus + CGWindowList.
Builds alternate in rounds; every trial is written to the CSV, none are dropped or retried.

Usage (from bench/): lockf ~/computah-live-program/screen.lock python3 bench.py [--rounds 5 --per 5] [--fault]
"""
import argparse, csv, json, os, random, shutil, subprocess, sys, time
from functools import partial
from lib import Driver, Page, cursor, warp, osa, on_builtin

launch_driver = Driver
HERE = os.path.dirname(os.path.abspath(__file__))
TMP = "/tmp/clbench"
FINDER_DIR = f"{TMP}/finder"
BUILDS = {"before": f"{HERE}/bin/computah-before", "after": f"{HERE}/bin/computah-after"}
WIN = {"safari": "bench", "textedit": "scratch.rtf", "finder": "finder"}
FRAMES = {"safari": (100, 100, 800, 600), "textedit": (920, 100, 780, 600), "finder": (920, 720, 780, 430)}
BUNDLE = {"safari": "com.apple.Safari", "textedit": "com.apple.TextEdit", "finder": "com.apple.finder"}
CHORDS = [("a", "KeyA", ()), ("shift+x", "KeyX", ("shift",)), ("return", "Enter", ()), ("up", "ArrowUp", ()),  # not tab: it moves focus into the browser chrome
          
          ("left", "ArrowLeft", ()), ("down", "ArrowDown", ()), ("ctrl+k", "KeyK", ("ctrl",)),
          ("alt+c", "KeyC", ("alt",)), ("space", "Space", ()), ("delete", "Backspace", ())]
MODIFIER_KEYS = {"Shift", "Control", "Alt", "Meta"}
BASE = ("café naïve façade über Straße İstanbul şğüöç ÅØÆ ñ € £ ¥ © ✓ 東京 日本語 한국어 Привет мир "
        "👍🏽 🚀 🎉 ✅ 👨‍👩‍👧 (ok) [x] {y} 100% a+b=c ~ / | < > ? ! # & * ; ")


def text200(trial):
    """Exactly 200 code points: a unique trial tag, accents, Turkish, CJK, Cyrillic, emoji incl. ZWJ, symbols."""
    s = f"T{trial:03d} " + BASE + "the quick brown fox jumps over the lazy dog " * 4
    return s[:199] + "."


def ax(*args):
    return json.loads(subprocess.check_output([f"{HERE}/bin/axprobe", *map(str, args)], timeout=10))


def pid_of(name):
    return int(subprocess.check_output(["pgrep", "-x", name]).split()[0])


PIDS = {}


def place(app):
    want = FRAMES[app]
    for _ in range(4):
        wins = [w for w in ax("wins", PIDS[app]) if w["title"] == WIN[app]]
        if not wins:
            raise SystemExit(f"setup: {app} window {WIN[app]!r} missing")
        f = wins[0]["frame"]
        if wins[0]["fullscreen"]:
            return
        if (f["x"], f["y"], f["width"], f["height"]) == want:
            break
        ax("setframe", PIDS[app], WIN[app], *want)
        time.sleep(0.3)
    if not on_builtin(f):
        raise SystemExit(f"setup: {app} window not on the built-in display: {f}")


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    k = max(0, min(len(xs) - 1, int(round(q / 100 * len(xs) + 0.5)) - 1))  # nearest rank
    return xs[k]


class Session:
    """One driver process + one lease, with the app's own dispatch rule (background, then foreground on
    background_unavailable)."""

    def __init__(self, build, app):
        self.d = launch_driver(BUILDS[build])
        s = self.d.call("start", {"session_id": f"bench-{app}", "app_id": BUNDLE[app], "permission_fingerprint": "bench"})
        self.L = s["lease_id"]
        self.wid = next(w["window_id"] for w in self.d.call("windows", {"lease_id": self.L}) if w["title"] == WIN[app])

    def observe(self):
        t = time.monotonic()
        o = self.d.call("observe", {"lease_id": self.L, "window_id": self.wid, "include_screenshot": True})
        return o, (time.monotonic() - t) * 1000

    def act(self, o, kind, mode="background"):
        """Returns (receipt, act_ms, mode_used). mode='foreground' holds a lock for this action only."""
        c0 = cursor()
        t = time.monotonic()
        if mode == "foreground":
            fg = self.d.call("foreground", {"lease_id": self.L, "window_id": self.wid, "reason": "bench", "max_duration_ms": 5000})
            r = self.d.call("act", {"lease_id": self.L, "snapshot_id": o["snapshot_id"], "delivery_mode": "foreground", "kind": kind})
            self.d.call("end_foreground", {"lease_id": self.L, "foreground_id": fg["foreground_id"], "reason": "action_complete"})
            used = "foreground"
        else:
            r = self.d.call("act", {"lease_id": self.L, "snapshot_id": o["snapshot_id"], "delivery_mode": "background", "kind": kind})
            used = "background"
            if r["effect"] == "refused" and r.get("code") == "background_unavailable":
                fg = self.d.call("foreground", {"lease_id": self.L, "window_id": self.wid, "reason": "fallback", "max_duration_ms": 5000})
                r = self.d.call("act", {"lease_id": self.L, "snapshot_id": o["snapshot_id"], "delivery_mode": "foreground", "kind": kind})
                self.d.call("end_foreground", {"lease_id": self.L, "foreground_id": fg["foreground_id"], "reason": "action_complete"})
                used = "fallback_foreground"
        ms = (time.monotonic() - t) * 1000
        if used != "background":
            c1 = cursor()
            if abs(c1[0] - c0[0]) + abs(c1[1] - c0[1]) > 2:
                warp(c0)
        return r, ms, used

    def close(self):
        self.d.close()


def page_point(o, st, el, fx=0.5, fy=0.5):
    e = st["els"][el]
    top = st["screenY"] + st["outerH"] - st["innerH"]
    sx, sy = st["screenX"] + e["x"] + e["w"] * fx, top + e["y"] + e["h"] * fy
    b = o["bounds"]
    return {"kind": "point", "x": (sx - b["x"]) / o["scale_x"], "y": (sy - b["y"]) / o["scale_y"]}


def element(o, label):
    e = next((e for e in o["elements"] if e["label"] == label), None)
    if e is None:
        raise RuntimeError(f"observe has no element labeled {label!r}")
    return {"kind": "element", "element_id": e["element_id"], "element_token": e["element_token"]}


# Each trial returns dict(ok, reason, act_ms, effect_ms, obs_ms, mode, detail). `fault` plants a wrong target.

def t_click_safari(S, pg, i, rng, fault):
    st = pg.command("reset")
    want = rng.randrange(8)
    aim = (want + 1) % 8 if fault else want
    o, obs_ms = S.observe()
    m = pg.mark()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "click", "target": page_point(o, st, f"b{aim}")})
    _, evs = pg.wait_events(m, lambda e: [x for x in e if x["type"] == "click"], 2.0)
    time.sleep(0.3)
    clicks = [x for x in pg.events[m:] if x["type"] == "click"]
    got = [c["id"] for c in clicks]
    ok = got == [f"b{want}"]
    eff = (clicks[0]["t"] - t0) * 1000 if clicks else None
    return dict(ok=ok, reason="" if ok else f"page saw clicks {got} want b{want}", act_ms=ms, effect_ms=eff,
                obs_ms=obs_ms, mode=mode, receipt=r)


def t_click_finder(S, pg, i, rng, fault):
    cur = ax("finder-selection", PIDS["finder"], WIN["finder"]).get("selected", [])
    names = [f"file{k:02d}.txt" for k in range(1, 13) if f"file{k:02d}.txt" not in cur]
    want = rng.choice(names)
    aim = names[(names.index(want) + 1) % len(names)] if fault else want
    o, obs_ms = S.observe()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "click", "target": element(o, aim)})
    sel, eff = None, None
    while time.monotonic() - t0 < 2.0:
        sel = ax("finder-selection", PIDS["finder"], WIN["finder"]).get("selected")
        if sel == [want]:
            eff = (time.monotonic() - t0) * 1000
            break
        time.sleep(0.02)
    ok = sel == [want]
    return dict(ok=ok, reason="" if ok else f"AX selection {sel} want [{want}]", act_ms=ms, effect_ms=eff,
                obs_ms=obs_ms, mode=mode, receipt=r)


def te(script):
    return osa(f'tell application "TextEdit" to {script}')


def t_type_textedit(S, pg, i, rng, fault):
    te('set text of document "scratch.rtf" to ""')
    if te('return text of document "scratch.rtf"') != "":
        return dict(ok=False, reason="reset failed", act_ms=None, effect_ms=None, obs_ms=None, mode="", receipt={})
    want = text200(i)
    send = want.replace("é", "e", 1) if fault else want
    o, obs_ms = S.observe()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "type_text", "text": send})
    got, eff = None, None
    while time.monotonic() - t0 < 5.0:
        got = te('return text of document "scratch.rtf"')
        if got == want:
            eff = (time.monotonic() - t0) * 1000
            break
        time.sleep(0.05)
    ok = got == want
    return dict(ok=ok, reason="" if ok else diff_reason(got, want), act_ms=ms, effect_ms=eff, obs_ms=obs_ms,
                mode=mode, receipt=r)


def diff_reason(got, want):
    got = got or ""
    k = next((j for j, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
    return f"text mismatch at char {k}: got {got[k:k+12]!r} want {want[k:k+12]!r} (len {len(got)} vs {len(want)})"


def t_type_safari(S, pg, i, rng, fault):
    st = pg.command("reset", focus=True)
    if st["focused"] != "ta" or st["ta"] != "":
        return dict(ok=False, reason=f"reset failed {st['focused']}", act_ms=None, effect_ms=None, obs_ms=None, mode="", receipt={})
    want = text200(i)
    send = want.replace("é", "e", 1) if fault else want
    n16 = len(want.encode("utf-16-le")) // 2
    o, obs_ms = S.observe()
    m = pg.mark()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "type_text", "text": send})
    hit, _ = pg.wait_events(m, lambda e: [x for x in e if x["type"] == "input" and x["len"] >= n16], 5.0)
    time.sleep(0.2)
    got = pg.command("state")["ta"]
    ok = got == want
    eff = (hit[0]["t"] - t0) * 1000 if hit and ok else None
    return dict(ok=ok, reason="" if ok else diff_reason(got, want), act_ms=ms, effect_ms=eff, obs_ms=obs_ms,
                mode=mode, receipt=r)


def t_key_safari(S, pg, i, rng, fault):
    pg.command("reset", focus=True)
    chord, code, mods = CHORDS[i % len(CHORDS)]
    send = CHORDS[(i + 1) % len(CHORDS)][0] if fault else chord
    o, obs_ms = S.observe()
    m = pg.mark()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "press_key", "chord": send})
    pg.wait_events(m, lambda e: [x for x in e if x["type"] == "key" and x["key"] not in MODIFIER_KEYS], 2.0)
    time.sleep(0.3)
    keys = [x for x in pg.events[m:] if x["type"] == "key" and x["key"] not in MODIFIER_KEYS]
    flags = lambda x: tuple(k for k in ("shift", "ctrl", "alt", "meta") if x[k])
    ok = len(keys) == 1 and keys[0]["code"] == code and flags(keys[0]) == mods
    eff = (keys[0]["t"] - t0) * 1000 if ok else None
    return dict(ok=ok, reason="" if ok else f"page keydowns {[(x['code'], flags(x)) for x in keys]} want {(code, mods)}",
                act_ms=ms, effect_ms=eff, obs_ms=obs_ms, mode=mode, receipt=r, detail=chord)


def t_scroll_safari(S, pg, i, rng, fault):
    st = pg.command("reset", scroll=3000)
    start = st["scroll"]
    direction = "down" if i % 2 == 0 else "up"
    target = "grid" if fault else "sc"
    o, obs_ms = S.observe()
    m = pg.mark()
    t0 = time.monotonic()
    tgt = page_point(o, st, "b0") if fault else page_point(o, st, "sc")
    r, ms, mode = S.act(o, {"action": "scroll", "target": tgt, "direction": direction, "amount": 3})
    pg.wait_events(m, lambda e: [x for x in e if x["type"] == "scroll"], 2.0)
    time.sleep(0.4)
    evs = [x for x in pg.events[m:] if x["type"] == "scroll"]
    end = pg.command("state")["scroll"]
    delta = end - start
    ok = delta > 0 if direction == "down" else delta < 0
    eff = (evs[0]["t"] - t0) * 1000 if evs and ok else None
    return dict(ok=ok, reason="" if ok else f"scrollTop {start}->{end} for {direction} ({target})", act_ms=ms,
                effect_ms=eff, obs_ms=obs_ms, mode=mode, receipt=r, detail=f"{direction} {delta:+d}")


def t_drag_safari(S, pg, i, rng, fault):
    st = pg.command("reset")
    lane = st["els"]["lane"]
    want_x = rng.randrange(100, 560)  # lane-relative center target
    o, obs_ms = S.observe()
    src = page_point(o, st, "lane" if fault else "box", *((0.95, 0.5) if fault else (0.5, 0.5)))
    dst = page_point(o, st, "lane", want_x / lane["w"], 0.5)
    m = pg.mark()
    t0 = time.monotonic()
    r, ms, mode = S.act(o, {"action": "drag", "from": src, "to": dst})
    pg.wait_events(m, lambda e: [x for x in e if x["type"] == "drag"], 3.0)
    time.sleep(0.2)
    drags = [x for x in pg.events[m:] if x["type"] == "drag"]
    expect_bx = want_x - 25
    ok = len(drags) == 1 and abs(drags[0]["bx"] - expect_bx) <= 3
    eff = (drags[0]["t"] - t0) * 1000 if ok else None
    return dict(ok=ok, reason="" if ok else f"page drags {[d['bx'] for d in drags]} want bx {expect_bx}+-3", act_ms=ms,
                effect_ms=eff, obs_ms=obs_ms, mode=mode, receipt=r)


FINDER_ITEMS = ["Inbox"] + [f"file{k:02d}.txt" for k in range(1, 13)]
FINDER_SLOTS = {nm: (66 + (idx % 5) * 112, 46 + (idx // 5) * 112) for idx, nm in enumerate(FINDER_ITEMS)}


def _unstick_finder_drag():
    """If an unfixed build (e.g. main) left Finder wedged in a modal CoreDrag session, release it cleanly."""
    from lib import _cg, _cf
    import ctypes
    _cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
    _cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_double * 2, ctypes.c_uint32]
    # Actually use a tiny Swift/osascript-free CGEventPost via lib's cursor() + CGEventCreateKeyboardEvent
    _cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
    _cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
    _cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    for down in (True, False):
        ev = _cg.CGEventCreateKeyboardEvent(None, 53, down)
        if ev:
            _cg.CGEventPost(0, ev)
            _cf.CFRelease(ev)
    time.sleep(0.3)


def reset_finder_grid():
    """Ensure Finder shows FINDER_DIR on a static 5x3 grid (`not arranged`, zero reflow)."""
    wins = ax("wins", PIDS["finder"])
    if not any(w["title"] == WIN["finder"] for w in wins):
        if any(w["title"] == "Inbox" for w in wins):
            ax("close", PIDS["finder"], "Inbox")
            time.sleep(0.2)
        subprocess.run(["/usr/bin/open", "-g", FINDER_DIR], timeout=5)
        time.sleep(0.6)
        if not any(w["title"] == WIN["finder"] for w in ax("wins", PIDS["finder"])):
            _unstick_finder_drag()
            subprocess.run(["/usr/bin/open", "-g", FINDER_DIR], timeout=5)
            time.sleep(0.6)
        place("finder")
    try:
        osa('''tell application "Finder"
            set w to window "finder"
            set current view of w to icon view
            set arrangement of icon view options of w to not arranged
            set names to {"Inbox", "file01.txt", "file02.txt", "file03.txt", "file04.txt", "file05.txt", "file06.txt", "file07.txt", "file08.txt", "file09.txt", "file10.txt", "file11.txt", "file12.txt"}
            repeat with idx from 1 to count of names
                set nm to item idx of names
                if exists item nm of w then
                    set col to (idx - 1) mod 5
                    set rw to (idx - 1) div 5
                    set position of item nm of w to {66 + col * 112, 46 + rw * 112}
                end if
            end repeat
        end tell''', timeout=6)
    except Exception:
        _unstick_finder_drag()


def finder_drag(S, i, rng, fault, mode):
    restored = []
    for f in os.listdir(f"{FINDER_DIR}/Inbox"):
        if f.startswith("."):
            continue
        shutil.move(f"{FINDER_DIR}/Inbox/{f}", f"{FINDER_DIR}/{f}")
        restored.append(f)
    if restored:
        time.sleep(0.5)  # let Finder show the restored files
        # Return each restored file to its dedicated grid slot so Finder never stacks it on a neighbor.
        lines = "\n".join(
            f'if exists item "{f}" of w then set position of item "{f}" of w to {{{FINDER_SLOTS[f][0]}, {FINDER_SLOTS[f][1]}}}'
            for f in restored if f in FINDER_SLOTS
        )
        if lines:
            try:
                osa(f'tell application "Finder"\nset w to window "finder"\n{lines}\nend tell', timeout=5)
            except Exception:
                pass
        time.sleep(0.25)
    want = f"file{rng.randrange(1, 13):02d}.txt"
    o, obs_ms = S.observe()
    dest = element(o, "file01.txt" if want != "file01.txt" else "file02.txt") if fault else element(o, "Inbox")
    t0 = time.monotonic()
    r, ms, used = S.act(o, {"action": "drag", "from": element(o, want), "to": dest}, mode=mode)
    eff = None
    while time.monotonic() - t0 < 3.0:
        if os.path.exists(f"{FINDER_DIR}/Inbox/{want}"):
            eff = (time.monotonic() - t0) * 1000
            break
        time.sleep(0.02)
    ok = eff is not None and not os.path.exists(f"{FINDER_DIR}/{want}")
    return dict(ok=ok, reason="" if ok else f"{want} not in Inbox after 3 s; Inbox={os.listdir(FINDER_DIR + '/Inbox')}",
                act_ms=ms, effect_ms=eff, obs_ms=obs_ms, mode=used, receipt=r)


def t_drag_finder_bg(S, pg, i, rng, fault):
    return finder_drag(S, i, rng, fault, "background")


def t_drag_finder_fg(S, pg, i, rng, fault):
    return finder_drag(S, i, rng, fault, "foreground")


SWITCH_TARGETS = ["safari", "textedit"]  # TextEdit is fullscreen on its own Space; Safari is on the desktop Space


class SwitchSession:
    def __init__(self, build, app):
        self.d = launch_driver(BUILDS[build])
        self.leases = {}
        for a in SWITCH_TARGETS:
            s = self.d.call("start", {"session_id": f"bench-switch-{a}", "app_id": BUNDLE[a], "permission_fingerprint": "bench"})
            wid = next(w["window_id"] for w in self.d.call("windows", {"lease_id": s["lease_id"]}) if w["title"] == WIN[a])
            self.leases[a] = (s["lease_id"], wid)

    def close(self):
        self.d.close()


def t_switch(S, pg, i, rng, fault):
    # Previous trial (or setup) left the other app in front, so every trial crosses a Space.
    app = SWITCH_TARGETS[(i + 1) % 2]  # trial 1 goes to Safari: setup leaves fullscreen TextEdit in front
    other = SWITCH_TARGETS[i % 2]
    L, wid = S.leases[other if fault else app]
    expect_pid, expect_wid = PIDS[app], S.leases[app][1]
    if ax("front")["pid"] == expect_pid:  # precondition: a real cross-Space switch; set up untimed if needed
        Lo, wo = S.leases[other]
        S.d.call("observe", {"lease_id": Lo, "window_id": wo})
        try:
            fg = S.d.call("foreground", {"lease_id": Lo, "window_id": wo, "reason": "setup", "max_duration_ms": 2000})
            S.d.call("end_foreground", {"lease_id": Lo, "foreground_id": fg["foreground_id"]})
        except RuntimeError:
            pass
        time.sleep(0.8)
        if ax("front")["pid"] == expect_pid:
            return dict(ok=False, invalid=True, reason="precondition: target already in front, setup switch failed",
                        act_ms=None, effect_ms=None, obs_ms=None, mode="", receipt={}, detail=f"to {app}")
    c0 = cursor()
    probe = subprocess.Popen([f"{HERE}/bin/axprobe", "waitswitch", str(expect_pid), str(expect_wid), "3000"], stdout=subprocess.PIPE, text=True)
    t0n = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
    t0 = time.monotonic()
    o = S.d.call("observe", {"lease_id": L, "window_id": wid, "include_screenshot": True})
    obs_ms = (time.monotonic() - t0) * 1000
    err = ""
    try:
        fg = S.d.call("foreground", {"lease_id": L, "window_id": wid, "reason": "open_app", "max_duration_ms": 2000})
        S.d.call("end_foreground", {"lease_id": L, "foreground_id": fg["foreground_id"], "reason": "open_app_done"})
    except RuntimeError as e:
        err = str(e)[:200]
    ms = (time.monotonic() - t0) * 1000
    res = json.loads(probe.communicate(timeout=10)[0])
    c1 = cursor()
    if abs(c1[0] - c0[0]) + abs(c1[1] - c0[1]) > 2:
        warp(c0)
    ok = bool(res.get("ok"))  # the app treats a landed switch as raised even when foreground() errors
    eff = (res["t_ns"] - t0n) / 1e6 if res.get("ok") else None
    reason = (f"driver error but switch landed: {err}" if err else "") if ok else (err or f"front pid {res.get('front_pid')} / window {expect_wid} not on screen in 3 s (want {app})")
    time.sleep(0.4)
    return dict(ok=ok, reason=reason, act_ms=ms, effect_ms=eff, obs_ms=obs_ms, mode="foreground", receipt={}, detail=f"to {app}")


ROWS = {
    "click/safari-point": ("safari", t_click_safari, Session),
    "click/finder-element": ("finder", t_click_finder, Session),
    "type200/textedit": ("textedit", t_type_textedit, Session),
    "type200/safari": ("safari", t_type_safari, Session),
    "key/safari": ("safari", t_key_safari, Session),
    "scroll/safari": ("safari", t_scroll_safari, Session),
    "drag/safari": ("safari", t_drag_safari, Session),
    "drag/finder-bg": ("finder", t_drag_finder_bg, Session),
    "drag/finder-fg": ("finder", t_drag_finder_fg, Session),
    "switch/space": ("safari", t_switch, SwitchSession),
}


def setup(apps):
    for a in apps:
        name = {"safari": "Safari", "textedit": "TextEdit", "finder": "Finder"}[a]
        PIDS[a] = pid_of(name)
    if "textedit" in apps and not [x for x in ax("wins", PIDS["textedit"]) if x["title"] == WIN["textedit"] and not x["fullscreen"]]:
        set_fullscreen(False)
    for a in apps:
        place(a)


def set_fullscreen(on):
    if not on:  # AX only lists windows on the current Space; a CLI activate does not switch Spaces, the driver does
        d = launch_driver(BUILDS["after"])
        try:
            L = d.call("start", {"session_id": "bench-cleanup", "app_id": BUNDLE["textedit"], "permission_fingerprint": "bench"})["lease_id"]
            wid = next(w["window_id"] for w in d.call("windows", {"lease_id": L}) if w["title"] == WIN["textedit"])
            d.call("observe", {"lease_id": L, "window_id": wid})
            fg = d.call("foreground", {"lease_id": L, "window_id": wid, "reason": "cleanup", "max_duration_ms": 2000})
            d.call("end_foreground", {"lease_id": L, "foreground_id": fg["foreground_id"]})
        finally:
            d.close()
        time.sleep(1.5)
    ax("fullscreen", PIDS["textedit"], WIN["textedit"], 1 if on else 0)
    time.sleep(2.5)
    if not on:
        place("textedit")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--per", type=int, default=5)
    ap.add_argument("--rows", default=",".join(ROWS))
    ap.add_argument("--fault", action="store_true", help="plant a wrong target/text; every trial must fail")
    ap.add_argument("--builds", default="before,after")
    ap.add_argument("--out", default=f"{HERE}/results/trials.csv")
    ap.add_argument("--seed", type=int, default=17)
    ap.add_argument("--targets", action="store_true", help="test attended drivers and check candidate budgets")
    a = ap.parse_args()
    global launch_driver
    launch_driver = partial(Driver, attended=a.targets)
    if a.targets and (a.fault or a.builds != "before,after" or a.rows != ",".join(ROWS)
                      or a.rounds < 6 or a.per < 5 or os.path.exists(a.out)):
        ap.error("--targets requires both builds, all rows, at least 6 rounds of 5, and a new --out file")
    rng = random.Random(a.seed)
    rows = a.rows.split(",")
    apps = list(dict.fromkeys([ROWS[r][0] for r in rows] + (["textedit"] if "switch/space" in rows else [])))
    setup(apps)
    front0 = ax("front")
    pg = Page() if "safari" in apps else None
    if pg is not None:
        pg.command("state")
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    new = not os.path.exists(a.out)
    f = open(a.out, "x" if a.targets else "a", newline="")
    w = csv.writer(f)
    if new:
        w.writerow(["run", "row", "build", "round", "trial", "fault", "ok", "act_ms", "effect_ms", "observe_ms",
                    "mode", "receipt_effect", "receipt_code", "reason", "detail", "foreign_windows", "invalid"]
                   + (["delivery_uncertain"] if a.targets else []))
        # ok is decided only by the independent oracle; receipt_* are what the driver claimed
    run = time.strftime("%Y%m%dT%H%M%S")
    builds = a.builds.split(",")
    try:
        for row in rows:
            app, fn, Sess = ROWS[row]
            if row == "switch/space":
                set_fullscreen(True)
            if row.startswith("drag/finder"):
                for fn_name in os.listdir(f"{FINDER_DIR}/Inbox"):
                    if not fn_name.startswith("."):
                        shutil.move(f"{FINDER_DIR}/Inbox/{fn_name}", f"{FINDER_DIR}/{fn_name}")
                time.sleep(0.5)
                reset_finder_grid()
                time.sleep(0.3)
            n = 0
            for rd in range(a.rounds):
                order = builds if rd % 2 == 0 else builds[::-1]
                for b in order:
                    if row.startswith("drag/finder"):
                        reset_finder_grid()
                        time.sleep(0.2)
                    # Pair the same target, text, direction and key sequence across binaries.
                    if a.targets:
                        rng = random.Random(f"{a.seed}/{row}/{rd}")
                    S = Sess(b, app)
                    try:
                        for k in range(a.per):
                            n += 1
                            trial = rd * a.per + k + 1 if a.targets else n
                            foreign = ";".join(ax("foreign", "x", *WIN.values()))
                            try:
                                res = fn(S, pg, trial, rng, a.fault)
                            except Exception as e:  # a crash is a failed trial, never a skipped one
                                res = dict(ok=False, reason=f"harness/driver error: {str(e)[:200]}", act_ms=None,
                                           effect_ms=None, obs_ms=None, mode="", receipt={})
                            rc = res.get("receipt") or {}
                            w.writerow([run, row, b, rd, trial, int(a.fault), int(res["ok"]),
                                        f"{res['act_ms']:.1f}" if res["act_ms"] is not None else "",
                                        f"{res['effect_ms']:.1f}" if res["effect_ms"] is not None else "",
                                        f"{res['obs_ms']:.1f}" if res["obs_ms"] is not None else "",
                                        res["mode"], rc.get("effect", ""), rc.get("code", ""), res["reason"], res.get("detail", ""), foreign, int(res.get("invalid", False))]
                                       + ([int(rc.get("delivery_uncertain", False))] if a.targets else []))
                            f.flush()
                            print(f"{row:22s} {b:6s} #{trial:3d} ok={int(res['ok'])} act={res['act_ms'] and round(res['act_ms'])} "
                                  f"eff={res['effect_ms'] and round(res['effect_ms'])} {res['reason'][:90]}", flush=True)
                    finally:
                        S.close()
            if row == "switch/space":
                set_fullscreen(False)
    finally:
        f.close()
        if "textedit" in apps and not [x for x in ax("wins", PIDS["textedit"]) if x["title"] == WIN["textedit"] and not x["fullscreen"]]:
            set_fullscreen(False)
        ax("activate", front0["pid"])
    if a.targets:
        from targets import check
        with open(a.out, newline="") as source:
            sys.exit(0 if check(csv.DictReader(source)) else 1)


if __name__ == "__main__":
    main()

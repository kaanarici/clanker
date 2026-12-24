#!/usr/bin/env python3
"""130 small web tasks from MiniWoB++ (MIT), in real Chrome with the real model, driver and screen.

  bench/tasks/web.py                    all of them (about 20 minutes, 3 dollars)
  bench/tasks/web.py click-pie copy-paste --label mine
  bench/tasks/web.py --app build/Clanker.app --label mine --resume     go on where it stopped

The files, the seed (1) and the size (200%) are those of the runs LiveStage publishes at https://livestage.lexmount.io, so
the scores compare. A task counts when the page itself gives full marks, once, within a minute. Some can't be won: a
few want a point exact to the pixel, one rejects the right date, three want a password typed, which Clanker won't do.
"""
import argparse, json, statistics, sys, time
import desk
from desk import WORK, Ask, Chrome, sh

SOURCE, PIN = "https://github.com/Farama-Foundation/MiniWoB-plusplus", "b128d8472480aa7df5152d87d3b4f0d5995eaa7d"
START = """(() => { document.title = 'Task';
  document.head.append(Object.assign(document.createElement('style'), {textContent: '#reward-display,#click-canvas,#sync-task-cover{display:none!important}'}));
  core.EPISODE_MAX_TIME = 300000; Math.seedrandom(1); core.startEpisodeReal(); window.graded = null;
  const end = core.endEpisode; core.startEpisode = () => {};   // one try, and nothing says how it went
  core.endEpisode = function (score) { if (!window.graded) { window.graded = {score, at: Date.now()}; end.apply(this, arguments) } };
  const words = core.getUtterance ? core.getUtterance() : document.getElementById('query').textContent;
  return typeof words === 'string' ? words : words.utterance })()"""


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*")
    ap.add_argument("--app", type=desk.Path, default=desk.ROOT / "build/Clanker.app")
    ap.add_argument("--label", default="run")
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--record", action="store_true", help="note the result for the release check")
    ap.add_argument("--speak", action="store_true", help="say the task instead of typing it")
    a = ap.parse_args()
    source = desk.ROOT / ".build/miniwob"
    if not source.exists():
        sh("git", "init", "-q", source); sh("git", "-C", source, "fetch", "-q", "--depth", "1", SOURCE, PIN, timeout=300)
    if sh("git", "-C", source, "checkout", "-q", PIN) or not (source / "miniwob/html/miniwob").exists(): sys.exit(f"Could not fetch {SOURCE}")
    logs = desk.ROOT / ".build/tasks" / a.label
    logs.mkdir(parents=True, exist_ok=True)
    results = logs / "web.json"
    rows = json.loads(results.read_text()) if a.resume and results.exists() else []
    names = a.names or sorted(p.stem for p in (source / "miniwob/html/miniwob").glob("*.html"))
    site, chrome = desk.serve(source / "miniwob/html", 8131), Chrome(9334, zoom=2, frame=(0, 30, 1800, 1139))
    try:
        for name in names:
            if any(r["task"] == name for r in rows): continue
            chrome.go(f"{site}/miniwob/{name}.html")
            words = " ".join(chrome.js(START).split())
            chrome.front()
            got = Ask(words, a.app.resolve(), logs, name, approve=True, speak=a.speak)
            time.sleep(0.25)
            graded = chrome.js("window.graded") or {}
            chrome.picture(logs / f"{name}.jpg")
            seconds = round(graded["at"] / 1000 - got.began, 1) if graded else None
            rows.append(dict(task=name, words=words, score=graded.get("score", 0), solved=seconds, seconds=got.seconds, replies=got.replies, cost=got.cost, refused=got.refused))
            results.write_text(json.dumps(rows, indent=1))
            print(f"{'ok  ' if rows[-1]['score'] >= 1 else 'MISS'} {name:28} score {rows[-1]['score']:.2f}  done after {seconds} s, over after {got.seconds} s  {got.replies} replies  ${got.cost:.3f}", flush=True)
    finally:
        chrome.quit()
    won = [r for r in rows if r["score"] >= 1]
    if a.record and len(rows) == 130: desk.record("web", rows, [r["score"] >= 1 for r in rows])
    if won: print(f"{len(won)} of {len(rows)} with full marks, half of them within {statistics.median(r['solved'] for r in won):.1f} s, ${sum(r['cost'] for r in rows):.2f}. Logs: {logs}")


if __name__ == "__main__":
    main()

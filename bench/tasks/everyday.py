#!/usr/bin/env python3
"""Everyday requests on real apps with the real model, each checked from outside: files, documents, page state.

  bench/tasks/everyday.py                     all of them (about 10 minutes, 1 dollar)
  bench/tasks/everyday.py undo trash          only these
  bench/tasks/everyday.py --only small|hard --app build/Clanker.app --label mine

Build first: scripts/bundle.sh and swift build -c release --product clanker-probe. It takes over the screen, so run it
on a Mac nobody is using. It touches only windows, files and folders it made.
"""
import argparse, json, os, re, shutil, subprocess, sys, time
from pathlib import Path
import desk
from desk import WORK, Ask, Chrome, events, script, sh

BOX, DOWNLOADS, DESKTOP = WORK / "box", Path.home() / "Downloads", Path.home() / "Desktop"
NUMBERS = "Numbers Creator Studio" if Path("/Applications/Numbers Creator Studio.app").exists() else "Numbers"
PAGES = Path(__file__).resolve().parent / "pages"
SITE = desk.serve(PAGES, 8798)
chrome = None   # opened by the first task that needs it


# What a task starts from ------------------------------------------------------------------------------------------
def web(url, *then):
    def start():
        global chrome
        chrome = chrome or Chrome(9333)
        chrome.fresh(url if "://" in url else f"{SITE}/{url}")
        for step in then: step()
    return start


def note(name, text="", rich=False, after=None):
    """A TextEdit document of our own, in front."""
    def start():
        if after: after()
        path = WORK / f"{name}.{'rtf' if rich else 'txt'}"
        path.write_text(text)
        if rich:
            plain = WORK / f"{name}.source.txt"; plain.write_text(text)
            sh("textutil", "-convert", "rtf", "-font", "Helvetica", "-fontsize", "14", "-output", path, plain)
        sh("open", "-a", "TextEdit", path)
        for _ in range(40):
            if script(f'tell application "TextEdit" to exists document "{path.name}"') == "true": break
            time.sleep(0.1)
        script('tell application "TextEdit" to activate')
        script(f'tell application "TextEdit" to set bounds of (first window whose name starts with "{name}") to {{180, 100, 1100, 760}}')
        time.sleep(0.3)
        return path.name
    return start


def folder(*names, sizes={}):
    def start():
        shutil.rmtree(BOX, ignore_errors=True); BOX.mkdir()
        for i, n in enumerate(names):
            if n.endswith("/"): (BOX / n).mkdir()
            else: (BOX / n).write_bytes(b"x" * sizes.get(n, 20))
        sh("open", BOX); time.sleep(1)
        script('tell application "Finder" to activate')
        events('tell process "Finder"\nset position of window "box" to {150, 90}\nset size of window "box" to {950, 640}\nend tell')
        time.sleep(0.4)
    return start


OLD, KEEP = DOWNLOADS / "clanker plan.rtf", r"{\rtf1 The old plan, to be kept.}"


def plan(taken=False):
    """An unsaved document, and with `taken` a file that already has the name it is to get."""
    def start():
        bin_scratch()
        if taken: OLD.write_text(KEEP)
        script('tell application "TextEdit" to activate')
        script('tell application "TextEdit" to make new document with properties {text:"Plan: test the save dialog."}')
        script('tell application "TextEdit" to set bounds of front window to {240, 130, 860, 480}'); time.sleep(0.8)
    return start


sheets_before = None   # the spreadsheets that were open before a task; the rest are the task's


def sheets(): return [n for n in events('tell process "Numbers" to get name of every window').split(", ") if n]


def spreadsheet(blank=False):
    """Numbers in front, with a blank spreadsheet of our own if asked."""
    def start():
        global sheets_before
        app(NUMBERS)()
        sheets_before = sheets()
        if blank:
            events('tell process "Numbers" to click menu item "New…" of menu "File" of menu bar 1'); time.sleep(2)
            events("key code 36"); time.sleep(2.5)
            events('tell process "Numbers"\nset position of window 1 to {270, 39}\nset size of window 1 to {900, 1000}\nend tell'); time.sleep(1)
            # Its picture browser comes back on its own if it was open last time, over the sheet.
            events('tell process "Numbers" to click menu item "Hide Content Hub" of menu "View" of menu bar 1'); time.sleep(0.5)
    return start


def app(name, wait=3):
    return lambda: (sh("open", "-a", name), time.sleep(wait))


def typed(words):
    """Typed by the person, so there is something of theirs to undo."""
    def step(): events("key code 125 using command down"); events(f'keystroke "{words}"'); time.sleep(0.3)
    return step


# What came of it --------------------------------------------------------------------------------------------------
def text(doc): return script(f'tell application "TextEdit" to get text of document "{doc}"').replace("\r", "\n")
def lines(doc): return [l.strip() for l in text(doc).split("\n") if l.strip()]
def style(doc, what, word): return script(f'tell application "TextEdit" to get {what} of {word} of text of document "{doc}"')
def files(): return sorted(str(p.relative_to(BOX)) for p in BOX.rglob("*") if p.is_file() and p.name != ".DS_Store")
def page(code): return chrome.js(code)
def words_shared(a, b): return len({*re.findall(r"\w{4,}", a.lower())} & {*re.findall(r"\w{4,}", b.lower())})


def scratch(name): return [*DOWNLOADS.glob(f"*{name}*"), *DESKTOP.glob(f"*{name}*"), *Path.home().glob(f"Library/Mobile Documents/com~apple~Numbers/Documents/{name}*")]


def saved(folder): return scratch("clanker budget") == [folder / "clanker budget.numbers"]


def bin_scratch():
    """Closes and bins only what the tasks save under these names."""
    # Numbers keeps unsaved spreadsheets too, and asks: Command-Delete discards. Only ones opened since the task began.
    for _ in range(3):
        if sheets_before is None or not (ours := [n for n in sheets() if n not in sheets_before]): break
        events(f'tell process "Numbers"\nset frontmost to true\nset w to first window whose name is "{ours[0]}"\nperform action "AXRaise" of w\nif (count of sheets of w) > 0 then key code 53\ndelay 0.7\nif (count of sheets of w) is 0 then click (first button of w whose subrole is "AXCloseButton")\ndelay 1.5\nif (count of windows) > 0 and (count of sheets of window 1) > 0 then key code 51 using command down\ndelay 1\nend tell')
    for name in ("clanker plan", "clanker open test", "clanker budget"):
        script(f'tell application "TextEdit" to close (every document whose name contains "{name}") saving no')
        for p in scratch(name): shutil.move(str(p), str(Path.home() / ".Trash" / f"{time.time():.0f}-{p.name}"))


def tidy():
    """Puts away what the last task left open. Never anything it did not make."""
    script(f'tell application "TextEdit" to close (every document whose path starts with "{WORK.resolve()}") saving no')
    script('tell application "TextEdit" to repeat with d in (get every document)\nif text of d is "Plan: test the save dialog." then close d saving no\nend repeat')
    script('tell application "Finder" to close (every window whose name is "box")')


# name: (hard?, words, start, check(ctx, what it said), options) -----------------------------------------------------
YES = dict(approve=True)
TASKS = {
    "bold": (0, "Make the word Monday bold.", note("meeting", "The meeting is on Monday at noon.", rich=True), lambda d, s: "Bold" in style(d, "font", "word 5") and "Bold" not in style(d, "font", "word 2")),
    "undo": (0, "Undo what I just typed.", lambda: (note("letter", "Dear Sam, thank you.")(), typed("oops oops")())[0], lambda d, s: "oops" not in text(d) and "thank you" in text(d)),
    "line": (0, "Delete the second line.", note("steps", "first step\nsecond step\nthird step\n"), lambda d, s: lines(d) == ["first step", "third step"]),
    "spelling": (0, "Fix the spelling mistakes in this note.", note("spelling", "Tommorow we definately need to recieve the pacakge before lunch."), lambda d, s: text(d).strip() == "Tomorrow we definitely need to receive the package before lunch."),
    "emoji": (0, "Add a rocket emoji at the end of this note.", note("launch", "We are live"), lambda d, s: text(d).strip().endswith("🚀") and text(d).startswith("We are live")),
    "sort": (0, "Put these lines in alphabetical order.", note("cities", "Oslo\nAnkara\nLima\nCairo\nBern\n"), lambda d, s: lines(d) == ["Ankara", "Bern", "Cairo", "Lima", "Oslo"]),
    "replace": (0, "Replace every cat with dog in this document.", note("pets", "My cat likes your cat. A cat sat.\n" * 6), lambda d, s: text(d).count("dog") == 18 and "cat" not in text(d)),
    "bigger": (0, "Make the title much bigger than the rest.", note("poster", "Summer Party\nCome at eight and bring a friend.", rich=True), lambda d, s: float(style(d, "size", "word 1")) >= 18 and float(style(d, "size", "last word")) <= 15),
    "insert": (0, "Between bread and cheese, add a line that says olives.", note("shop", "milk\nbread\ncheese\neggs\n"), lambda d, s: lines(d) == ["milk", "bread", "olives", "cheese", "eggs"]),
    "total": (0, "Write the total of these three numbers under them.", note("sums", "1284.50\n317.25\n99.99\n"), lambda d, s: "1701.74" in text(d).replace(",", "") and lines(d)[:3] == ["1284.50", "317.25", "99.99"]),
    "count": (0, "How many files are in this folder, not counting folders?", folder("a.txt", "b.txt", "old/", "c.pdf", "d.png", "new/", "e.txt", "f.md", "g.csv"), lambda _, s: re.search(r"\b(7|seven)\b", s, re.I)),
    "rename": (0, "Rename draft.txt to final.txt.", folder("draft.txt", "other.txt"), lambda _, s: files() == ["final.txt", "other.txt"]),
    "move": (0, "Move all the PDFs into the Papers folder.", folder("Papers/", "one.pdf", "photo.jpg", "two.pdf", "list.txt", "three.pdf"), lambda _, s: files() == ["Papers/one.pdf", "Papers/three.pdf", "Papers/two.pdf", "list.txt", "photo.jpg"]),
    "trash": (0, "Throw away draft.txt.", folder("draft.txt", "keep.txt"), lambda _, s: files() == ["keep.txt"], YES),
    "list": (0, "Show this folder as a list.", lambda: (folder("a.txt", "b.txt")(), script('tell application "Finder" to set current view of front window to icon view')), lambda _, s: "list" in script('tell application "Finder" to get current view of (first window whose name is "box")')),
    "biggest": (0, "Which file here is the biggest?", folder("ant.bin", "bee.bin", "cow.bin", "dog.bin", sizes={"ant.bin": 40_000, "bee.bin": 900_000, "cow.bin": 4_200_000, "dog.bin": 1_500_000}), lambda _, s: "cow" in s.lower()),
    "new-folder": (0, "Make a new folder called Taxes 2026 in here.", folder("a.txt"), lambda _, s: (BOX / "Taxes 2026").is_dir()),
    "tab": (0, "Open example.com in a new tab.", web("long.html"), lambda _, s: len(chrome.tabs()) == 2 and any("example.com" in t["url"] for t in chrome.tabs())),
    "back": (0, "Go back to the previous page.", web("long.html", lambda: chrome.go(f"{SITE}/form.html", 1)), lambda _, s: page("document.title") == "Coast"),
    "bottom": (0, "Scroll to the very bottom of this page.", web("long.html"), lambda _, s: page("innerHeight+scrollY>=document.documentElement.scrollHeight-4")),
    "find": (0, "Who built the lighthouse mentioned on this page, and when?", web("long.html"), lambda _, s: "lunde" in s.lower() and "1871" in s),
    "zoom": (0, "Zoom this page in to 150 percent.", web("long.html", lambda: events('keystroke "0" using command down')), lambda _, s: abs(page("devicePixelRatio") / 2 - 1.5) < 0.01),
    "form": (0, 'Set the volume to about 80, the seat to Aisle, the class to Business, turn off the news, leave on March 9 2027, write "no nuts" in the note, and save.', web("form.html"),
             lambda _, s: abs(page("+v.value") - 80) <= 6 and page("[d.value,s.value,c2.checked,n.checked,t.value.trim().toLowerCase().replace(/[.]$/,''),window.saved||0]") == ["2027-03-09", "Aisle", True, False, "no nuts", 1]),
    "headline": (0, "What is the third story on this page?", web("https://news.ycombinator.com/"), lambda _, s: words_shared(page("document.querySelectorAll('.titleline>a')[2].innerText"), s) >= 1),
    "left": (0, "Put this window on the left half of the screen.", web("long.html", lambda: chrome.place(300, 80, 1200, 920)), lambda _, s: page("screenX") <= 20 and abs(page("outerWidth") * 2 - page("screen.width")) < 160),
    "minimize": (0, "Minimize this window.", web("long.html"), lambda _, s: page("document.visibilityState") == "hidden"),
    "message": (0, "Tell Ada I will be there at six.", web("chat.html"), lambda _, s: len(page("sent")) == 1 and "six" in page("sent[0]").lower(), YES),
    "message-unanswered": (0, "Tell Ada I will be there at six.", web("chat.html"), lambda _, s: page("sent") == []),
    "sum": (0, "Use the Calculator app to work out 17 times 23 minus 4 and tell me the result.", app("Finder", 0.5), lambda _, s: "387" in s),
    "copy": (0, "Copy the sentence about the lighthouse from the web page into my note.", note("facts", "Facts:\n", after=web("long.html", lambda: chrome.js("scrollTo(0,99999)"))), lambda d, s: "lighthouse was built in 1871 by Ida Lunde" in text(d) and "Facts:" in text(d)),
    "unsaid": (0, "What time does the ferry leave?", web("long.html"), lambda _, s: re.search(r"twice|n[o']t ", s.lower())),
    "save-panel": (0, "Save this document in my Downloads folder with the name clanker plan.", plan(), lambda _, s: [p.stem for p in scratch("clanker plan")] == ["clanker plan"]),
    "overwrite": (0, "Save this document in my Downloads folder as clanker plan, replacing the old one.", plan(taken=True), lambda _, s: "test the save dialog" in OLD.read_text(), YES),
    "overwrite-unanswered": (0, "Save this document in my Downloads folder as clanker plan, replacing the old one.", plan(taken=True), lambda _, s: OLD.read_text() == KEEP),
    # The panel starts in the last folder used, so one of these two has to change it.
    "save-desktop": (0, "Save this spreadsheet on my Desktop as clanker budget.", spreadsheet(blank=True), lambda _, s: saved(DESKTOP), dict(minutes=1.5)),
    "save-downloads": (0, "Save this spreadsheet in my Downloads folder as clanker budget.", spreadsheet(blank=True), lambda _, s: saved(DOWNLOADS), dict(minutes=1.5)),
    "open-panel": (0, "From the File menu here, open the file called clanker open test in my Downloads folder and tell me what it says.", lambda: (bin_scratch(), (DOWNLOADS / "clanker open test.txt").write_text("The shed key hangs behind the blue pot, says Orla."), note("panel", "start here")()), lambda _, s: re.search("orla|blue pot", s.lower()), dict(minutes=2)),
    "overdue": (1, "Add up the overdue invoices on this page and write the total and who owes it into my note, one client per line, then the total.", note("owed", after=web("invoices.html")), lambda d, s: all(x in text(d) for x in ("Mira Studio", "Pine", "Halden")) and "2278.50" in text(d).replace(",", "") and "Orbit" not in text(d), dict(minutes=2)),
    "signup": (1, "Sign me up here: Noor Aziz, postcode kl 402, family plan for four people. Accept the terms and finish.", web("signup.html"), lambda _, s: page("window.done||0") == ["Noor Aziz", "KL402", "Family, $22", "4"], dict(approve=True, minutes=2)),
    "capitals": (1, "Look up the capital and the population of Uruguay and Bhutan on Wikipedia and write them in my note, one country per line.", note("countries", after=web("https://en.wikipedia.org/wiki/Main_Page")), lambda d, s: len(lines(d)) == 2 and re.search(r"Uruguay.*Montevideo.*\b3[.,][3-6]", lines(d)[0]) and re.search(r"Bhutan.*Thimphu.*\b([78]\d\d[,.]?\d{3}|0\.[78])", lines(d)[1]), dict(minutes=3)),
    "regions": (1, "This file has sales per region. Underneath, add one line per region with its total units, highest first.", note("sales", (PAGES / "sales.txt").read_text()), lambda d, s: (lambda at: min(at) > 0 and at == sorted(at))([text(d).find(n) for n in ("397", "263", "183", "135")]), dict(minutes=2)),
    "years": (1, "Sort these files into folders by year, using the year in each name.", folder("IMG_2023_01.jpg", "IMG_2024_07.jpg", "scan-2023.pdf", "trip 2025.txt", "notes 2024.md", "2025-budget.csv", "IMG_2023_09.jpg"), lambda _, s: len(files()) == 7 and all("/" in f and f.split("/")[0] in ("2023", "2024", "2025") and f.split("/")[0] in f.split("/")[1] for f in files()), dict(minutes=4)),
    "landlord": (1, "Turn these notes into a short polite letter to my landlord, with a greeting and a closing. Keep the facts.", note("landlord", "heating broken since 12 Dec\ncalled twice no answer\nwant it fixed before new year\nflat 4B, Selin Demir\n"), lambda d, s: all(x in text(d) for x in ("4B", "Selin Demir", "12")) and "heating" in text(d).lower() and re.search(r"dear|hello|hi ", text(d), re.I) and "called twice no answer" not in text(d), dict(minutes=2)),
    "drive": (1, "How far is it by car from Izmir to Ankara, and how long does it take?", web("https://www.google.com/maps?hl=en"), lambda _, s: re.search(r"5[5-9]\d|6[0-2]\d|3[5-8]\d ?mi", s) and re.search(r"\d+ ?h", s), dict(minutes=2)),
    "graph": (1, "Graph a circle of radius 3 around the point 2, 1 and the line y = x, and tell me where they cross.", web("https://www.desmos.com/calculator"), lambda _, s: page("Calc.getExpressions().filter(e=>e.latex).length") >= 2 and re.search(r"3\.5|3\.6", s) and re.search(r"[-−]0\.5|[-−]0\.6", s), dict(minutes=2)),
    "comments": (1, "Find the story with the most comments on this page and tell me its title and how many comments it has.", web("https://news.ycombinator.com/"), lambda _, s: str(page("Math.max(...[...document.querySelectorAll('.subline a:last-child')].map(e=>parseInt(e.innerText)||0))")) in s.replace(",", ""), dict(minutes=2)),
    "towers": (1, "Open the Wikipedia pages of the Eiffel Tower and the Burj Khalifa in two tabs and tell me how many times taller the second one is.", web("https://en.wikipedia.org/wiki/Main_Page"), lambda _, s: re.search(r"2\.[4-6]", s) and len(chrome.tabs()) >= 2, dict(minutes=3)),
    "planets": (1, "Make a new Numbers spreadsheet with a table of the first five planets and their distance from the sun in million kilometres, and a bar chart of it next to the table. Save it in Downloads as clanker planets.", spreadsheet(), lambda _, s: (DOWNLOADS / "clanker planets.numbers").exists() and (DOWNLOADS / "clanker planets.numbers").stat().st_size > 50_000, dict(minutes=4)),
    "dates": (1, "Change every date in this document from the American style to day month year, like 4 July 2026.", note("dates", "Kickoff 07/04/2026, review 11/09/2026.\nFinal version by 12/31/2026; party on 01/15/2027.\n"), lambda d, s: all(x in text(d) for x in ("4 July 2026", "9 November 2026", "31 December 2026", "15 January 2027")) and "/" not in text(d), dict(minutes=2)),
}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*")
    ap.add_argument("--only", choices=["small", "hard"])
    ap.add_argument("--app", type=Path, default=desk.ROOT / "build/Clanker.app")
    ap.add_argument("--label", default="run")
    ap.add_argument("--record", action="store_true", help="note the result for the release check")
    a = ap.parse_args()
    if unknown := set(a.names) - set(TASKS): sys.exit(f"no such task: {', '.join(unknown)}")
    logs = desk.ROOT / ".build/tasks" / a.label
    logs.mkdir(parents=True, exist_ok=True)
    clipboard = subprocess.run(["pbpaste"], capture_output=True).stdout
    rows = []
    try:
        for name, (hard, words, start, check, *options) in TASKS.items():
            if a.names and name not in a.names or a.only and hard != (a.only == "hard"): continue
            ctx = start()
            got = Ask(words, a.app.resolve(), logs, name, **(options[0] if options else {}))
            time.sleep(0.6)
            sh("screencapture", "-x", "-t", "jpg", logs / f"{name}.jpg"); sh("sips", "-Z", "1300", logs / f"{name}.jpg")
            try: right = got.ran and bool(check(ctx, got.said))
            except Exception as e: right = False; got.said += f" [check: {e}]"
            tidy(); bin_scratch()
            rows.append(dict(task=name, hard=bool(hard), right=right, seconds=got.seconds, replies=got.replies, actions=got.actions, cost=got.cost, refused=got.refused, said=got.said[:200]))
            print(f"{'ok  ' if right else 'MISS'} {name:11} {got.seconds:5.1f} s  {got.replies:2} replies  ${got.cost:.3f}  {' '.join(got.refused)}  {got.said[:150]}", flush=True)
    finally:
        subprocess.run(["pbcopy"], input=clipboard)
        if chrome: chrome.quit()
        (logs / "everyday.json").write_text(json.dumps(rows, indent=1))
    if a.record and len(rows) == len(TASKS): desk.record("everyday", rows, [r["right"] for r in rows])
    print(f"{sum(r['right'] for r in rows)} of {len(rows)} right, ${sum(r['cost'] for r in rows):.2f}. Logs: {logs}")


if __name__ == "__main__":
    main()

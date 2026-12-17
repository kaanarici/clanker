#!/bin/sh
# Stale-screenshot bench: n runs of a slow-page click in Safari and a word typed in TextEdit, through the real
# controller, driver and capture. Opens its own Safari window and TextEdit document on the built-in display,
# closes them after. Usage: run.sh <probe-binary> [runs] — run under lockf ~/computah-live-program/screen.lock.
# Needs COMPUTAH_BINARY (the driver) in the environment.
set -e
PROBE=$1; RUNS=${2:-20}; PORT=8777; BASE=http://127.0.0.1:$PORT
cd "$(dirname "$0")"
python3 server.py $PORT & SERVER=$!
mkdir -p /tmp/loadwait && : > /tmp/loadwait/edit.txt
cleanup() {
  kill $SERVER 2>/dev/null
  osascript -e "tell application \"Safari\" to close (every window whose name starts with \"loadwait\")" \
            -e 'tell application "TextEdit" to close (every document whose name is "edit.txt") saving no' >/dev/null 2>&1 || true
}
trap cleanup EXIT
sleep 0.3
osascript -e "tell application \"Safari\" to make new document with properties {URL:\"$BASE/a?n=0\"}" \
          -e 'delay 1' -e 'tell application "Safari" to set bounds of (first window whose name starts with "loadwait") to {200, 120, 1100, 820}' \
          -e 'tell application "TextEdit" to open POSIX file "/tmp/loadwait/edit.txt"' \
          -e 'delay 1' -e 'tell application "TextEdit" to set bounds of (first window whose name is "edit.txt") to {1150, 120, 1750, 700}' >/dev/null
"$PROBE" --load-wait --case safari --runs "$RUNS" --url "$BASE" --shots /tmp/loadwait/shots || true
"$PROBE" --load-wait --case textedit --runs "$RUNS" --shots /tmp/loadwait/shots || true

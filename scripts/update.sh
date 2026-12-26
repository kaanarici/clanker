#!/bin/zsh
# Updates a Clanker you built from source: pulls the latest code, rebuilds, and relaunches it.
# Run from anywhere: scripts/update.sh
set -euo pipefail
cd "$(dirname "$0")/.."
echo "[1/3] Pulling the latest code…"
git pull --ff-only
echo "[2/3] Building…"
APP_BIN="$PWD/build/Clanker.app/Contents/MacOS/Clanker"
running=$(pgrep -f "^${APP_BIN}$" || true)
if [[ -n "$running" ]]; then
  for p in ${(f)running}; do
    kill -TERM "$p" 2>/dev/null || true
  done
  deadline=$((SECONDS + 5))
  while pgrep -f "^${APP_BIN}$" >/dev/null; do
    if (( SECONDS >= deadline )); then
      for p in ${(f)"$(pgrep -f "^${APP_BIN}$" || true)"}; do
        kill -9 "$p" 2>/dev/null || true
      done
      break
    fi
    sleep 0.2
  done
fi
scripts/bundle.sh
echo "[3/3] Relaunching…"
open build/Clanker.app
echo "Clanker is up to date."

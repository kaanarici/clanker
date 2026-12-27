#!/bin/zsh
# Updates a Clanker you built from source: pulls the latest code, rebuilds, and relaunches it.
# Run from anywhere: scripts/update.sh
set -euo pipefail
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
echo "[1/3] Pulling the latest code…"
git pull --ff-only
echo "[2/3] Building…"
APP_BIN="$PWD/build/Clanker.app/Contents/MacOS/Clanker"
find_running() {
  ps -ax -o pid=,comm= | awk -v target="$APP_BIN" '{ pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == target) print pid }'
}
running=$(find_running || true)
if [[ -n "$running" ]]; then
  for p in ${(f)running}; do
    kill -TERM "$p" 2>/dev/null || true
  done
  deadline=$((SECONDS + 5))
  while [[ -n "$(find_running || true)" ]]; do
    if (( SECONDS >= deadline )); then
      for p in ${(f)"$(find_running || true)"}; do
        kill -9 "$p" 2>/dev/null || true
      done
      break
    fi
    sleep 0.2
  done
fi
scripts/bundle.sh
echo "[3/3] Relaunching…"
open -n build/Clanker.app
echo "Clanker is up to date."

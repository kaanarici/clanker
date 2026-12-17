#!/bin/zsh
# Updates a Clanker you built from source: pulls the latest code, rebuilds, and relaunches it.
# Run from anywhere: scripts/update.sh
set -euo pipefail
cd "$(dirname "$0")/.."
echo "[1/3] Pulling the latest code…"
git pull --ff-only
echo "[2/3] Building…"
running=$(pgrep -f "build/Clanker.app/Contents/MacOS/Clanker" || true)
scripts/bundle.sh
echo "[3/3] Relaunching…"
if [[ -n "$running" ]]; then
  osascript -e 'tell application id "io.github.kaanarici.computah-live" to quit' || true
  while pgrep -f "build/Clanker.app/Contents/MacOS/Clanker" >/dev/null; do sleep 0.2; done
fi
open build/Clanker.app
echo "Clanker is up to date."

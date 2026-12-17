#!/bin/sh
# Runs real-app open/switch verification (TextEdit, Safari, Finder) on the laptop display
# while holding the shared screen lock for the whole batch.
set -eu
cd "$(dirname "$0")/.."

TRIALS_PER_APP="${TRIALS_PER_APP:-20}"
COMPUTAH_BINARY="${COMPUTAH_BINARY:-$HOME/computah-live-public/driver/target/release/computah}"
LOCK_FILE="${SCREEN_LOCK_FILE:-$HOME/computah-live-program/screen.lock}"

swift build -j 3 --product computah-live-probe
bin=$(swift build --show-bin-path)
out=$(mktemp -d)
tmphome=$(mktemp -d)
trap 'rm -rf "$out" "$tmphome"' EXIT

if [ -f "$bin/ComputahLiveCore.o" ]; then
    set -- -I "$bin" "$bin/ComputahLiveCore.o"
else
    set -- -I "$bin/Modules" "$bin"/ComputahLiveCore.build/*.swift.o
fi

swiftc -parse-as-library -target "$(uname -m)-apple-macosx26.0" \
    "$@" \
    scripts/NavRealAppCheck.swift -o "$out/NavRealAppCheck"

exec lockf "$LOCK_FILE" env \
    HOME="$tmphome" \
    TRIALS_PER_APP="$TRIALS_PER_APP" \
    COMPUTAH_BINARY="$COMPUTAH_BINARY" \
    "$out/NavRealAppCheck"

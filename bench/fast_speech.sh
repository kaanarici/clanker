#!/bin/zsh
# Use a fresh scratch directory. To compare builds, pass the same fixture directory to both.
set -euo pipefail
cd "${0:A:h:h}"
out="$(mktemp -d)"
audio="${1:-$out/audio}"
mkdir -p "$audio"
if [[ -z "${CLANKER_MODULES:-}" ]]; then
    swift build -j 1 --target ClankerCore
    CLANKER_MODULES="$(swift build --show-bin-path)"
fi
b="$CLANKER_MODULES"
objects=("$b"/ClankerCore.build/*.o(N))
if [[ -f "$b/ClankerCore.o" ]]; then objects=("$b/ClankerCore.o"); fi
xcrun swiftc -j 1 -swift-version 5 -target "$(uname -m)-apple-macos26.0" -parse-as-library -I "$b" -I "$b/Modules" bench/fast_speech.swift "$objects[@]" -o "$out/check"
echo "Audio fixtures in $audio"
"$out/check" "$audio"

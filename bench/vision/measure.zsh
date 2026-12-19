#!/bin/zsh -f
set -euo pipefail
umask 077
here=${0:A:h}
if [[ $# == 2 ]]; then
  tree=${1:A}
  [[ "$1" != --jpeg ]] || tree=--jpeg
  out=${2:A}
  [[ "$tree" == --jpeg || -d "$tree/Sources/ClankerCore" ]] || { print -u2 "Need a local Clanker source tree"; exit 2; }
  mkdir "$out"
  mkdir "$out"/{home,tmp,codex,claude,cache}
  exec env -i PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin HOME="$out/home" \
    CFFIXED_USER_HOME="$out/home" CODEX_HOME="$out/codex" CLAUDE_CONFIG_DIR="$out/claude" \
    TMPDIR="$out/tmp/" CLANG_MODULE_CACHE_PATH="$out/cache" SWIFT_MODULECACHE_PATH="$out/cache" \
    VECLIB_MAXIMUM_THREADS=1 /bin/zsh -f "$0" isolated "$tree" "$out" \
    "${VISION_MAIN:-$HOME/computah-live-public}" \
    "${VISION_TOOLS:-$HOME/software-factory/plugins/software-factory/tools}"
fi
[[ $# == 5 && "$1" == isolated && "$HOME" == "$3/home" ]] || { print -u2 "usage: zsh measure.zsh TREE NEW_RESULTS"; exit 2; }
tree=$2
cd "$3"
repo=$4
tools=$5
ref=de5964857f9f7c7d3588cd03195aba4aa497118b
print -r -- "$ref" "$tree" > inputs.txt
swiftc --version >> inputs.txt
cp "$here"/{Pixels.swift,Replay.swift,prepare.py,pairs.py,ACCEPTANCE.md,measure.zsh} .
python3 -B prepare.py "$repo" main-src "$ref"
if [[ "$tree" == --jpeg ]]; then
  git -C "$repo" show "$ref:Sources/ClankerCore/MediaPipelines.swift" > original.swift
  patch -s -o jpeg.swift original.swift < "$here/jpeg-only.patch"
  python3 -B prepare.py "$repo" candidate-src "$ref" jpeg.swift
else
  python3 -B prepare.py "$tree" candidate-src ''
fi
for side in main candidate; do
  swiftc -swift-version 5 -j 1 -num-threads 1 -target arm64-apple-macosx26.0 -O \
    -whole-module-optimization "$side"-src/*.swift Pixels.swift -o "./$side" 2>&1 | tee "$side.build"
  "./$side" edges 2>&1 | tee "$side.edges"
done
./main profile > profile.txt
shasum -a 256 *.swift *.py *.zsh *.md main candidate *-src/* "$tools/bench-verify.py" > locked.sha256
python3 -B pairs.py "$tools/bench-verify.py" 2>&1 | tee results.log
shasum -a 256 -c locked.sha256 > checked.log
shasum -a 256 *.json */*.out.json */warm_*.out *.edges profile.txt > evidence.sha256

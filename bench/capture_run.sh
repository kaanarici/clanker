#!/bin/zsh
# Reproduces bench/results/capture-trials.csv on the real ScreenCapturePipeline path.
# Builds ComputahLiveCore at BEFORE_COMMIT (parent of perf(capture) 20d3330) and HEAD,
# compiles bench/capture_bench.swift against each, and alternates rounds under screen.lock.
set -euo pipefail
cd "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

REPO_ROOT="$(cd .. && pwd)"
BEFORE_COMMIT="${BEFORE_COMMIT:-5a280d0}"
AFTER_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
ROUNDS="${ROUNDS:-5}"
PER="${PER:-10}"
OUT="${OUT:-results/capture-trials.csv}"
LOCK="${SCREEN_LOCK:-$HOME/computah-live-program/screen.lock}"

if [[ "${1:-}" == "--measure-only" ]]; then
  echo "timestamp_utc,build,commit,round,scenario,trial,ok,capture_ms,jpeg_bytes,width,height,decoded_ok,non_black,mean_luma,error" > "$OUT"
  for (( r=0; r<ROUNDS; r++ )); do
    if (( r % 2 == 0 )); then
      ORDER=(before after)
    else
      ORDER=(after before)
    fi
    for b in "${ORDER[@]}"; do
      c="$AFTER_COMMIT"
      [[ "$b" == "before" ]] && c="$BEFORE_COMMIT"
      echo "Round $((r+1))/$ROUNDS: $b ($c)…" >&2
      "./bin/capture-bench-$b" --build "$b" --commit "$c" --round "$r" --per "$PER" >> "$OUT"
    done
  done
  exit 0
fi

mkdir -p bin "$(dirname "$OUT")"

build_variant() {
  local name="$1"
  local src_dir="$2"
  local build_dir="$3"
  echo "Building ComputahLiveCore ($name)…" >&2
  swift build --package-path "$src_dir" --scratch-path "$build_dir" -c release --target ComputahLiveCore >&2
  local rel="$build_dir/release"
  swiftc -O -parse-as-library \
    -I "$rel" \
    capture_bench.swift \
    "$rel/ComputahLiveCore.o" \
    -framework AppKit \
    -framework ScreenCaptureKit \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework Accelerate \
    -framework ImageIO \
    -framework AVFoundation \
    -framework Speech \
    -framework Security \
    -o "bin/capture-bench-$name" >&2
}

BEFORE_WT="/tmp/cl-capture-before-$BEFORE_COMMIT"
if [[ ! -d "$BEFORE_WT" ]]; then
  git -C "$REPO_ROOT" worktree add --detach "$BEFORE_WT" "$BEFORE_COMMIT" >&2
fi

build_variant before "$BEFORE_WT" "/tmp/cl-capture-build-before"
build_variant after "$REPO_ROOT" "/tmp/cl-capture-build-after"

mkdir -p "$(dirname "$LOCK")"
if command -v lockf >/dev/null 2>&1; then
  BEFORE_COMMIT="$BEFORE_COMMIT" ROUNDS="$ROUNDS" PER="$PER" OUT="$OUT" \
    lockf "$LOCK" "$0" --measure-only
else
  BEFORE_COMMIT="$BEFORE_COMMIT" ROUNDS="$ROUNDS" PER="$PER" OUT="$OUT" \
    "$0" --measure-only
fi

python3 capture_summarize.py "$OUT"

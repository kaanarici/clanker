#!/bin/zsh
# Builds and signs build/Clanker.app (with the bundled computah driver).
# Set CODESIGN_IDENTITY to an Apple Development certificate to keep macOS TCC
# permissions and Keychain items across rebuilds; without one, falls back to ad-hoc signing (-).
set -euo pipefail
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"

APP_VERSION="${APP_VERSION:-0.1.0}"

# Fail fast on missing prerequisites before starting a ~1 minute build.
for tool in swift cargo rustc python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done

RUST_VER="$(rustc --version | awk '{print $2}')"
if ! python3 -c '
import sys
parts = [int(p) for p in sys.argv[1].split("-")[0].split(".")[:2]]
sys.exit(0 if tuple(parts) >= (1, 89) else 1)
' "$RUST_VER"; then
  echo "error: Rust 1.89+ required (found rustc $RUST_VER)" >&2
  exit 1
fi

TMP_LOGS="$(mktemp -d)"
SWIFT_PID=""
CARGO_PID=""
cleanup() {
  for pid in "$SWIFT_PID" "$CARGO_PID"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP_LOGS"
}
trap cleanup EXIT

echo "[1/4] Building Clanker app (Swift) and driver (Rust) in parallel…"
START_SEC=$SECONDS
LAST_TICK=$SECONDS

swift build -c release --product clanker >"$TMP_LOGS/swift.log" 2>&1 &
SWIFT_PID=$!

cargo build --release --bin computah --manifest-path driver/Cargo.toml --message-format=json-render-diagnostics \
  >"$TMP_LOGS/cargo.json" 2>"$TMP_LOGS/cargo.err" &
CARGO_PID=$!

SWIFT_DONE=0
CARGO_DONE=0
while [ "$SWIFT_DONE" -eq 0 ] || [ "$CARGO_DONE" -eq 0 ]; do
  if [ "$SWIFT_DONE" -eq 0 ] && ! kill -0 "$SWIFT_PID" 2>/dev/null; then
    SWIFT_RC=0
    wait "$SWIFT_PID" || SWIFT_RC=$?
    SWIFT_DONE=1
    SWIFT_PID=""
    ELAPSED=$((SECONDS - START_SEC))
    if [ "$SWIFT_RC" -ne 0 ]; then
      echo "Swift release build failed after ${ELAPSED}s:" >&2
      cat "$TMP_LOGS/swift.log" >&2
      exit "$SWIFT_RC"
    fi
    echo "  Swift app built (${ELAPSED}s)"
  fi

  if [ "$CARGO_DONE" -eq 0 ] && ! kill -0 "$CARGO_PID" 2>/dev/null; then
    CARGO_RC=0
    wait "$CARGO_PID" || CARGO_RC=$?
    CARGO_DONE=1
    CARGO_PID=""
    ELAPSED=$((SECONDS - START_SEC))
    if [ "$CARGO_RC" -ne 0 ]; then
      echo "Rust driver build failed after ${ELAPSED}s:" >&2
      cat "$TMP_LOGS/cargo.err" >&2
      exit "$CARGO_RC"
    fi
    echo "  Rust driver built (${ELAPSED}s)"
  fi

  if [ "$SWIFT_DONE" -eq 0 ] || [ "$CARGO_DONE" -eq 0 ]; then
    if [ $((SECONDS - LAST_TICK)) -ge 5 ]; then
      RUNNING=""
      [ "$SWIFT_DONE" -eq 0 ] && RUNNING="swift"
      if [ "$CARGO_DONE" -eq 0 ]; then
        RUNNING="${RUNNING:+${RUNNING}, }cargo"
      fi
      echo "  still building… ($((SECONDS - START_SEC))s: $RUNNING)"
      LAST_TICK=$SECONDS
    fi
    sleep 0.5
  fi
done

APP="${APP_OUT:-build/Clanker.app}"
echo "[2/4] Assembling ${APP} (v${APP_VERSION})…"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
cp .build/release/clanker "$APP/Contents/MacOS/Clanker"
# Take the exact binary cargo produced (the target dir may be shared).
DRIVER="$(python3 -c 'import json,sys
for l in sys.stdin:
    if not l.startswith("{"): continue
    m=json.loads(l)
    if m.get("executable"): print(m["executable"])' <"$TMP_LOGS/cargo.json" | tail -1)"
[ -x "$DRIVER" ] || { echo "computah driver build failed" >&2; exit 1; }
mkdir -p "$APP/Contents/Helpers"
cp "$DRIVER" "$APP/Contents/Helpers/computah"
mkdir -p "$APP/Contents/Resources"
cp -R Resources/DockStates "$APP/Contents/Resources/"
# The Liquid Glass icon (dark, tinted and clear modes); actool also writes AppIcon.icns.
if ! xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
    --app-icon AppIcon --output-partial-info-plist "$TMP_LOGS/icon-partial.plist" >/dev/null; then
  mkdir -p "$TMP_LOGS/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon-1024.png --out "$TMP_LOGS/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/AppIcon-1024.png --out "$TMP_LOGS/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP_LOGS/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.kaanarici.computah-live</string>
  <key>CFBundleName</key><string>Clanker</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>Clanker</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${APP_VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSMicrophoneUsageDescription</key><string>Clanker listens when you talk to it.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Clanker turns your voice into text on this Mac.</string>
</dict></plist>
PLIST

if [ "${SKIP_SIGN:-0}" != "1" ]; then
  echo "[3/4] Signing build/Clanker.app…"
  IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}' || true)}"
  if [ -n "$IDENTITY" ]; then
    echo "  signing with: $IDENTITY"
  else
    echo "  signing ad-hoc (-); set CODESIGN_IDENTITY to a local Apple Development certificate to keep macOS permissions across rebuilds"
  fi
  codesign --force --sign "${IDENTITY:--}" --identifier io.github.kaanarici.computah-live.driver "$APP/Contents/Helpers/computah"
  codesign --force --sign "${IDENTITY:--}" --identifier io.github.kaanarici.computah-live "$APP"
else
  echo "[3/4] Skipping initial sign (SKIP_SIGN=1)…"
fi

if [ "${SKIP_REGISTER:-0}" != "1" ]; then
  echo "[4/4] Registering ${APP}…"
  # Refresh the cached icon and registration so Finder and the Dock show this build.
  touch "$APP"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
fi
echo "$PWD/$APP"

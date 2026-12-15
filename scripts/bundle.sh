#!/bin/zsh
# Builds ComputahLive.app so macOS permissions attach to the app itself and survive rebuilds.
set -euo pipefail
cd "${0:A:h}/.."
swift build -c release --product computah-live
APP=build/ComputahLive.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
cp .build/release/computah-live "$APP/Contents/MacOS/ComputahLive"
# Build the driver and take the exact binary cargo produced (the target dir may be shared).
DRIVER="$(cargo build --release --bin computah --manifest-path driver/Cargo.toml --message-format=json-render-diagnostics \
  | python3 -c 'import json,sys
for l in sys.stdin:
    m=json.loads(l)
    if m.get("executable"): print(m["executable"])' | tail -1)"
[ -x "$DRIVER" ] || { echo "computah driver build failed" >&2; exit 1; }
mkdir -p "$APP/Contents/Helpers"
cp "$DRIVER" "$APP/Contents/Helpers/computah"
mkdir -p "$APP/Contents/Resources"
cp -R Resources/DockStates "$APP/Contents/Resources/"
# The Liquid Glass icon (dark, tinted and clear modes); actool also writes AppIcon.icns.
if ! xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
    --app-icon AppIcon --output-partial-info-plist build/icon-partial.plist >/dev/null; then
  mkdir -p build/AppIcon.iconset
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/AppIcon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.kaanarici.computah-live</string>
  <key>CFBundleName</key><string>Computah Live</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>ComputahLive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSMicrophoneUsageDescription</key><string>Computah Live listens when you talk to it.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Computah Live turns your voice into text on this Mac.</string>
</dict></plist>
PLIST
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/{print $2; exit}')}"
codesign --force --sign "${IDENTITY:--}" --identifier io.github.kaanarici.computah-live.driver "$APP/Contents/Helpers/computah"
codesign --force --sign "${IDENTITY:--}" --identifier io.github.kaanarici.computah-live "$APP"
# Refresh the cached icon and registration so Finder and the Dock show this build.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
echo "$PWD/$APP"

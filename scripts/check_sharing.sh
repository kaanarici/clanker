#!/bin/sh
# Give the fixture its own bundle ID so ScreenCaptureKit can select only its windows.
set -eu
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
: "${1:?Pass the exact name of a connected display}"
swift build -j 3 --target ClankerCore
bin=$(swift build --show-bin-path)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/SharingCheck.app/Contents"
mkdir -p "$app/MacOS"
cat >"$app/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.example.ComputahSharingCheck</string>
<key>CFBundleExecutable</key><string>SharingCheck</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
display=$1
# SwiftPM emits a combined object with the Swift Build backend, individual
# objects with the native backend. Link this build directly in either case.
if [ -f "$bin/ClankerCore.o" ]; then
    set -- -I "$bin" "$bin/ClankerCore.o"
else
    set -- -I "$bin/Modules" "$bin"/ClankerCore.build/*.swift.o
fi
swiftc -parse-as-library -warnings-as-errors -target "$(uname -m)-apple-macosx26.0" \
    "$@" \
    scripts/SharingCheck.swift -o "$app/MacOS/SharingCheck"
"$app/MacOS/SharingCheck" "$display"

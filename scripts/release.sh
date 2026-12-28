#!/bin/zsh
# Optional release step: sign build/Clanker.app with a Developer ID, notarize it with notarytool,
# staple the ticket and zip it for download. Nothing secret lives in this file; it reads from the environment:
#
#   DEVELOPER_ID     signing identity, e.g. "Developer ID Application: Your Name (TEAMID)"
#   NOTARY_PROFILE   a notarytool keychain profile, created once with:
#                      xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>
#                    (it asks for an app-specific password and keeps it in the Keychain)
#
# Usage: DEVELOPER_ID="…" NOTARY_PROFILE="…" scripts/release.sh [--skip-notarize]
set -euo pipefail
cd "${0:A:h}/.."

: "${DEVELOPER_ID:?Set DEVELOPER_ID to your Developer ID Application identity}"
NOTARIZE=1
if [[ $# -eq 1 && "$1" == "--skip-notarize" ]]; then
  NOTARIZE=0
elif [[ $# -gt 0 ]]; then
  echo "Usage: scripts/release.sh [--skip-notarize]" >&2
  exit 1
fi
[[ $NOTARIZE == 1 ]] && : "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile, or pass --skip-notarize}"

APP=build/Clanker.app
SKIP_SIGN=1 scripts/bundle.sh >/dev/null

# Hardened runtime is required for notarization; the microphone needs its entitlement under it.
ENTITLEMENTS="$(mktemp)"
trap 'rm -f "$ENTITLEMENTS"' EXIT
cat > "$ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
PLIST

sign() { codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$@"; }
sign --identifier io.github.kaanarici.computah-live.driver "$APP/Contents/Helpers/computah"
sign --identifier io.github.kaanarici.computah-live --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"

ZIP=build/Clanker.zip
rm -f "$ZIP"
ditto -c -k --norsrc --keepParent "$APP" "$ZIP"

if [[ $NOTARIZE == 1 ]]; then
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  rm -f "$ZIP"
  ditto -c -k --norsrc --keepParent "$APP" "$ZIP"   # the zip people download carries the stapled ticket
  spctl --assess --type execute --verbose "$APP"
fi

echo "$PWD/$ZIP"

#!/bin/bash
# Lets Clanker see and type on one of GitHub's throwaway machines. It edits macOS's own permission list, so nowhere else.
set -eu
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "only on GitHub's machines"; exit 1; }
for db in "/Library/Application Support/com.apple.TCC/TCC.db" "$HOME/Library/Application Support/com.apple.TCC/TCC.db"; do
  for s in Accessibility ScreenCapture Microphone SpeechRecognition; do
    sudo sqlite3 "$db" "INSERT OR REPLACE INTO access VALUES('kTCCService$s','io.github.kaanarici.computah-live',0,2,4,1,NULL,NULL,NULL,'UNUSED',NULL,0,1700000000,NULL,NULL,'UNUSED',1700000000);"
  done
done
defaults write io.github.kaanarici.computah-live ComputahLive.onboardingCompleted -bool true
defaults write io.github.kaanarici.computah-live ComputahLive.showInScreenRecordings -bool true
defaults write com.apple.CrashReporter DialogType none

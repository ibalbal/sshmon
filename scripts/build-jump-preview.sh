#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
preview_app="${JUMP_PREVIEW_OUTPUT:-$PWD/build/SSHMon Jump Preview.app}"
APP_OUTPUT="$preview_app" bash scripts/build-app.sh
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.servermonitor.jump-preview' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SSHMon 跳板预览' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName SSHMon Jump Preview' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.5.0' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 24' "$preview_app/Contents/Info.plist"
# The preview has its own preference domain and cannot register the main app's URL scheme.
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$preview_app/Contents/Info.plist"
codesign --force --sign - --identifier local.servermonitor.jump-preview "$preview_app"
codesign --verify --strict "$preview_app"
printf '%s\n' "Jump preview: $preview_app"

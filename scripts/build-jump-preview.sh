#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
preview_app="${JUMP_PREVIEW_OUTPUT:-$PWD/build/SSH Mon Jump Preview.app}"
APP_OUTPUT="$preview_app" bash scripts/build-app.sh
# Strip any signed widget extension before ad-hoc re-signing under the preview bundle ID.
rm -rf "$preview_app/Contents/PlugIns/SSHMonWidget.appex"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.sshmon.mac.jump-preview' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SSH Mon 跳板预览' "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName SSH Mon Jump Preview' "$preview_app/Contents/Info.plist"
# The preview has its own preference domain and cannot register the main app's URL scheme.
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$preview_app/Contents/Info.plist" 2>/dev/null || true
if [[ -f "$preview_app/Contents/Helpers/SSHMonAskpass" ]]; then
  codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.jump-preview.askpass "$preview_app/Contents/Helpers/SSHMonAskpass"
fi
if [[ -f "$preview_app/Contents/Helpers/sshmon-netd" ]]; then
  codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.jump-preview.netd "$preview_app/Contents/Helpers/sshmon-netd"
fi
codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.jump-preview "$preview_app"
codesign --verify --strict --all-architectures "$preview_app"
printf '%s\n' "Jump preview: $preview_app"

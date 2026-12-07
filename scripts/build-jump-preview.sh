#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
preview_app="${JUMP_PREVIEW_OUTPUT:-$PWD/build/SSH Mon Jump Preview.app}"
APP_OUTPUT="$preview_app" bash scripts/build-app.sh
# Strip any signed widget extension before ad-hoc re-signing under the preview bundle ID.
mac_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$preview_app/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$mac_bundle_id" && "$mac_bundle_id" != *'$'* ]] || mac_bundle_id="${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}"
display_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$preview_app/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$display_name" && "$display_name" != *'$'* ]] || display_name="${AIRTTY_DISPLAY_NAME:-AirTTY}"
preview_bundle_id="${mac_bundle_id}.jump-preview"
rm -rf "$preview_app/Contents/PlugIns/SSHMonWidget.appex"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $preview_bundle_id" "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $display_name 跳板预览" "$preview_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $display_name Jump Preview" "$preview_app/Contents/Info.plist"
# The preview has its own preference domain and cannot register the main app's URL scheme.
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$preview_app/Contents/Info.plist" 2>/dev/null || true
if [[ -f "$preview_app/Contents/Helpers/SSHMonAskpass" ]]; then
  codesign --force --sign - --timestamp=none --identifier "${preview_bundle_id}.askpass" "$preview_app/Contents/Helpers/SSHMonAskpass"
fi
if [[ -f "$preview_app/Contents/Helpers/sshmon-netd" ]]; then
  codesign --force --sign - --timestamp=none --identifier "${preview_bundle_id}.netd" "$preview_app/Contents/Helpers/sshmon-netd"
fi
codesign --force --sign - --timestamp=none --identifier "$preview_bundle_id" "$preview_app"
codesign --verify --strict --all-architectures "$preview_app"
printf '%s\n' "Jump preview: $preview_app"

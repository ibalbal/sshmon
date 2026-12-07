#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app_dir="$PWD/build/SSH Mon.app"
demo_dir="$PWD/build/SSH Mon Demo.app"
if [[ ! -x "$app_dir/Contents/MacOS/SSHMonApp" ]]; then
  printf '%s\n' 'Build SSH Mon.app first.' >&2; exit 1
fi
rm -rf "$demo_dir"
ditto "$app_dir" "$demo_dir"
# Strip the widget extension and URL scheme so the ad-hoc Demo bundle
# never hijacks deep links from the primary app or fails strict nested verification.
mac_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$demo_dir/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$mac_bundle_id" && "$mac_bundle_id" != *'$'* ]] || mac_bundle_id="${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}"
display_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$demo_dir/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$display_name" && "$display_name" != *'$'* ]] || display_name="${AIRTTY_DISPLAY_NAME:-AirTTY}"
demo_bundle_id="${mac_bundle_id}.demo"
rm -rf "$demo_dir/Contents/PlugIns/SSHMonWidget.appex"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $demo_bundle_id" "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $display_name Demo" "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $display_name Demo" "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$demo_dir/Contents/Info.plist" 2>/dev/null || true
if [[ -f "$demo_dir/Contents/Helpers/SSHMonAskpass" ]]; then
  codesign --force --sign - --timestamp=none --identifier "${demo_bundle_id}.askpass" "$demo_dir/Contents/Helpers/SSHMonAskpass"
fi
if [[ -f "$demo_dir/Contents/Helpers/sshmon-netd" ]]; then
  codesign --force --sign - --timestamp=none --identifier "${demo_bundle_id}.netd" "$demo_dir/Contents/Helpers/sshmon-netd"
fi
codesign --force --sign - --timestamp=none --identifier "$demo_bundle_id" "$demo_dir"
codesign --verify --strict --all-architectures "$demo_dir"
printf '%s\n' "Demo-only app (no real hosts or SSH): $demo_dir"

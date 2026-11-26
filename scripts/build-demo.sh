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
# Strip the widget extension and sshmon:// URL scheme so the ad-hoc Demo bundle
# never hijacks deep links from the primary app or fails strict nested verification.
rm -rf "$demo_dir/Contents/PlugIns/SSHMonWidget.appex"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.sshmon.mac.demo' "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName SSH Mon Demo' "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SSH Mon Demo' "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$demo_dir/Contents/Info.plist" 2>/dev/null || true
if [[ -f "$demo_dir/Contents/Helpers/SSHMonAskpass" ]]; then
  codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.demo.askpass "$demo_dir/Contents/Helpers/SSHMonAskpass"
fi
if [[ -f "$demo_dir/Contents/Helpers/sshmon-netd" ]]; then
  codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.demo.netd "$demo_dir/Contents/Helpers/sshmon-netd"
fi
codesign --force --sign - --timestamp=none --identifier com.sshmon.mac.demo "$demo_dir"
codesign --verify --strict --all-architectures "$demo_dir"
printf '%s\n' "Demo-only app (no real hosts or SSH): $demo_dir"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app_dir="$PWD/build/SSH Mon.app"
demo_dir="$PWD/build/SSH Mon Demo.app"
if [[ ! -x "$app_dir/Contents/MacOS/ServerMonitorApp" ]]; then
  printf '%s\n' 'Build SSH Mon.app first.' >&2; exit 1
fi
ditto "$app_dir" "$demo_dir"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.servermonitor.demo' "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName SSH Mon Demo' "$demo_dir/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SSH Mon Demo' "$demo_dir/Contents/Info.plist"
codesign --force --sign - --identifier local.servermonitor.demo "$demo_dir"
codesign --verify --strict --all-architectures "$demo_dir"
printf '%s\n' "Demo-only app (no real hosts or SSH): $demo_dir"

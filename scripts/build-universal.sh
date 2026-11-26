#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIGURATION="${CONFIGURATION:-Release}" ONLY_ACTIVE_ARCH=NO bash scripts/build-app.sh
app_dir="$PWD/build/SSH Mon.app"
/usr/bin/codesign --verify --strict --all-architectures "$app_dir/Contents/Helpers/SSHMonAskpass"
if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
  /usr/bin/codesign --verify --strict --all-architectures "$app_dir/Contents/Helpers/sshmon-netd"
fi
/usr/bin/codesign --verify --strict --all-architectures "$app_dir"
/usr/bin/lipo -archs "$app_dir/Contents/MacOS/SSHMonApp"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_dir/Contents/Info.plist")"
zip_path="$PWD/build/SSH-Mon-${version}-macOS-universal.zip"
rm -f "$zip_path"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app_dir" "$zip_path"
printf '%s\n' "Built universal development app: $app_dir"
printf '%s\n' "Built universal archive: $zip_path"

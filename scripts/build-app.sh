#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
configuration="${CONFIGURATION:-debug}"
swift build --disable-sandbox --cache-path "$PWD/.build/cache" --configuration "$configuration" --product SSHMonApp
swift build --disable-sandbox --cache-path "$PWD/.build/cache" --configuration "$configuration" --product SSHMonAskpass
binary_dir="$(swift build --disable-sandbox --cache-path "$PWD/.build/cache" --configuration "$configuration" --show-bin-path)"
app_dir="${APP_OUTPUT:-$PWD/build/SSH Mon.app}"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Helpers" "$app_dir/Contents/Resources"
cp "$binary_dir/SSHMonApp" "$app_dir/Contents/MacOS/SSHMonApp"
cp "$binary_dir/SSHMonAskpass" "$app_dir/Contents/Helpers/SSHMonAskpass"
# Ship the optional terminal renderer resources with the signed app.
ditto "$binary_dir/SwiftTerm_SwiftTerm.bundle" "$app_dir/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
mkdir -p "$app_dir/Contents/Resources/ThirdPartyNotices"
cp Vendor/SwiftTerm/LICENSE "$app_dir/Contents/Resources/ThirdPartyNotices/SwiftTerm-LICENSE.txt"
if [[ -f Xcode/AppIcon.icns ]]; then
  cp Xcode/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"
fi
cat > "$app_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.sshmon.app</string>
<key>CFBundleExecutable</key><string>SSHMonApp</string>
<key>CFBundleName</key><string>SSH Mon</string>
<key>CFBundleDisplayName</key><string>SSH Mon</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.6.1</string>
<key>CFBundleVersion</key><string>27</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSLocalNetworkUsageDescription</key><string>通过 SSH 监控局域网 Linux 服务器，并在你开启时向 Apple Watch 共享监控快照。</string>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>local.sshmon.app.host</string><key>CFBundleURLSchemes</key><array><string>sshmon</string></array></dict></array>
</dict></plist>
PLIST

# Local development signature only; no quarantine changes or Gatekeeper bypass.
netd_pkg=""
if [[ -f "$PWD/mesh/cmd/sshmon-netd/main.go" ]]; then
  netd_pkg="./cmd/sshmon-netd"
elif [[ -f "$PWD/mesh/netd/cmd/sshmon-netd/main.go" ]]; then
  netd_pkg="./netd/cmd/sshmon-netd"
elif [[ -f "$PWD/mesh/netd/cmd/main.go" ]]; then
  netd_pkg="./netd/cmd"
elif [[ -f "$PWD/mesh/netd/main.go" ]]; then
  netd_pkg="./netd"
fi

if [[ -n "$netd_pkg" ]] && command -v go >/dev/null 2>&1; then
  mkdir -p "$PWD/.build/mesh" "$PWD/.build/gopath" "$PWD/.build/gocache"
  (
    cd "$PWD/mesh"
    GOSUMDB=off \
    GOTOOLCHAIN=local \
    GOPATH="$OLDPWD/.build/gopath" \
    GOMODCACHE="$OLDPWD/.build/gopath/pkg/mod" \
    GOCACHE="$OLDPWD/.build/gocache" \
    go build -o "$app_dir/Contents/Helpers/sshmon-netd" "$netd_pkg"
  )
  cp "$app_dir/Contents/Helpers/sshmon-netd" "$PWD/.build/mesh/sshmon-netd"
elif [[ -x "$PWD/.build/mesh/sshmon-netd" ]]; then
  cp "$PWD/.build/mesh/sshmon-netd" "$app_dir/Contents/Helpers/sshmon-netd"
fi

codesign --force --sign - --identifier local.sshmon.askpass "$app_dir/Contents/Helpers/SSHMonAskpass"
if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
  codesign --force --sign - --identifier local.sshmon.netd "$app_dir/Contents/Helpers/sshmon-netd"
fi
codesign --force --sign - --identifier local.sshmon.app "$app_dir"
codesign --verify --strict "$app_dir"
printf '%s\n' "Built local development app: $app_dir"

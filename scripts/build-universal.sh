#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
configuration="${CONFIGURATION:-release}"
CONFIGURATION="$configuration" bash scripts/build-app.sh
native_dir="$(swift build --disable-sandbox --configuration "$configuration" --show-bin-path)"
case "$(uname -m)" in
  arm64) other_arch="x86_64" ;;
  x86_64) other_arch="arm64" ;;
  *) printf '%s\n' 'Unsupported build host architecture.' >&2; exit 1 ;;
esac
other_scratch="$PWD/.build/cross-$other_arch"
for product in SSHMonApp SSHMonAskpass; do
  swift build --disable-sandbox --configuration "$configuration" \
    --scratch-path "$other_scratch" --triple "$other_arch-apple-macosx15.0" --product "$product"
done
other_dir="$(swift build --disable-sandbox --configuration "$configuration" \
  --scratch-path "$other_scratch" --triple "$other_arch-apple-macosx15.0" --show-bin-path)"
app_dir="$PWD/build/SSH Mon.app"
staging="$PWD/.build/universal-stage"
mkdir -p "$staging"
for product in SSHMonApp SSHMonAskpass; do
  /usr/bin/lipo -create "$native_dir/$product" "$other_dir/$product" -output "$staging/$product"
done
cp "$staging/SSHMonApp" "$app_dir/Contents/MacOS/SSHMonApp"
cp "$staging/SSHMonAskpass" "$app_dir/Contents/Helpers/SSHMonAskpass"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"
if [[ -f "$PWD/mesh/netd/cmd/sshmon-netd/main.go" ]] && command -v go >/dev/null 2>&1; then
  (
    cd "$PWD/mesh"
    export GOSUMDB="${GOSUMDB:-off}"
    export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
    export GOPROXY="${GOPROXY:-https://mirrors.aliyun.com/goproxy/,https://goproxy.cn,direct}"
    export GOCACHE="$OLDPWD/.build/gocache"
    if [[ -d "$OLDPWD/.build/gopath/pkg/mod" ]]; then
      export GOPATH="$OLDPWD/.build/gopath"
      export GOMODCACHE="$OLDPWD/.build/gopath/pkg/mod"
    fi
    CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 CC="clang -arch arm64 -mmacosx-version-min=15.0" go build -trimpath -o "$staging/sshmon-netd-arm64" ./netd/cmd/sshmon-netd
    CGO_ENABLED=1 GOOS=darwin GOARCH=amd64 CC="clang -arch x86_64 -mmacosx-version-min=15.0" go build -trimpath -o "$staging/sshmon-netd-x86_64" ./netd/cmd/sshmon-netd
  )
  /usr/bin/lipo -create "$staging/sshmon-netd-arm64" "$staging/sshmon-netd-x86_64" -output "$app_dir/Contents/Helpers/sshmon-netd"
fi
resolve_codesign_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    printf '%s' "$CODESIGN_IDENTITY"
    return
  fi
  local team=""
  if [[ -f "$PWD/Xcode/Local.xcconfig" ]]; then
    team="$(awk -F'=' '/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=/{gsub(/[[:space:]]|\/\/.*/, "", $2); print $2; exit}' "$PWD/Xcode/Local.xcconfig" || true)"
  fi
  local identities=""
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  local chosen=""
  if [[ -n "$team" && -n "$identities" ]]; then
    chosen="$(printf '%s\n' "$identities" | grep -F "($team)" | grep -E '"Developer ID Application:|"Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
  fi
  if [[ -z "$chosen" && -n "$identities" ]]; then
    chosen="$(printf '%s\n' "$identities" | grep -E '"Developer ID Application:|"Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
  fi
  if [[ -n "$chosen" ]]; then
    printf '%s' "$chosen"
  else
    printf '%s' "-"
  fi
}

sign_identity="$(resolve_codesign_identity)"
sign_args=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
  sign_args+=(--options runtime --timestamp=none)
fi
if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
  /usr/bin/codesign "${sign_args[@]}" --identifier com.sshmon.mac.netd "$app_dir/Contents/Helpers/sshmon-netd"
fi
/usr/bin/codesign "${sign_args[@]}" --identifier com.sshmon.mac.askpass "$app_dir/Contents/Helpers/SSHMonAskpass"
if [[ -d "$app_dir/Contents/PlugIns/SSHMonWidget.appex" && -f "$PWD/.build/XcodeConfig/Widget.entitlements" ]]; then
  /usr/bin/codesign "${sign_args[@]}" --entitlements "$PWD/.build/XcodeConfig/Widget.entitlements" --identifier com.sshmon.mac.widgets "$app_dir/Contents/PlugIns/SSHMonWidget.appex"
fi
app_entitlement_args=()
if /usr/libexec/PlistBuddy -c 'Print :SSHMonAppGroup' "$app_dir/Contents/Info.plist" >/dev/null 2>&1 && [[ -f "$PWD/.build/XcodeConfig/App.entitlements" ]]; then
  app_entitlement_args=(--entitlements "$PWD/.build/XcodeConfig/App.entitlements")
fi
/usr/bin/codesign "${sign_args[@]}" ${app_entitlement_args[@]+"${app_entitlement_args[@]}"} --identifier com.sshmon.mac "$app_dir"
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

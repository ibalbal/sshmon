#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
configuration="${CONFIGURATION:-debug}"

read_local_setting() {
  local key="$1"
  if [[ -n "${!key+x}" ]]; then
    printf '%s' "${!key}"
    return
  fi
  if [[ -f "$PWD/Xcode/Local.xcconfig" ]]; then
    awk -v k="$key" '
      {
        sub(/\/\/.*/, "", $0)
        if (match($0, "^[[:space:]]*" k "[[:space:]]*=")) {
          val = substr($0, RLENGTH + 1)
          sub(/^[[:space:]]+/, "", val)
          sub(/[[:space:]]+$/, "", val)
          gsub(/^"|"$/, "", val)
          print val
          exit
        }
      }
    ' "$PWD/Xcode/Local.xcconfig" || true
  fi
}

dev_team="$(read_local_setting DEVELOPMENT_TEAM)"
app_group="$(read_local_setting SSHMON_APP_GROUP)"
has_valid_app_group=0
if [[ -n "$app_group" && "$app_group" != *'$'* && ! "$app_group" =~ [[:space:]] ]]; then
  has_valid_app_group=1
fi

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
<key>CFBundleIdentifier</key><string>com.sshmon.mac</string>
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
<key>NSLocalNetworkUsageDescription</key><string>用于在局域网内通过 SSH 监控服务器、建立 P2P 加密组网直连，并在开启时向 Apple Watch 共享监控快照。</string>
<key>NSBonjourServices</key><array><string>_sshmon-mesh._udp</string></array>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>com.sshmon.mac.host</string><key>CFBundleURLSchemes</key><array><string>sshmon</string></array></dict></array>
</dict></plist>
PLIST

app_entitlements=""
widget_entitlements=""
embedded_widget=""

if [[ "$has_valid_app_group" -eq 1 ]]; then
  /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$app_dir/Contents/Info.plist"
  mkdir -p "$PWD/.build/XcodeConfig"
  app_entitlements="$PWD/.build/XcodeConfig/App.entitlements"
  widget_entitlements="$PWD/.build/XcodeConfig/Widget.entitlements"
  cat > "$app_entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict></dict></plist>
PLIST
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" "$app_entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups:0 string $app_group" "$app_entitlements"

  cat > "$widget_entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict></dict></plist>
PLIST
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.app-sandbox bool true" "$widget_entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" "$widget_entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups:0 string $app_group" "$widget_entitlements"

  find_widget_bundle() {
    local candidates=()
    if [[ "$configuration" == "release" ]]; then
      candidates+=(
        "$PWD/.build/XcodeDerivedData/Build/Products/Release/SSHMonWidget.appex"
        "$PWD/.build/XcodeDerivedData/Build/Products/Debug/SSHMonWidget.appex"
      )
    else
      candidates+=(
        "$PWD/.build/XcodeDerivedData/Build/Products/Debug/SSHMonWidget.appex"
        "$PWD/.build/XcodeDerivedData/Build/Products/Release/SSHMonWidget.appex"
      )
    fi
    local extra_cand
    for extra_cand in "$PWD"/.build/XcodeDerivedData/Build/Products/*/SSHMonWidget.appex; do
      if [[ -d "$extra_cand" ]]; then
        candidates+=("$extra_cand")
      fi
    done
    local cand
    for cand in "${candidates[@]}"; do
      if [[ -d "$cand" ]]; then
        printf '%s' "$cand"
        return 0
      fi
    done
    return 0
  }

  found_widget_src="$(find_widget_bundle)"
  if [[ -z "$found_widget_src" ]] && command -v xcodebuild >/dev/null 2>&1 && [[ -f "$PWD/scripts/generate-xcode-project.py" ]]; then
    xcode_cfg="Debug"
    if [[ "$configuration" == "release" ]]; then
      xcode_cfg="Release"
    fi
    if [[ ! -d "$PWD/SSHMon.xcodeproj" ]] && command -v python3 >/dev/null 2>&1; then
      python3 ./scripts/generate-xcode-project.py >/dev/null 2>&1 || true
    fi
    if [[ -d "$PWD/SSHMon.xcodeproj" ]]; then
      xcodebuild \
        -project "$PWD/SSHMon.xcodeproj" \
        -target SSHMonWidget \
        -configuration "$xcode_cfg" \
        -derivedDataPath "$PWD/.build/XcodeDerivedData" \
        CODE_SIGNING_ALLOWED=NO \
        build >/dev/null 2>&1 || true
      found_widget_src="$(find_widget_bundle)"
    fi
  fi

  if [[ -n "$found_widget_src" ]]; then
    mkdir -p "$app_dir/Contents/PlugIns"
    embedded_widget="$app_dir/Contents/PlugIns/SSHMonWidget.appex"
    rm -rf "$embedded_widget"
    ditto "$found_widget_src" "$embedded_widget"
    if [[ -f "$embedded_widget/Contents/Info.plist" ]]; then
      /usr/libexec/PlistBuddy -c "Set :SSHMonAppGroup $app_group" "$embedded_widget/Contents/Info.plist" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$embedded_widget/Contents/Info.plist" 2>/dev/null || true
    fi
  fi
else
  rm -rf "$app_dir/Contents/PlugIns/SSHMonWidget.appex"
fi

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

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"
if [[ -n "$netd_pkg" ]] && command -v go >/dev/null 2>&1; then
  mkdir -p "$PWD/.build/mesh" "$PWD/.build/gocache"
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
    if [[ "$(uname -s)" == "Darwin" ]]; then
      CGO_ENABLED=1 go build -trimpath -o "$app_dir/Contents/Helpers/sshmon-netd" "$netd_pkg"
    else
      CGO_ENABLED=0 go build -trimpath -o "$app_dir/Contents/Helpers/sshmon-netd" "$netd_pkg"
    fi
  )
  cp "$app_dir/Contents/Helpers/sshmon-netd" "$PWD/.build/mesh/sshmon-netd"
elif [[ -x "$PWD/.build/mesh/sshmon-netd" ]]; then
  cp "$PWD/.build/mesh/sshmon-netd" "$app_dir/Contents/Helpers/sshmon-netd"
fi

resolve_codesign_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    printf '%s' "$CODESIGN_IDENTITY"
    return
  fi
  local team="$dev_team"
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
  printf '%s\n' "Signing bundle with stable identity: $sign_identity"
else
  printf '%s\n' "Warning: ad-hoc codesign (-); macOS 15 Local Network permission may reset across rebuilds. Set CODESIGN_IDENTITY or Xcode/Local.xcconfig DEVELOPMENT_TEAM for stable identity." >&2
fi
codesign "${sign_args[@]}" --identifier com.sshmon.mac.askpass "$app_dir/Contents/Helpers/SSHMonAskpass"
if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
  codesign "${sign_args[@]}" --identifier com.sshmon.mac.netd "$app_dir/Contents/Helpers/sshmon-netd"
fi
if [[ -n "$embedded_widget" && -d "$embedded_widget" ]]; then
  codesign "${sign_args[@]}" --entitlements "$widget_entitlements" --identifier com.sshmon.mac.widgets "$embedded_widget"
fi
if [[ -n "$app_entitlements" && -f "$app_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier com.sshmon.mac "$app_dir"
else
  codesign "${sign_args[@]}" --identifier com.sshmon.mac "$app_dir"
fi
codesign --verify --strict "$app_dir"
printf '%s\n' "Built local development app: $app_dir"

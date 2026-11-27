#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

raw_cfg="${CONFIGURATION:-debug}"
if [[ "$(printf '%s' "$raw_cfg" | tr '[:upper:]' '[:lower:]')" == "release" ]]; then
  xcode_cfg="Release"
else
  xcode_cfg="Debug"
fi

read_local_setting() {
  local key="$1"
  if [[ -n "${!key+x}" ]]; then
    printf '%s' "${!key}"
    return
  fi
  if [[ -f "$PWD/Config/Local.xcconfig" ]]; then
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
    ' "$PWD/Config/Local.xcconfig" || true
  fi
}

dev_team="$(read_local_setting DEVELOPMENT_TEAM)"
app_group="$(read_local_setting SSHMON_APP_GROUP)"
mas_build_raw="$(read_local_setting SSHMON_MAS_BUILD)"
mas_build=1
if [[ -n "$mas_build_raw" ]]; then
  case "$(printf '%s' "$mas_build_raw" | tr '[:upper:]' '[:lower:]')" in
    no|0|false|off) mas_build=0 ;;
  esac
fi
if [[ "$mas_build" -eq 1 ]]; then
  mas_build_flag="YES"
else
  mas_build_flag="NO"
fi
has_valid_app_group=0
if [[ -n "$app_group" && "$app_group" != *'$'* && ! "$app_group" =~ [[:space:]] ]]; then
  has_valid_app_group=1
fi

CONFIGURATION="$xcode_cfg" SSHMON_MAS_BUILD="$mas_build_flag" CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH="${ONLY_ACTIVE_ARCH:-YES}" bash scripts/build-xcode.sh

built_app="$PWD/.build/XcodeDerivedData/Build/Products/$xcode_cfg/SSH Mon.app"
app_dir="${APP_OUTPUT:-$PWD/build/SSH Mon.app}"
rm -rf "$app_dir"
mkdir -p "$(dirname "$app_dir")"
ditto "$built_app" "$app_dir"

mkdir -p "$app_dir/Contents/Resources/ThirdPartyNotices"
cp Packages/SwiftTerm/LICENSE "$app_dir/Contents/Resources/ThirdPartyNotices/SwiftTerm-LICENSE.txt"

app_entitlements=""
widget_entitlements=""
if [[ "$has_valid_app_group" -eq 1 ]]; then
  /usr/libexec/PlistBuddy -c "Set :SSHMonAppGroup $app_group" "$app_dir/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$app_dir/Contents/Info.plist"
  app_entitlements="$PWD/.build/XcodeConfig/macOS.entitlements"
  widget_entitlements="$PWD/.build/XcodeConfig/macOSWidget.entitlements"
  if [[ -f "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" ]]; then
    /usr/libexec/PlistBuddy -c "Set :SSHMonAppGroup $app_group" "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" 2>/dev/null || \
      /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" || true
  fi
else
  rm -rf "$app_dir/Contents/PlugIns/SSHMonWidget.appex"
  if [[ "$mas_build" -eq 1 ]]; then
    app_entitlements="$PWD/Config/macOS.entitlements"
  fi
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
  printf '%s' "${chosen:--}"
}

strip_package_frameworks_rpaths() {
  local bin="$1"
  [[ -f "$bin" ]] || return 0
  local rpath
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] || continue
    /usr/bin/install_name_tool -delete_rpath "$rpath" "$bin"
  done < <(
    /usr/bin/otool -l "$bin" 2>/dev/null | awk '
      $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
      $1 == "cmd" { in_rpath = 0 }
      in_rpath && $1 == "path" {
        sub(/^[[:space:]]*path[[:space:]]+/, "", $0)
        sub(/[[:space:]]+\(offset [0-9]+\)$/, "", $0)
        if ($0 ~ /\/PackageFrameworks\/?$/) print $0
        in_rpath = 0
      }
    ' | sort -u
  )
}

rm -f "$app_dir/Contents/MacOS/"*.debug.dylib "$app_dir/Contents/MacOS/"*.__preview.dylib
strip_package_frameworks_rpaths "$app_dir/Contents/MacOS/SSHMonApp"
if [[ "$mas_build" -eq 1 ]]; then
  rm -rf "$app_dir/Contents/Helpers"
else
  strip_package_frameworks_rpaths "$app_dir/Contents/Helpers/SSHMonAskpass"
fi
strip_package_frameworks_rpaths "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/MacOS/SSHMonWidget"

sign_identity="$(resolve_codesign_identity)"
sign_args=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
  sign_args+=(--options runtime)
  if [[ "$xcode_cfg" == "Release" || "$sign_identity" == "Developer ID"* ]]; then
    sign_args+=(--timestamp)
  else
    sign_args+=(--timestamp=none)
  fi
  printf '%s\n' "Signing bundle with stable identity: $sign_identity"
else
  sign_args+=(--timestamp=none)
  printf '%s\n' "Warning: ad-hoc codesign (-); set CODESIGN_IDENTITY or Config/Local.xcconfig DEVELOPMENT_TEAM for stable identity." >&2
fi

if [[ "$mas_build" -eq 0 ]]; then
  if [[ -f "$app_dir/Contents/Helpers/SSHMonAskpass" ]]; then
    codesign "${sign_args[@]}" --identifier com.sshmon.mac.askpass "$app_dir/Contents/Helpers/SSHMonAskpass"
  fi
  if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
    codesign "${sign_args[@]}" --identifier com.sshmon.mac.netd "$app_dir/Contents/Helpers/sshmon-netd"
  fi
fi
if [[ -d "$app_dir/Contents/PlugIns/SSHMonWidget.appex" && -n "$widget_entitlements" && -f "$widget_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$widget_entitlements" --identifier com.sshmon.mac.widgets "$app_dir/Contents/PlugIns/SSHMonWidget.appex"
fi
if [[ "$mas_build" -eq 1 ]]; then
  if [[ -z "$app_entitlements" || ! -f "$app_entitlements" ]]; then
    app_entitlements="$PWD/Config/macOS.entitlements"
  fi
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier com.sshmon.mac "$app_dir"
elif [[ -n "$app_entitlements" && -f "$app_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier com.sshmon.mac "$app_dir"
else
  codesign "${sign_args[@]}" --identifier com.sshmon.mac "$app_dir"
fi
codesign --verify --strict "$app_dir"
printf '%s\n' "Built local development app: $app_dir"

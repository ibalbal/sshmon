#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SSHMON_ROOT="$PWD"
# shellcheck source=lib/dual-track.sh
source "$PWD/scripts/lib/dual-track.sh"

cli_track=""
cli_cfg=""
cli_output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --track)
      [[ $# -ge 2 ]] || { echo "error: --track requires 'direct' or 'mas'." >&2; exit 1; }
      cli_track="$2"
      shift 2
      ;;
    --track=*)
      cli_track="${1#*=}"
      shift
      ;;
    --configuration)
      [[ $# -ge 2 ]] || { echo "error: --configuration requires Debug or Release." >&2; exit 1; }
      cli_cfg="$2"
      shift 2
      ;;
    --configuration=*)
      cli_cfg="${1#*=}"
      shift
      ;;
    --output)
      [[ $# -ge 2 ]] || { echo "error: --output requires a destination .app path." >&2; exit 1; }
      cli_output="$2"
      shift 2
      ;;
    --output=*)
      cli_output="${1#*=}"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/build-app.sh [--track direct|mas] [--configuration Debug|Release] [--output <path>]

Tracks:
  direct (Primary, default) Official Website Direct Developer ID: non-sandboxed, Hardened Runtime +
                            notarization ready, embeds Contents/Helpers/{sshmon-netd,SSHMonAskpass} + libSSHMonCoreMac.a
  mas    (Optional opt-in)  Mac App Store Sandbox: App Sandbox + in-process Go core, zero Contents/Helpers

Environment variables (all optional):
  SSHMON_TRACK=direct|mas       Preferred dual-track selector (default: direct)
  SSHMON_MAS_BUILD=NO|YES       Backward-compatible track selector (NO=direct, YES=mas)
  CONFIGURATION=Debug|Release   Build configuration (default: Debug)
  ONLY_ACTIVE_ARCH=YES|NO       Active arch only or universal (default: YES)
  APP_OUTPUT=<path>             Destination .app path (default: build/SSH Mon.app)
  CODESIGN_IDENTITY=<id>        Override signing identity (or CODE_SIGN_IDENTITY / Config/Local.xcconfig)
EOF
      exit 0
      ;;
    *)
      echo "error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

raw_cfg="${cli_cfg:-${CONFIGURATION:-debug}}"
if [[ "$(printf '%s' "$raw_cfg" | tr '[:upper:]' '[:lower:]')" == "release" ]]; then
  xcode_cfg="Release"
else
  xcode_cfg="Debug"
fi

sshmon_resolve_track "$cli_track" "local"

dev_team="$(sshmon_read_local_setting DEVELOPMENT_TEAM)"
app_group="$(sshmon_read_local_setting SSHMON_APP_GROUP)"
has_valid_app_group=0
if [[ -n "$app_group" && "$app_group" != *'$'* && ! "$app_group" =~ [[:space:]] ]]; then
  has_valid_app_group=1
fi

CONFIGURATION="$xcode_cfg" SSHMON_TRACK="$SSHMON_TRACK" SSHMON_MAS_BUILD="$SSHMON_MAS_BUILD" \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH="${ONLY_ACTIVE_ARCH:-YES}" \
  bash scripts/build-xcode.sh

built_app="$PWD/.build/XcodeDerivedData/Build/Products/$xcode_cfg/SSH Mon.app"
app_dir="${cli_output:-${APP_OUTPUT:-$PWD/build/SSH Mon.app}}"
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
  if [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
    app_entitlements="$PWD/Config/macOS-MAS.entitlements"
  fi
fi

resolve_codesign_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    printf '%s' "$CODESIGN_IDENTITY"
    return
  fi
  local local_identity
  local_identity="$(sshmon_read_local_setting CODE_SIGN_IDENTITY)"
  if [[ -n "$local_identity" && "$local_identity" != *YOUR_REAL_TEAM_ID* && "$local_identity" != *'$'* ]]; then
    printf '%s' "$local_identity"
    return
  fi
  local team="$dev_team"
  local identities=""
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  local chosen=""
  if [[ -n "$identities" ]]; then
    if [[ "$SSHMON_MAS_BOOL" -eq 0 && "$xcode_cfg" == "Release" ]]; then
      if [[ -n "$team" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -F "($team)" | grep -F '"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
      if [[ -z "$chosen" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -F '"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
    fi
    if [[ -z "$chosen" && -n "$team" ]]; then
      chosen="$(printf '%s\n' "$identities" | grep -F "($team)" | grep -E '"Developer ID Application:|"Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    fi
    if [[ -z "$chosen" ]]; then
      chosen="$(printf '%s\n' "$identities" | grep -E '"Developer ID Application:|"Apple Development:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    fi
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
# Strip any hosted XCTest bundles left in DerivedData by prior `xcodebuild test` / `build-for-testing` runs.
rm -rf "$app_dir/Contents/PlugIns/"*.xctest
if [[ -d "$app_dir/Contents/PlugIns" ]]; then
  rmdir "$app_dir/Contents/PlugIns" 2>/dev/null || true
fi
strip_package_frameworks_rpaths "$app_dir/Contents/MacOS/SSHMonApp"
if [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
  rm -rf "$app_dir/Contents/Helpers"
else
  if [[ ! -x "$app_dir/Contents/Helpers/SSHMonAskpass" ]]; then
    echo "error: Direct Developer ID track requires Contents/Helpers/SSHMonAskpass, but it is missing." >&2
    exit 1
  fi
  if [[ -f "$PWD/mesh/netd/cmd/sshmon-netd/main.go" && ! -x "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
    echo "error: Direct Developer ID track requires Contents/Helpers/sshmon-netd, but it is missing." >&2
    exit 1
  fi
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

mac_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_dir/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "$mac_bundle_id" || "$mac_bundle_id" == *'$'* ]]; then
  mac_bundle_id="${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}"
fi
askpass_bundle_id="${AIRTTY_MAC_ASKPASS_BUNDLE_ID:-${mac_bundle_id}.askpass}"
netd_bundle_id="${AIRTTY_MAC_NETD_BUNDLE_ID:-${mac_bundle_id}.netd}"
widget_bundle_id=""
if [[ -f "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" ]]; then
  widget_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" 2>/dev/null || true)"
fi
if [[ -z "$widget_bundle_id" || "$widget_bundle_id" == *'$'* ]]; then
  widget_bundle_id="${AIRTTY_MAC_WIDGET_BUNDLE_ID:-${mac_bundle_id}.widgets}"
fi

if [[ "$SSHMON_MAS_BOOL" -eq 0 ]]; then
  codesign "${sign_args[@]}" --identifier "$askpass_bundle_id" "$app_dir/Contents/Helpers/SSHMonAskpass"
  if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
    codesign "${sign_args[@]}" --identifier "$netd_bundle_id" "$app_dir/Contents/Helpers/sshmon-netd"
  fi
fi
if [[ -d "$app_dir/Contents/PlugIns/SSHMonWidget.appex" && -n "$widget_entitlements" && -f "$widget_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$widget_entitlements" --identifier "$widget_bundle_id" "$app_dir/Contents/PlugIns/SSHMonWidget.appex"
fi
if [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
  if [[ -z "$app_entitlements" || ! -f "$app_entitlements" ]]; then
    app_entitlements="$PWD/Config/macOS-MAS.entitlements"
  fi
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier "$mac_bundle_id" "$app_dir"
elif [[ -n "$app_entitlements" && -f "$app_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier "$mac_bundle_id" "$app_dir"
else
  codesign "${sign_args[@]}" --identifier "$mac_bundle_id" "$app_dir"
fi

if [[ "${ONLY_ACTIVE_ARCH:-YES}" == "NO" ]]; then
  sshmon_verify_bundle_track "$app_dir" "$SSHMON_TRACK" --universal
else
  sshmon_verify_bundle_track "$app_dir" "$SSHMON_TRACK"
fi
printf '%s\n' "Built local macOS app (${SSHMON_TRACK_LABEL}): $app_dir"

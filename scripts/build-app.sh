#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SSHMON_ROOT="$PWD"
# shellcheck source=lib/dual-track.sh
source "$PWD/scripts/lib/dual-track.sh"

cli_track=""
cli_cfg=""
cli_output=""
cli_team=""
has_cli_team=0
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
      if [[ $# -lt 2 || -z "${2// }" ]]; then
        echo "error: --output requires a non-empty destination .app path." >&2
        exit 1
      fi
      cli_output="$2"
      shift 2
      ;;
    --output=*)
      cli_output="${1#*=}"
      if [[ -z "${cli_output// }" ]]; then
        echo "error: --output requires a non-empty destination .app path." >&2
        exit 1
      fi
      shift
      ;;
    --team)
      if [[ $# -lt 2 || -z "${2// }" ]]; then
        echo "error: --team requires a non-empty 10-character Apple Team ID." >&2
        exit 1
      fi
      cli_team="$2"
      has_cli_team=1
      shift 2
      ;;
    --team=*)
      cli_team="${1#*=}"
      if [[ -z "${cli_team// }" ]]; then
        echo "error: --team requires a non-empty 10-character Apple Team ID." >&2
        exit 1
      fi
      has_cli_team=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/build-app.sh [--track direct|mas] [--configuration Debug|Release] [--team <id>] [--output <path>]

Tracks:
  direct (Primary, default) Official Website Direct Developer ID: non-sandboxed, Hardened Runtime +
                            notarization ready, embeds Contents/Helpers/{sshmon-netd,SSHMonAskpass} + libSSHMonCoreMac.a
  mas    (Optional opt-in)  Mac App Store Sandbox: App Sandbox + in-process Go core, zero Contents/Helpers

Environment variables (all optional):
  SSHMON_TRACK=direct|mas       Preferred dual-track selector (default: direct)
  SSHMON_MAS_BUILD=NO|YES       Backward-compatible track selector (NO=direct, YES=mas)
  CONFIGURATION=Debug|Release   Build configuration (default: Debug)
  ONLY_ACTIVE_ARCH=YES|NO       Active arch only or universal (default: YES)
  APP_OUTPUT=<path>             Destination .app path (must end with <Name>.app; default: build/SSH Mon.app)
  CODESIGN_IDENTITY=<id>        Override signing identity (or CODE_SIGN_IDENTITY / Config/Local.xcconfig)
  DEVELOPMENT_TEAM=<id>         Override Team ID (default: Config/Local.xcconfig -> project.pbxproj -> Base.xcconfig)
EOF
      exit 0
      ;;
    *)
      echo "error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

validate_app_output_path() {
  local raw="$1"
  local trimmed="${raw%/}"
  local base_name
  base_name="$(basename "$trimmed")"
  if [[ -z "$trimmed" || "$trimmed" == "/" || "$trimmed" == "." || "$trimmed" == ".." || "$trimmed" == "$HOME" || "$trimmed" == "$PWD" ]]; then
    echo "error: Refusing unsafe --output path: '$raw'." >&2
    exit 1
  fi
  if [[ "$trimmed" != *.app || "$base_name" == ".app" || "$base_name" != ?*.app ]]; then
    echo "error: --output path must end with '<Name>.app': '$raw'." >&2
    exit 1
  fi
  if [[ -L "$trimmed" ]]; then
    echo "error: Refusing to replace symlink --output path: '$raw'." >&2
    exit 1
  fi
  if [[ -e "$trimmed" && ! -d "$trimmed" ]]; then
    echo "error: Refusing to overwrite existing non-directory --output path: '$raw'." >&2
    exit 1
  fi
  if [[ -d "$trimmed" ]]; then
    local dir_entries
    if ! dir_entries="$(find "$trimmed" -mindepth 1 -maxdepth 1 -print -quit)"; then
      echo "error: Failed to inspect existing --output directory: '$trimmed'." >&2
      exit 1
    fi
    if [[ -n "$dir_entries" ]]; then
      local existing_plist="$trimmed/Contents/Info.plist"
      if [[ ! -f "$existing_plist" ]]; then
        echo "error: Refusing to overwrite non-bundle directory (missing Contents/Info.plist): '$trimmed'." >&2
        exit 1
      fi
      local pkg_type exec_name
      pkg_type="$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$existing_plist" 2>/dev/null || true)"
      exec_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$existing_plist" 2>/dev/null || true)"
      if [[ "$pkg_type" != "APPL" || "$exec_name" != "SSHMonApp" ]]; then
        echo "error: Refusing to overwrite non-AirTTY bundle directory: '$trimmed'." >&2
        exit 1
      fi
    fi
  fi
  printf '%s' "$trimmed"
}

publish_staged_app() {
  local staged_bundle="$1"
  local target_bundle="$2"
  local out_parent backup_dir backup_app
  out_parent="$(dirname "$target_bundle")"
  if [[ ! -e "$target_bundle" ]]; then
    mv "$staged_bundle" "$target_bundle"
    return 0
  fi
  backup_dir="$(mktemp -d "$out_parent/.airtty-backup.XXXXXX")"
  backup_app="$backup_dir/previous.app"
  if ! mv "$target_bundle" "$backup_app"; then
    rmdir "$backup_dir" 2>/dev/null || true
    echo "error: Failed to move existing bundle aside; original untouched at: $target_bundle" >&2
    return 1
  fi
  if mv "$staged_bundle" "$target_bundle"; then
    rm -rf "$backup_dir" || echo "Warning: published $target_bundle, but failed to clean backup dir: $backup_dir" >&2
    return 0
  fi
  if mv "$backup_app" "$target_bundle"; then
    rmdir "$backup_dir" 2>/dev/null || true
    echo "error: Failed to publish staged app; restored original bundle at: $target_bundle" >&2
  else
    echo "error: Failed to publish AND restore original bundle. Original preserved intact at: $backup_app" >&2
  fi
  return 1
}

app_dir="$(validate_app_output_path "${cli_output:-${APP_OUTPUT:-$PWD/build/SSH Mon.app}}")"

raw_cfg="${cli_cfg:-${CONFIGURATION:-debug}}"
if [[ "$(printf '%s' "$raw_cfg" | tr '[:upper:]' '[:lower:]')" == "release" ]]; then
  xcode_cfg="Release"
else
  xcode_cfg="Debug"
fi
export CONFIGURATION="$xcode_cfg"

sshmon_resolve_track "$cli_track" "local"

sync_args=(--root "$PWD" --track "$SSHMON_TRACK" --configuration "$xcode_cfg")
if [[ "$has_cli_team" -eq 1 ]]; then
  sync_args+=(--team "$cli_team")
  dev_team="$(python3 -B "$PWD/scripts/sync-signing-config.py" "${sync_args[@]}" --target SSHMonApp --print-team)"
else
  dev_team="$(sshmon_read_team_id "SSHMonApp" "$xcode_cfg")"
fi

work_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/airtty-build-app.XXXXXX")"
stage_dir=""
cleanup_tmp() {
  rm -rf "$work_tmp_dir"
  if [[ -n "$stage_dir" && -d "$stage_dir" ]]; then
    rm -rf "$stage_dir"
  fi
}
trap cleanup_tmp EXIT

python3 -B "$PWD/scripts/sync-signing-config.py" "${sync_args[@]}"

app_group="$(python3 -B "$PWD/scripts/sync-signing-config.py" "${sync_args[@]}" --print-app-group)"
has_valid_app_group=0
if [[ -n "$app_group" && "$app_group" != *'$'* && ! "$app_group" =~ [[:space:]] ]]; then
  has_valid_app_group=1
fi

build_xcode_env=(
  "CONFIGURATION=$xcode_cfg"
  "SSHMON_TRACK=$SSHMON_TRACK"
  "SSHMON_MAS_BUILD=$SSHMON_MAS_BUILD"
  "CODE_SIGNING_ALLOWED=${CODE_SIGNING_ALLOWED:-NO}"
  "ONLY_ACTIVE_ARCH=${ONLY_ACTIVE_ARCH:-YES}"
)
if [[ -n "$dev_team" ]]; then
  build_xcode_env+=("DEVELOPMENT_TEAM=$dev_team")
fi
env "${build_xcode_env[@]}" bash scripts/build-xcode.sh

built_app="$PWD/.build/XcodeDerivedData/Build/Products/$xcode_cfg/SSH Mon.app"
out_parent="$(dirname "$app_dir")"
mkdir -p "$out_parent"
stage_dir="$(mktemp -d "$out_parent/.airtty-stage.XXXXXX")"
mkdir -p "$stage_dir/payload"
staged_app="$stage_dir/payload/$(basename "$app_dir")"

# Preserves Contents/embedded.provisionprofile if Xcode embedded one during build.
ditto "$built_app" "$staged_app"

mkdir -p "$staged_app/Contents/Resources/ThirdPartyNotices"
cp Packages/SwiftTerm/LICENSE "$staged_app/Contents/Resources/ThirdPartyNotices/SwiftTerm-LICENSE.txt"

if [[ -f "$PWD/.build/XcodeConfig/macOS.entitlements" ]]; then
  app_entitlements_src="$PWD/.build/XcodeConfig/macOS.entitlements"
elif [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
  app_entitlements_src="$PWD/Config/macOS-MAS.entitlements"
else
  app_entitlements_src="$PWD/Config/macOS.entitlements"
fi
if [[ -f "$PWD/.build/XcodeConfig/macOSWidget.entitlements" ]]; then
  widget_entitlements_src="$PWD/.build/XcodeConfig/macOSWidget.entitlements"
else
  widget_entitlements_src="$PWD/Config/macOSWidget.entitlements"
fi

if [[ "$has_valid_app_group" -eq 1 ]]; then
  /usr/libexec/PlistBuddy -c "Set :SSHMonAppGroup $app_group" "$staged_app/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$staged_app/Contents/Info.plist"
  if [[ -f "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" ]]; then
    /usr/libexec/PlistBuddy -c "Set :SSHMonAppGroup $app_group" "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" 2>/dev/null || \
      /usr/libexec/PlistBuddy -c "Add :SSHMonAppGroup string $app_group" "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist"
  fi
else
  rm -rf "$staged_app/Contents/PlugIns/SSHMonWidget.appex"
fi

resolve_codesign_identity() {
  if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    printf '%s' "$CODESIGN_IDENTITY"
    return
  fi
  if [[ -n "${CODE_SIGN_IDENTITY:-}" ]]; then
    printf '%s' "$CODE_SIGN_IDENTITY"
    return
  fi
  local local_identity
  local_identity="$(sshmon_read_local_xcconfig_file CODE_SIGN_IDENTITY)"
  if [[ -n "$local_identity" && "$local_identity" != *YOUR_REAL_TEAM_ID* && "$local_identity" != *'$'* ]]; then
    # If --team was explicitly passed on CLI, ignore a Local.xcconfig identity pinned to a different team.
    if [[ "$has_cli_team" -eq 0 || "$local_identity" == *"($dev_team)"* ]]; then
      printf '%s' "$local_identity"
      return
    fi
  fi
  local team="$dev_team"
  local identities=""
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  local chosen=""
  if [[ -n "$identities" ]]; then
    if [[ -n "$team" ]]; then
      if [[ "$SSHMON_MAS_BOOL" -eq 0 && "$xcode_cfg" == "Release" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -F "($team)" | grep -F '"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
      if [[ -z "$chosen" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -F "($team)" | grep -E '"Apple Development:|"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
    else
      if [[ "$SSHMON_MAS_BOOL" -eq 0 && "$xcode_cfg" == "Release" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -F '"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
      if [[ -z "$chosen" ]]; then
        chosen="$(printf '%s\n' "$identities" | grep -E '"Apple Development:|"Developer ID Application:' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
      fi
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

rm -f "$staged_app/Contents/MacOS/"*.debug.dylib "$staged_app/Contents/MacOS/"*.__preview.dylib
rm -rf "$staged_app/Contents/PlugIns/"*.xctest
if [[ -d "$staged_app/Contents/PlugIns" ]]; then
  rmdir "$staged_app/Contents/PlugIns" 2>/dev/null || true
fi
strip_package_frameworks_rpaths "$staged_app/Contents/MacOS/SSHMonApp"
if [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
  rm -rf "$staged_app/Contents/Helpers"
else
  if [[ ! -x "$staged_app/Contents/Helpers/SSHMonAskpass" ]]; then
    echo "error: Direct Developer ID track requires Contents/Helpers/SSHMonAskpass, but it is missing." >&2
    exit 1
  fi
  if [[ -f "$PWD/mesh/netd/cmd/sshmon-netd/main.go" && ! -x "$staged_app/Contents/Helpers/sshmon-netd" ]]; then
    echo "error: Direct Developer ID track requires Contents/Helpers/sshmon-netd, but it is missing." >&2
    exit 1
  fi
  strip_package_frameworks_rpaths "$staged_app/Contents/Helpers/SSHMonAskpass"
fi
strip_package_frameworks_rpaths "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/MacOS/SSHMonWidget"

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
  printf '%s\n' "Warning: ad-hoc codesign (-); set CODESIGN_IDENTITY or DEVELOPMENT_TEAM (Xcode Signing & Capabilities / Config/Local.xcconfig) for stable identity." >&2
fi

mac_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$staged_app/Contents/Info.plist" 2>/dev/null || true)"
if [[ -z "$mac_bundle_id" || "$mac_bundle_id" == *'$'* ]]; then
  mac_bundle_id="${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}"
fi
askpass_bundle_id="${AIRTTY_MAC_ASKPASS_BUNDLE_ID:-${mac_bundle_id}.askpass}"
netd_bundle_id="${AIRTTY_MAC_NETD_BUNDLE_ID:-${mac_bundle_id}.netd}"
widget_bundle_id=""
if [[ -f "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" ]]; then
  widget_bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$staged_app/Contents/PlugIns/SSHMonWidget.appex/Contents/Info.plist" 2>/dev/null || true)"
fi
if [[ -z "$widget_bundle_id" || "$widget_bundle_id" == *'$'* ]]; then
  widget_bundle_id="${AIRTTY_MAC_WIDGET_BUNDLE_ID:-${mac_bundle_id}.widgets}"
fi

# Render non-empty entitlements (expanding Xcode macros) so Direct capabilities (App Groups / iCloud / APNs /
# Associated Domains) are ALWAYS applied via --entitlements even when has_valid_app_group == 0.
app_entitlements=""
if [[ -f "$app_entitlements_src" ]]; then
  rendered_app_ent="$work_tmp_dir/macOS.entitlements"
  app_key_count="$(python3 -B "$PWD/scripts/sync-signing-config.py" "${sync_args[@]}" --target SSHMonApp --bundle-id "$mac_bundle_id" --render-entitlements "$app_entitlements_src" --output "$rendered_app_ent")"
  if [[ "$app_key_count" -gt 0 ]]; then
    app_entitlements="$rendered_app_ent"
  fi
fi

widget_entitlements=""
if [[ -d "$staged_app/Contents/PlugIns/SSHMonWidget.appex" && -f "$widget_entitlements_src" ]]; then
  rendered_widget_ent="$work_tmp_dir/macOSWidget.entitlements"
  widget_key_count="$(python3 -B "$PWD/scripts/sync-signing-config.py" "${sync_args[@]}" --target SSHMonWidget --bundle-id "$widget_bundle_id" --render-entitlements "$widget_entitlements_src" --output "$rendered_widget_ent")"
  if [[ "$widget_key_count" -gt 0 ]]; then
    widget_entitlements="$rendered_widget_ent"
  fi
fi

if [[ "$SSHMON_MAS_BOOL" -eq 0 ]]; then
  codesign "${sign_args[@]}" --identifier "$askpass_bundle_id" "$staged_app/Contents/Helpers/SSHMonAskpass"
  if [[ -f "$staged_app/Contents/Helpers/sshmon-netd" ]]; then
    codesign "${sign_args[@]}" --identifier "$netd_bundle_id" "$staged_app/Contents/Helpers/sshmon-netd"
  fi
fi
if [[ -d "$staged_app/Contents/PlugIns/SSHMonWidget.appex" && -n "$widget_entitlements" && -f "$widget_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$widget_entitlements" --identifier "$widget_bundle_id" "$staged_app/Contents/PlugIns/SSHMonWidget.appex"
fi
if [[ "$SSHMON_MAS_BOOL" -eq 1 ]]; then
  if [[ -z "$app_entitlements" || ! -f "$app_entitlements" ]]; then
    echo "error: MAS track requires non-empty sandbox entitlements." >&2
    exit 1
  fi
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier "$mac_bundle_id" "$staged_app"
elif [[ -n "$app_entitlements" && -f "$app_entitlements" ]]; then
  codesign "${sign_args[@]}" --entitlements "$app_entitlements" --identifier "$mac_bundle_id" "$staged_app"
else
  codesign "${sign_args[@]}" --identifier "$mac_bundle_id" "$staged_app"
fi

verify_args=()
if [[ "${ONLY_ACTIVE_ARCH:-YES}" == "NO" ]]; then
  verify_args+=(--universal)
fi
if [[ "$sign_identity" != "-" && -n "$dev_team" ]]; then
  verify_args+=(--team "$dev_team")
fi
sshmon_verify_bundle_track "$staged_app" "$SSHMON_TRACK" ${verify_args[@]+"${verify_args[@]}"}

publish_staged_app "$staged_app" "$app_dir"
printf '%s\n' "Built local macOS app (${SSHMON_TRACK_LABEL}): $app_dir"

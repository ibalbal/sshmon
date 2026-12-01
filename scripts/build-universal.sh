#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SSHMON_ROOT="$PWD"
# shellcheck source=lib/dual-track.sh
source "$PWD/scripts/lib/dual-track.sh"

cli_track=""
cli_cfg=""
cli_output=""
cli_zip=""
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
      [[ $# -ge 2 ]] || { echo "error: --configuration requires Release or Debug." >&2; exit 1; }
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
    --zip)
      [[ $# -ge 2 ]] || { echo "error: --zip requires a destination .zip path." >&2; exit 1; }
      cli_zip="$2"
      shift 2
      ;;
    --zip=*)
      cli_zip="${1#*=}"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/build-universal.sh [--track direct|mas] [--configuration Release|Debug] [--output <app_path>] [--zip <zip_path>]

Builds a universal (arm64 + x86_64) macOS app bundle and .zip archive for the selected track:
  direct (Primary, default) Official Website Direct Developer ID: non-sandboxed, Hardened Runtime +
                            timestamp (notarization-ready), universal Contents/Helpers/{sshmon-netd,SSHMonAskpass}
                            + libSSHMonCoreMac.a
  mas    (Optional opt-in)  Mac App Store Sandbox: sandboxed app, zero Contents/Helpers

Environment variables (all optional):
  SSHMON_TRACK=direct|mas       Preferred dual-track selector (default: direct)
  SSHMON_MAS_BUILD=NO|YES       Backward-compatible track selector (NO=direct, YES=mas)
  CONFIGURATION=Release|Debug   Build configuration (default: Release)
  APP_OUTPUT=<path>             Destination .app path (default: build/SSH Mon.app)
  ZIP_OUTPUT=<path>             Destination .zip path (default: build/SSH-Mon-<ver>-macOS-<track>-universal.zip)
EOF
      exit 0
      ;;
    *)
      echo "error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

sshmon_resolve_track "$cli_track" "local"

app_dir="${cli_output:-${APP_OUTPUT:-$PWD/build/SSH Mon.app}}"
cfg="${cli_cfg:-${CONFIGURATION:-Release}}"

CONFIGURATION="$cfg" ONLY_ACTIVE_ARCH=NO \
  SSHMON_TRACK="$SSHMON_TRACK" SSHMON_MAS_BUILD="$SSHMON_MAS_BUILD" \
  APP_OUTPUT="$app_dir" \
  bash scripts/build-app.sh

sshmon_verify_bundle_track "$app_dir" "$SSHMON_TRACK" --universal
/usr/bin/lipo -archs "$app_dir/Contents/MacOS/SSHMonApp"
if [[ "$SSHMON_MAS_BOOL" -eq 0 ]]; then
  /usr/bin/lipo -archs "$app_dir/Contents/Helpers/SSHMonAskpass"
  if [[ -f "$app_dir/Contents/Helpers/sshmon-netd" ]]; then
    /usr/bin/lipo -archs "$app_dir/Contents/Helpers/sshmon-netd"
  fi
fi
if [[ -x "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/MacOS/SSHMonWidget" ]]; then
  /usr/bin/lipo -archs "$app_dir/Contents/PlugIns/SSHMonWidget.appex/Contents/MacOS/SSHMonWidget"
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_dir/Contents/Info.plist")"
zip_path="${cli_zip:-${ZIP_OUTPUT:-$PWD/build/SSH-Mon-${version}-macOS-${SSHMON_TRACK}-universal.zip}}"
rm -f "$zip_path"
mkdir -p "$(dirname "$zip_path")"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app_dir" "$zip_path"
printf '%s\n' "Built universal macOS app (${SSHMON_TRACK_LABEL}): $app_dir"
printf '%s\n' "Built universal archive: $zip_path"

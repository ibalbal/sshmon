#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

SSHMON_ROOT="$PWD"
# shellcheck source=lib/dual-track.sh
source "$PWD/scripts/lib/dual-track.sh"

cli_track=""
cli_cfg=""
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
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/build-xcode.sh [--track direct|mas] [--configuration Debug|Release]

Environment variables (all optional):
  SSHMON_TRACK=direct|mas       Preferred dual-track selector (default: direct)
  SSHMON_MAS_BUILD=NO|YES       Backward-compatible track selector (NO=direct, YES=mas)
  CONFIGURATION=Debug|Release   Build configuration (default: Debug)
  CODE_SIGNING_ALLOWED=YES|NO   Signing mode (default: NO)
  ONLY_ACTIVE_ARCH=YES|NO       Active arch only or universal (default: YES)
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

raw_cfg="${cli_cfg:-${CONFIGURATION:-Debug}}"
if [[ "$(printf '%s' "$raw_cfg" | tr '[:upper:]' '[:lower:]')" == "release" ]]; then
  xcode_cfg="Release"
else
  xcode_cfg="Debug"
fi

python3 scripts/sync-signing-config.py

export CLANG_MODULE_CACHE_PATH="$PWD/.build/xcode-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/xcode-module-cache"
export SSHMON_SKIP_PREACTION_SYNC=1
signing="${CODE_SIGNING_ALLOWED:-NO}"
if [[ "$signing" == "NO" ]]; then
  export CFFIXED_USER_HOME="$PWD/.build/xcode-user"
fi

arguments=(
  "CLANG_MODULE_CACHE_PATH=$PWD/.build/xcode-module-cache"
  "SSHMON_MAS_BUILD=$SSHMON_MAS_BUILD"
  "SSHMON_SKIP_PREACTION_SYNC=1"
)
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then arguments+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"); fi
if [[ -n "${SSHMON_APP_GROUP:-}" ]]; then arguments+=("SSHMON_APP_GROUP=$SSHMON_APP_GROUP"); fi

printf '%s\n' "Building SSHMon (${xcode_cfg}) — ${SSHMON_TRACK_LABEL}"
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration "$xcode_cfg" \
  -destination 'platform=macOS' -derivedDataPath "$PWD/.build/XcodeDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED="$signing" ONLY_ACTIVE_ARCH="${ONLY_ACTIVE_ARCH:-YES}" \
  "${arguments[@]}" build

printf '%s\n' "Xcode product (${SSHMON_TRACK}): $PWD/.build/XcodeDerivedData/Build/Products/${xcode_cfg}/SSH Mon.app"

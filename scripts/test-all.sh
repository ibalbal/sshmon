#!/usr/bin/env bash
# Unified Apple-standard verification pipeline for SSHMon:
# 1. Static architecture, line-limit & dual-track gate (check-apple-standards.sh)
# 2. Modular SwiftPM package unit tests (Packages/SSHMonKit)
# 3. Hosted macOS app unit tests (SSHMonAppTests via BUNDLE_LOADER)
# 4. iOS app + WidgetKit Simulator build (build-ios.sh)
# 5. watchOS app + Complication Simulator build (build-watch.sh)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SSHMON_ROOT="$ROOT"
# shellcheck source=lib/dual-track.sh
source "$ROOT/scripts/lib/dual-track.sh"

cli_track=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --track)
      [[ $# -ge 2 ]] || { echo "error: --track requires 'mas' or 'direct'." >&2; exit 1; }
      cli_track="$2"
      shift 2
      ;;
    --track=*)
      cli_track="${1#*=}"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/test-all.sh [--track mas|direct]

Defaults to Track A (MAS Sandbox, SSHMON_MAS_BUILD=YES) unless overridden via
--track, SSHMON_TRACK, or SSHMON_MAS_BUILD so personal Config/Local.xcconfig
Direct settings do not unexpectedly trip MAS compliance tests.
EOF
      exit 0
      ;;
    *)
      echo "error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# Default to MAS track unless explicitly overridden on CLI/env (ignores Local.xcconfig track override).
sshmon_resolve_track "$cli_track" "mas"

echo "=================================================================="
echo "[1/5] Running Apple development standards gate (${SSHMON_TRACK_LABEL})..."
echo "=================================================================="
SSHMON_TRACK="$SSHMON_TRACK" SSHMON_MAS_BUILD="$SSHMON_MAS_BUILD" bash scripts/check-apple-standards.sh

echo "=================================================================="
echo "[2/5] Running SSHMonKit SwiftPM unit tests..."
echo "=================================================================="
mkdir -p "$ROOT/.build/spm-module-cache"
CLANG_MODULE_CACHE_PATH="$ROOT/.build/spm-module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/spm-module-cache" \
swift test --disable-sandbox \
  --package-path "$ROOT/Packages/SSHMonKit" \
  --scratch-path "$ROOT/.build/spm-sshmonkit"

echo "=================================================================="
echo "[3/5] Running macOS SSHMonAppTests via xcodebuild (${SSHMON_TRACK_LABEL})..."
echo "=================================================================="
python3 scripts/sync-signing-config.py
export CLANG_MODULE_CACHE_PATH="$ROOT/.build/xcode-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/xcode-module-cache"
export CFFIXED_USER_HOME="$ROOT/.build/xcode-user"
export SSHMON_SKIP_PREACTION_SYNC=1
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$CFFIXED_USER_HOME"
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$ROOT/.build/XcodeDerivedData" \
  -clonedSourcePackagesDirPath "$ROOT/.build/XcodeSourcePackages" \
  -packageCachePath "$ROOT/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution \
  -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO \
  ONLY_ACTIVE_ARCH=YES \
  "SSHMON_MAS_BUILD=$SSHMON_MAS_BUILD" \
  "SSHMON_SKIP_PREACTION_SYNC=1" \
  "CLANG_MODULE_CACHE_PATH=$CLANG_MODULE_CACHE_PATH" \
  test

echo "=================================================================="
echo "[4/5] Building SSHMonIOS + SSHMonIOSWidget (iOS Simulator)..."
echo "=================================================================="
bash scripts/build-ios.sh

echo "=================================================================="
echo "[5/5] Building SSHMonWatch + SSHMonWatchWidget (watchOS Simulator)..."
echo "=================================================================="
bash scripts/build-watch.sh

echo "=================================================================="
echo "ALL SSHMON GATES, TESTS, AND MULTIPLATFORM BUILDS PASSED."
echo "=================================================================="

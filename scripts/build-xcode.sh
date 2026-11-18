#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/generate-xcode-project.py
# Config is local project data, not an account/credential lookup. This script
# never registers certificates or enables provisioning updates automatically.
export CLANG_MODULE_CACHE_PATH="$PWD/.build/xcode-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/xcode-module-cache"
# Default to a compile-only package. Enable signing explicitly after configuring
# your real Team and App Group; unsigned builds cannot validate Widget sharing.
signing="${CODE_SIGNING_ALLOWED:-NO}"
if [[ "$signing" == "NO" ]]; then
  # Keep Foundation's manifest cache inside the workspace in restricted builds.
  export CFFIXED_USER_HOME="$PWD/.build/xcode-user"
fi
arguments=("CLANG_MODULE_CACHE_PATH=$PWD/.build/xcode-module-cache")
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then arguments+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"); fi
if [[ -n "${SERVERMONITOR_APP_GROUP:-}" ]]; then arguments+=("SERVERMONITOR_APP_GROUP=$SERVERMONITOR_APP_GROUP"); fi
xcodebuild -project ServerMonitor.xcodeproj -scheme ServerMonitor -configuration "${CONFIGURATION:-Debug}" \
  -destination 'platform=macOS' -derivedDataPath "$PWD/.build/XcodeDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES CODE_SIGNING_ALLOWED="$signing" ONLY_ACTIVE_ARCH="${ONLY_ACTIVE_ARCH:-YES}" \
  "${arguments[@]}" build
printf '%s\n' "Xcode product: $PWD/.build/XcodeDerivedData/Build/Products/${CONFIGURATION:-Debug}/Server Monitor.app"

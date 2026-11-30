#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/sync-signing-config.py
export CLANG_MODULE_CACHE_PATH="$PWD/.build/watch-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/watch-module-cache"
export CFFIXED_USER_HOME="$PWD/.build/watch-user"
export SSHMON_SKIP_PREACTION_SYNC=1
xcodebuild -project SSHMon.xcodeproj -scheme SSHMonWatch \
  -configuration "${CONFIGURATION:-Debug}" \
  -destination "${WATCH_DESTINATION:-generic/platform=watchOS Simulator}" \
  -derivedDataPath "$PWD/.build/WatchDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO SSHMON_SKIP_PREACTION_SYNC=1 "CLANG_MODULE_CACHE_PATH=$PWD/.build/watch-module-cache" build
printf '%s\n' "Watch product: $PWD/.build/WatchDerivedData/Build/Products"

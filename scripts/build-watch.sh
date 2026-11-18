#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/generate-xcode-project.py
export CLANG_MODULE_CACHE_PATH="$PWD/.build/watch-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/watch-module-cache"
export CFFIXED_USER_HOME="$PWD/.build/watch-user"
xcodebuild -project ServerMonitor.xcodeproj -scheme ServerMonitorWatch \
  -configuration "${CONFIGURATION:-Debug}" \
  -destination "${WATCH_DESTINATION:-generic/platform=watchOS Simulator}" \
  -derivedDataPath "$PWD/.build/WatchDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO "CLANG_MODULE_CACHE_PATH=$PWD/.build/watch-module-cache" build
printf '%s\n' "Watch product: $PWD/.build/WatchDerivedData/Build/Products"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

python3 scripts/sync-signing-config.py

export CLANG_MODULE_CACHE_PATH="$PWD/.build/ios-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ios-module-cache"
export SSHMON_SKIP_PREACTION_SYNC=1
signing="${CODE_SIGNING_ALLOWED:-NO}"
if [[ "$signing" == "NO" ]]; then
  export CFFIXED_USER_HOME="$PWD/.build/ios-user"
fi

arguments=("CLANG_MODULE_CACHE_PATH=$PWD/.build/ios-module-cache" "SSHMON_SKIP_PREACTION_SYNC=1")
if [[ "$signing" == "NO" ]]; then
  arguments+=("OTHER_SWIFT_FLAGS=\$(inherited) -disable-sandbox")
fi
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then arguments+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"); fi
if [[ -n "${SSHMON_IOS_GROUP:-}" ]]; then arguments+=("SSHMON_IOS_GROUP=$SSHMON_IOS_GROUP"); fi

xcodebuild -project SSHMon.xcodeproj -scheme SSHMonIOS \
  -configuration "${CONFIGURATION:-Debug}" \
  -destination "${IOS_DESTINATION:-generic/platform=iOS Simulator}" \
  -derivedDataPath "$PWD/.build/IOSDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED="$signing" ONLY_ACTIVE_ARCH="${ONLY_ACTIVE_ARCH:-YES}" \
  "${arguments[@]}" build

printf '%s\n' "iOS product: $PWD/.build/IOSDerivedData/Build/Products"

#!/bin/bash
# Xcode Run Script phase (SSHMonIOS): embeds SSHMonWatch.app into SSHMonIOS.app/Watch when
# SSHMON_EMBED_WATCH = YES (Config/Local.xcconfig) and building for a physical iPhone / Archive.
# Simulator builds (./scripts/build-ios.sh) and the default NO setting skip this phase cleanly
# without triggering any watchOS device compilation.
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

embed="$(printf '%s' "${SSHMON_EMBED_WATCH:-NO}" | tr '[:lower:]' '[:upper:]')"
dest_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Watch"
if [[ "$embed" != "YES" || "${PLATFORM_NAME:-}" != "iphoneos" ]]; then
  # Never leave a stale Watch payload behind after toggling SSHMON_EMBED_WATCH off.
  rm -rf "$dest_dir"
  echo "note: Skipping Watch embed (SSHMON_EMBED_WATCH=${SSHMON_EMBED_WATCH:-NO}, PLATFORM_NAME=${PLATFORM_NAME:-})."
  exit 0
fi

find_watch_app() {
  local candidates=(
    "$BUILD_DIR/${CONFIGURATION}-watchos/SSHMonWatch.app"
    "${OBJROOT:-}/UninstalledProducts/watchos/SSHMonWatch.app"
  )
  local cand
  for cand in "${candidates[@]}"; do
    if [[ -d "$cand" ]]; then
      (cd -P "$cand" && pwd)
      return 0
    fi
  done
  return 1
}

source_app="$(find_watch_app || true)"
if [[ -z "$source_app" ]]; then
  # Build SSHMonWatch in an isolated DerivedData so SWBBuildService does not contend with
  # the outer SSHMonIOS build database lock.
  watch_derived="${OBJROOT:-$SRCROOT/.build}/WatchEmbedDerivedData"
  watch_module_cache="$SRCROOT/.build/watch-embed-module-cache"
  mkdir -p "$watch_derived" "$watch_module_cache"
  extra_args=(
    "CLANG_MODULE_CACHE_PATH=$watch_module_cache"
    "SKIP_INSTALL=NO"
  )
  if [[ -n "${CODE_SIGNING_ALLOWED:-}" ]]; then
    extra_args+=("CODE_SIGNING_ALLOWED=$CODE_SIGNING_ALLOWED")
    if [[ "$CODE_SIGNING_ALLOWED" == "NO" ]]; then
      extra_args+=('OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox')
    fi
  fi
  if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
    extra_args+=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
  fi
  pkg_args=()
  if [[ -d "$SRCROOT/.build/XcodeSourcePackages" ]]; then
    pkg_args+=(
      -clonedSourcePackagesDirPath "$SRCROOT/.build/XcodeSourcePackages"
      -packageCachePath "$SRCROOT/.build/xcode-package-cache"
      -disableAutomaticPackageResolution
    )
  fi
  /usr/bin/env -i \
    PATH="$PATH" \
    HOME="${HOME:-}" \
    USER="${USER:-}" \
    LOGNAME="${LOGNAME:-}" \
    TMPDIR="${TMPDIR:-/tmp}" \
    CFFIXED_USER_HOME="${CFFIXED_USER_HOME:-}" \
    SWIFTPM_MODULECACHE_OVERRIDE="$watch_module_cache" \
    /usr/bin/xcrun xcodebuild \
      -project "$PROJECT_FILE_PATH" \
      -scheme SSHMonWatch \
      -configuration "${CONFIGURATION:-Release}" \
      -destination "generic/platform=watchOS" \
      -derivedDataPath "$watch_derived" \
      -IDEPackageSupportDisableManifestSandbox=YES \
      "${pkg_args[@]}" \
      "${extra_args[@]}" \
      build
  built_watch="$watch_derived/Build/Products/${CONFIGURATION:-Release}-watchos/SSHMonWatch.app"
  if [[ ! -d "$built_watch" ]]; then
    echo "error: SSHMON_EMBED_WATCH=YES 但构建后仍未找到 $built_watch" >&2
    exit 1
  fi
  source_app="$(cd -P "$built_watch" && pwd)"
fi

mkdir -p "$dest_dir"
rm -rf "$dest_dir/SSHMonWatch.app"
/usr/bin/ditto "$source_app" "$dest_dir/SSHMonWatch.app"
echo "note: Embedded $source_app -> $dest_dir/SSHMonWatch.app"

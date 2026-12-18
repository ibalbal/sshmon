#!/bin/bash
# Xcode Run Script phase (SSHMonIOS): builds the Go `SSHMonMobileCore` c-archive for the
# active iOS platform into $DERIVED_FILE_DIR/libSSHMonMobileCore.a (or reuses a prebuilt slice).
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

# shellcheck source=go-env.sh
source "$SRCROOT/scripts/xcode/go-env.sh"

slice_dir="$DERIVED_FILE_DIR/go-slices"
output="$DERIVED_FILE_DIR/libSSHMonMobileCore.a"
stamp="$slice_dir/mobile-core.stamp"
mkdir -p "$slice_dir"
fingerprint="${ARCHS:-}|${PLATFORM_NAME:-}|${IPHONEOS_DEPLOYMENT_TARGET:-}|${SDKROOT:-}|${SSHMON_USE_PREBUILT_MOBILE_CORE:-0}|$(go env GOVERSION)"

if [[ -f "$output" && -f "$stamp" && "$(cat "$stamp")" == "$fingerprint" && -z "$(sshmon_go_sources_newer_than "$stamp")" ]]; then
  echo "note: SSHMonMobileCore is up to date"
  exit 0
fi
rm -f "$stamp"
# Record the fingerprint only when the phase succeeds (including prebuilt fallbacks).
trap 'status=$?; if [[ $status -eq 0 && -f "$output" ]]; then printf "%s" "$fingerprint" > "$stamp"; fi' EXIT

try_prebuilt_xcframework() {
  local xcfw_slice="ios-arm64"
  if [[ "${PLATFORM_NAME:-}" == *simulator* ]]; then
    xcfw_slice="ios-arm64_x86_64-simulator"
  fi
  local candidates=(
    "$SRCROOT/.build/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
    "$SRCROOT/Packages/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
    "$SRCROOT/Vendor/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
  )
  if [[ -n "$main_repo_root" ]]; then
    candidates+=("$main_repo_root/.build/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a")
  fi
  for cand in "${candidates[@]}"; do
    if [[ -f "$cand" ]]; then
      echo "note: Using prebuilt SSHMonMobileCore archive: $cand"
      cp -f "$cand" "$output"
      return 0
    fi
  done
  return 1
}

if [[ "${SSHMON_USE_PREBUILT_MOBILE_CORE:-0}" == "1" ]]; then
  if try_prebuilt_xcframework; then exit 0; fi
fi

if [[ -n "$SSHMON_GO_MISSING" ]]; then
  if try_prebuilt_xcframework; then exit 0; fi
  echo "error: 未检测到 mesh/go.mod 要求的 Go 版本，安装方法见上一行提示，装好后重新编译，或运行 './scripts/build-mobile-xcframework.sh'。" >&2
  exit 1
fi

sshmon_configure_go_env

clang_bin="$(xcrun --sdk "$PLATFORM_NAME" --find clang)"
min_ios="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
if [[ "$PLATFORM_NAME" == *simulator* ]]; then
  min_flag="-mios-simulator-version-min=$min_ios"
else
  min_flag="-miphoneos-version-min=$min_ios"
fi

slice_libs=()
for arch in ${ARCHS:-arm64}; do
  case "$arch" in
    arm64) goarch="arm64" ;;
    x86_64) goarch="amd64" ;;
    *) continue ;;
  esac
  out_slice="$slice_dir/libSSHMonMobileCore-${arch}.a"
  cc_wrap="$slice_dir/cc-${arch}.sh"
  cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" -isysroot "$SDKROOT" "$min_flag" -arch "$arch" "\$@"
EOF
  chmod +x "$cc_wrap"
  build_log="$slice_dir/go-build-${arch}.log"
  if ! (
    cd "$SRCROOT/mesh"
    CGO_ENABLED=1 GOOS=ios GOARCH="$goarch" SDKROOT="$SDKROOT" \
      CC="$cc_wrap" CGO_CFLAGS="" CGO_LDFLAGS="" \
      go build -trimpath -buildmode=c-archive -o "$out_slice" ./mobile/cbridge
  ) >"$build_log" 2>&1; then
    cat "$build_log" >&2
    if try_prebuilt_xcframework; then exit 0; fi
    last_err="$(tail -n 3 "$build_log" | tr '\n' ' ')"
    echo "error: Build Go SSHMonMobileCore (${arch}) 编译失败: ${last_err}" >&2
    exit 1
  fi
  slice_libs+=("$out_slice")
done

if [[ "${#slice_libs[@]}" -eq 0 ]]; then
  if try_prebuilt_xcframework; then exit 0; fi
  echo "error: Build Go SSHMonMobileCore 未生成任何有效架构切片。" >&2
  exit 1
elif [[ "${#slice_libs[@]}" -eq 1 ]]; then
  cp -f "${slice_libs[0]}" "$output"
else
  lipo -create "${slice_libs[@]}" -output "$output"
fi

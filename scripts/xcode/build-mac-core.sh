#!/bin/bash
# Xcode Run Script phase (SSHMonApp): builds the Go `SSHMonCoreMac` c-archive for macOS
# into $DERIVED_FILE_DIR/libSSHMonCoreMac.a (linked as SSHMonMobileCore in BOTH tracks:
#   - Primary Track / Direct Developer ID (default, SSHMON_MAS_BUILD=NO): in-process NativeSSH engine
#   - Optional Track / MAS Sandbox (opt-in, SSHMON_MAS_BUILD=YES): full in-process Mesh + NativeSSH + HOST_SSH).
# Safe to invoke inside Xcode or standalone from CLI/CI.
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

SRCROOT="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
DERIVED_FILE_DIR="${DERIVED_FILE_DIR:-$SRCROOT/.build/mac-core}"

# shellcheck source=go-env.sh
source "$SRCROOT/scripts/xcode/go-env.sh"

platform="${PLATFORM_NAME:-macosx}"
sdk_root="${SDKROOT:-$(xcrun --sdk "$platform" --show-sdk-path)}"
min_mac="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
archs="${ARCHS:-$(uname -m)}"

slice_dir="$DERIVED_FILE_DIR/go-slices-mac"
output="$DERIVED_FILE_DIR/libSSHMonCoreMac.a"
stamp="$slice_dir/mac-core.stamp"
mkdir -p "$slice_dir"
fingerprint="${archs}|${platform}|${min_mac}|${sdk_root}|$(go env GOVERSION)"

if [[ -f "$output" && -f "$stamp" \
  && "$(cat "$stamp")" == "$fingerprint" \
  && ! "$SRCROOT/scripts/xcode/build-mac-core.sh" -nt "$stamp" \
  && ! "$SRCROOT/scripts/xcode/go-env.sh" -nt "$stamp" \
  && -z "$(sshmon_go_sources_newer_than "$stamp")" ]]; then
  echo "note: SSHMonCoreMac is up to date"
  exit 0
fi
rm -f "$stamp"
trap 'status=$?; if [[ $status -eq 0 && -f "$output" ]]; then printf "%s" "$fingerprint" > "$stamp"; fi' EXIT

if [[ -n "$SSHMON_GO_MISSING" ]]; then
  echo "error: 未检测到 mesh/go.mod 要求的 Go 版本，安装方法见上一行提示，装好后重新编译。" >&2
  exit 1
fi

sshmon_configure_go_env

clang_bin="$(xcrun --sdk "$platform" --find clang)"

slice_libs=()
for arch in $archs; do
  case "$arch" in
    arm64) goarch="arm64" ;;
    x86_64) goarch="amd64" ;;
    *) continue ;;
  esac
  out_slice="$slice_dir/libSSHMonCoreMac-${arch}.a"
  cc_wrap="$slice_dir/cc-mac-${arch}.sh"
  cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" -isysroot "$sdk_root" -mmacosx-version-min="$min_mac" -arch "$arch" "\$@"
EOF
  chmod +x "$cc_wrap"
  build_log="$slice_dir/go-build-mac-${arch}.log"
  if ! (
    cd "$SRCROOT/mesh"
    CGO_ENABLED=1 GOOS=darwin GOARCH="$goarch" SDKROOT="$sdk_root" \
      CC="$cc_wrap" CGO_CFLAGS="" CGO_LDFLAGS="" \
      go build -trimpath -buildmode=c-archive -o "$out_slice" ./mobile/cbridge
  ) >"$build_log" 2>&1; then
    cat "$build_log" >&2
    last_err="$(tail -n 3 "$build_log" | tr '\n' ' ')"
    echo "error: Build Go SSHMonCoreMac (${arch}) 编译失败: ${last_err}" >&2
    exit 1
  fi
  slice_libs+=("$out_slice")
done

if [[ "${#slice_libs[@]}" -eq 0 ]]; then
  echo "error: Build Go SSHMonCoreMac 未生成任何有效架构切片。" >&2
  exit 1
elif [[ "${#slice_libs[@]}" -eq 1 ]]; then
  cp -f "${slice_libs[0]}" "$output"
else
  /usr/bin/lipo -create "${slice_libs[@]}" -output "$output"
fi

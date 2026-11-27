#!/bin/bash
# Xcode Run Script phase (SSHMonApp): builds the universal cgo `sshmon-netd` helper into
# Contents/Helpers and signs it for notarization (hardened runtime + secure timestamp).
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

mas_build_raw="$(printf '%s' "${SSHMON_MAS_BUILD:-YES}" | tr '[:lower:]' '[:upper:]')"
if [[ "$mas_build_raw" != "NO" && "$mas_build_raw" != "0" && "$mas_build_raw" != "FALSE" && "$mas_build_raw" != "OFF" ]]; then
  if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
    helper_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
    rm -rf "$helper_dir"
  fi
  echo "note: SSHMON_MAS_BUILD=YES — skipping sshmon-netd and removing Contents/Helpers for Mac App Store sandbox compliance"
  exit 0
fi

[[ -f "$SRCROOT/mesh/netd/cmd/sshmon-netd/main.go" ]] || exit 0

# shellcheck source=go-env.sh
source "$SRCROOT/scripts/xcode/go-env.sh"

helper_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
helper="$helper_dir/sshmon-netd"
slice_dir="${DERIVED_FILE_DIR:-$SRCROOT/.build}/netd-slices"
stamp="$slice_dir/netd.stamp"
mkdir -p "$helper_dir" "$slice_dir"

signing_allowed="${CODE_SIGNING_ALLOWED:-YES}"
sign_id="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$sign_id" ]] || sign_id="-"
fingerprint="${ARCHS:-}|${CONFIGURATION:-}|${ACTION:-}|${MACOSX_DEPLOYMENT_TARGET:-}|${SDKROOT:-}|$signing_allowed|$sign_id"

# Fast path: Go sources unchanged since the last signed helper -> nothing to rebuild or re-sign.
if [[ -x "$helper" && -f "$stamp" && "$(cat "$stamp")" == "$fingerprint" && -z "$(sshmon_go_sources_newer_than "$stamp")" ]]; then
  echo "note: sshmon-netd is up to date"
  exit 0
fi
rm -f "$stamp"

if ! command -v go >/dev/null 2>&1; then
  if [[ -x "$SRCROOT/build/sshmon-netd" ]]; then
    cp -f "$SRCROOT/build/sshmon-netd" "$helper"
  elif [[ -x "$SRCROOT/.build/mesh/sshmon-netd" ]]; then
    cp -f "$SRCROOT/.build/mesh/sshmon-netd" "$helper"
  else
    echo "error: 未检测到 Go 编译环境（需 Go 1.24+），请先执行 'brew install go' 后重新编译。" >&2
    exit 1
  fi
else
  sshmon_configure_go_env
  clang_bin="$(xcrun --sdk "${PLATFORM_NAME:-macosx}" --find clang 2>/dev/null || command -v clang)"
  min_mac="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
  slice_bins=()
  for arch in ${ARCHS:-$(uname -m)}; do
    case "$arch" in
      arm64) goarch="arm64" ;;
      x86_64) goarch="amd64" ;;
      *) continue ;;
    esac
    cc_wrap="$slice_dir/cc-${arch}.sh"
    sysroot_flag=""
    if [[ -n "${SDKROOT:-}" && -d "${SDKROOT:-}" ]]; then sysroot_flag="-isysroot \"$SDKROOT\""; fi
    cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" $sysroot_flag "-mmacosx-version-min=$min_mac" -arch "$arch" "\$@"
EOF
    chmod +x "$cc_wrap"
    out_slice="$slice_dir/sshmon-netd-${arch}"
    (
      cd "$SRCROOT/mesh"
      CGO_ENABLED=1 GOOS=darwin GOARCH="$goarch" CC="$cc_wrap" \
        go build -trimpath -o "$out_slice" ./netd/cmd/sshmon-netd
    )
    slice_bins+=("$out_slice")
  done
  if [[ "${#slice_bins[@]}" -eq 0 ]]; then
    echo "error: sshmon-netd 未生成任何有效架构切片" >&2
    exit 1
  elif [[ "${#slice_bins[@]}" -eq 1 ]]; then
    cp -f "${slice_bins[0]}" "$helper"
  else
    /usr/bin/lipo -create "${slice_bins[@]}" -output "$helper"
  fi
fi

if [[ "$signing_allowed" != "NO" ]]; then
  sign_args=(--force --sign "$sign_id" --identifier com.sshmon.mac.netd)
  if [[ "$sign_id" == "-" ]]; then
    sign_args+=(--timestamp=none)
  else
    # Notarization requires the hardened runtime on every nested executable.
    sign_args+=(--options runtime)
    if [[ "${CONFIGURATION:-Debug}" == "Release" || "${ACTION:-build}" == "install" || "$sign_id" == "Developer ID"* ]]; then
      sign_args+=(--timestamp)
    else
      sign_args+=(--timestamp=none)
    fi
  fi
  /usr/bin/codesign "${sign_args[@]}" "$helper"
fi
printf '%s' "$fingerprint" > "$stamp"

#!/bin/bash
# Xcode Run Script phase (SSHMonApp):
#   - Primary Track (Direct Developer ID, default, SSHMON_MAS_BUILD=NO): ensures
#     Contents/Helpers/SSHMonAskpass is present (restoring from BUILT_PRODUCTS_DIR if a prior MAS
#     build removed Contents/Helpers), builds the universal cgo `sshmon-netd` helper into
#     Contents/Helpers, and signs nested helpers for Apple Notarization (Hardened Runtime + timestamp).
#   - Optional Track (MAS Sandbox, opt-in, SSHMON_MAS_BUILD=YES): strips Contents/Helpers completely
#     so the bundle contains zero external helper binaries (App Sandbox compliance).
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

SRCROOT="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

resolve_is_mas_build() {
  local raw="${SSHMON_MAS_BUILD:-}"
  if [[ -z "$raw" && -n "${SSHMON_TRACK:-}" ]]; then
    case "$(printf '%s' "$SSHMON_TRACK" | tr '[:upper:]' '[:lower:]')" in
      direct) raw="NO" ;;
      mas) raw="YES" ;;
    esac
  fi
  local upper
  upper="$(printf '%s' "${raw:-NO}" | tr '[:lower:]' '[:upper:]')"
  case "$upper" in
    YES|1|TRUE|ON) return 0 ;;
    *) return 1 ;;
  esac
}

slice_dir="${DERIVED_FILE_DIR:-$SRCROOT/.build}/netd-slices"
stamp="$slice_dir/netd.stamp"

if resolve_is_mas_build; then
  if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
    helper_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
    launch_agent_plist="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchAgents/com.airtty.netd.plist"
    rm -rf "$helper_dir"
    rm -f "$launch_agent_plist"
    rmdir "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchAgents" 2>/dev/null || true
    rmdir "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library" 2>/dev/null || true
  fi
  rm -f "$stamp"
  echo "note: SSHMON_MAS_BUILD=YES — skipping sshmon-netd and removing Contents/Helpers & LaunchAgent plist for Mac App Store sandbox compliance"
  exit 0
fi

[[ -f "$SRCROOT/mesh/netd/cmd/sshmon-netd/main.go" ]] || exit 0

# shellcheck source=go-env.sh
source "$SRCROOT/scripts/xcode/go-env.sh"

helper_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
helper="$helper_dir/sshmon-netd"
askpass_dst="$helper_dir/SSHMonAskpass"
askpass_src="${BUILT_PRODUCTS_DIR:-}/SSHMonAskpass"
mkdir -p "$helper_dir" "$slice_dir"

launch_agent_src="$SRCROOT/Config/LaunchAgents/com.airtty.netd.plist"
if [[ -f "$launch_agent_src" ]]; then
  launch_agent_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchAgents"
  mkdir -p "$launch_agent_dir"
  cp -f "$launch_agent_src" "$launch_agent_dir/com.airtty.netd.plist"
fi

signing_allowed="${CODE_SIGNING_ALLOWED:-YES}"
sign_id="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$sign_id" ]] || sign_id="-"
mac_bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:-${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}}"
askpass_bundle_id="${AIRTTY_MAC_ASKPASS_BUNDLE_ID:-${mac_bundle_id}.askpass}"
netd_bundle_id="${AIRTTY_MAC_NETD_BUNDLE_ID:-${mac_bundle_id}.netd}"

sign_nested_helper() {
  local target_bin="$1"
  local identifier="$2"
  [[ "$signing_allowed" != "NO" ]] || return 0
  local sign_args=(--force --sign "$sign_id" --identifier "$identifier")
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
  /usr/bin/codesign "${sign_args[@]}" "$target_bin"
}

# Switching MAS -> Direct incrementally can leave Contents/Helpers absent if Xcode cached
# the Embed SSHMonAskpass phase; restore SSHMonAskpass from BUILT_PRODUCTS_DIR if needed.
if [[ ! -x "$askpass_dst" && -x "$askpass_src" ]]; then
  cp -f "$askpass_src" "$askpass_dst"
  chmod +x "$askpass_dst"
  sign_nested_helper "$askpass_dst" "$askpass_bundle_id"
  echo "note: Restored Contents/Helpers/SSHMonAskpass for Direct Developer ID track"
fi

fingerprint="${ARCHS:-}|${CONFIGURATION:-}|${ACTION:-}|${MACOSX_DEPLOYMENT_TARGET:-}|${SDKROOT:-}|$signing_allowed|$sign_id|$askpass_bundle_id|$netd_bundle_id|$(go env GOVERSION)"

# Fast path: Go sources and scripts unchanged since the last signed helper -> nothing to rebuild or re-sign.
if [[ -x "$helper" && -f "$stamp" \
  && "$(cat "$stamp")" == "$fingerprint" \
  && ! "$SRCROOT/scripts/xcode/build-netd.sh" -nt "$stamp" \
  && ! "$SRCROOT/scripts/xcode/go-env.sh" -nt "$stamp" \
  && -z "$(sshmon_go_sources_newer_than "$stamp")" ]]; then
  echo "note: sshmon-netd is up to date"
  exit 0
fi
rm -f "$stamp"

if [[ -n "$SSHMON_GO_MISSING" ]]; then
  if [[ -x "$SRCROOT/build/sshmon-netd" ]]; then
    cp -f "$SRCROOT/build/sshmon-netd" "$helper"
  elif [[ -x "$SRCROOT/.build/mesh/sshmon-netd" ]]; then
    cp -f "$SRCROOT/.build/mesh/sshmon-netd" "$helper"
  else
    echo "error: 未检测到 mesh/go.mod 要求的 Go 版本，安装方法见上一行提示，装好后重新编译。" >&2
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

chmod +x "$helper"
sign_nested_helper "$helper" "$netd_bundle_id"
printf '%s' "$fingerprint" > "$stamp"

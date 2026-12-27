#!/bin/bash
# Xcode Run Script phase (SSHMonApp):
#   - Primary Track (Direct Developer ID, default, SSHMON_MAS_BUILD=NO): ensures
#     Contents/Helpers/SSHMonAskpass is present (restoring from BUILT_PRODUCTS_DIR if a prior MAS
#     build removed Contents/Helpers), installs Contents/Library/LaunchAgents/com.airtty.netd.plist,
#     builds the universal cgo `sshmon-netd` helper, signs and verifies nested helpers in a unique
#     same-directory temp file, and commits atomically with failure preservation.
#   - Optional Track (MAS Sandbox, opt-in, SSHMON_MAS_BUILD=YES): strips Contents/Helpers and
#     LaunchAgent plist completely so the bundle contains zero external helper binaries.
set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi

SRCROOT="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

temp_paths=()
cleanup() {
  if [[ "${#temp_paths[@]}" -gt 0 ]]; then
    rm -rf "${temp_paths[@]}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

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
  launch_agent_dst="$launch_agent_dir/com.airtty.netd.plist"
  mkdir -p "$launch_agent_dir"
  if [[ ! -f "$launch_agent_dst" ]] || ! cmp -s "$launch_agent_src" "$launch_agent_dst"; then
    plist_tmp="$(mktemp "$launch_agent_dir/.com.airtty.netd.plist.XXXXXX")"
    temp_paths+=("$plist_tmp")
    cp -f "$launch_agent_src" "$plist_tmp"
    chmod 0644 "$plist_tmp"
    mv -f "$plist_tmp" "$launch_agent_dst"
  fi
fi

case "$(printf '%s' "${CODE_SIGNING_ALLOWED:-YES}" | tr '[:upper:]' '[:lower:]')" in
  no|0|false|off) signing_allowed="NO" ;;
  *) signing_allowed="YES" ;;
esac
sign_id="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$sign_id" ]] || sign_id="-"
mac_bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:-${AIRTTY_MAC_BUNDLE_ID:-com.airtty.mac}}"
askpass_bundle_id="${AIRTTY_MAC_ASKPASS_BUNDLE_ID:-${mac_bundle_id}.askpass}"
netd_bundle_id="${AIRTTY_MAC_NETD_BUNDLE_ID:-${mac_bundle_id}.netd}"

sign_args=()
sign_key="unsigned"
if [[ "$signing_allowed" == "YES" ]]; then
  sign_args=(--force --sign "$sign_id")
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
  sign_key="${sign_args[*]}"
fi

sign_nested_helper() {
  [[ "${#sign_args[@]}" -gt 0 ]] || return 0
  /usr/bin/codesign "${sign_args[@]}" --identifier "$2" "$1"
}

verify_signature() {
  [[ "${#sign_args[@]}" -eq 0 ]] || /usr/bin/codesign --verify --strict --all-architectures "$1"
}

verify_helper() {
  local bin="$1" required_archs="$2" actual_archs arch
  [[ -f "$bin" && -x "$bin" && -s "$bin" ]] || {
    echo "error: helper binary missing, empty, or not executable: $bin" >&2
    return 1
  }
  if ! actual_archs="$(
    /usr/bin/otool -hv -arch all "$bin" 2>/dev/null | awk '
      /^[ \t]*Archive[ \t]*:/ { bad = 1; exit 1 }
      expect_row {
        expect_row = 0
        if ($1 != "MH_MAGIC_64" || $5 != "EXECUTE" || $2 == "") {
          bad = 1
          exit 1
        }
        arch = tolower($2)
        if (!(arch in seen)) {
          seen[arch] = 1
          out = (out == "" ? arch : out " " arch)
        }
        count++
        next
      }
      seen_mach {
        if ($1 != "magic") {
          bad = 1
          exit 1
        }
        seen_mach = 0
        expect_row = 1
        next
      }
      /^[ \t]*Mach header[ \t]*$/ { seen_mach = 1; next }
      $1 ~ /^MH_/ { bad = 1; exit 1 }
      END {
        if (bad || seen_mach || expect_row || count == 0) {
          exit 1
        }
        print out
      }
    '
  )" || [[ -z "$actual_archs" ]]; then
    echo "error: helper binary is not a valid 64-bit Mach-O executable: $bin" >&2
    return 1
  fi
  for arch in $required_archs; do
    if [[ " $actual_archs " != *" $arch "* ]]; then
      echo "error: helper binary $bin missing required architecture '$arch' (found: $actual_archs)" >&2
      return 1
    fi
  done
}

publish_helper() {
  local dest="$1" identifier="$2" required_archs="$3" stamp_path="$4" stamp_prefix="$5"
  shift 5
  local dest_dir dest_name staged_bin helper_sha stamp_dir stamp_tmp stamp_backup=""
  dest_dir="$(dirname "$dest")"
  dest_name="$(basename "$dest")"

  staged_bin="$(mktemp "$dest_dir/.${dest_name}.XXXXXX")"
  temp_paths+=("$staged_bin")
  if [[ "$#" -eq 1 ]]; then
    cp -f "$1" "$staged_bin"
  else
    /usr/bin/lipo -create "$@" -output "$staged_bin"
  fi
  chmod 0755 "$staged_bin"
  verify_helper "$staged_bin" "$required_archs"
  sign_nested_helper "$staged_bin" "$identifier"
  verify_signature "$staged_bin"

  if [[ -n "$stamp_path" ]]; then
    helper_sha="$(/usr/bin/shasum -a 256 "$staged_bin" | awk '{print $1}')"
    [[ -n "$helper_sha" ]]
    stamp_dir="$(dirname "$stamp_path")"
    stamp_tmp="$(mktemp "$stamp_dir/.netd.stamp.XXXXXX")"
    temp_paths+=("$stamp_tmp")
    printf '%s|%s\n' "$stamp_prefix" "$helper_sha" > "$stamp_tmp"
    if [[ -f "$stamp_path" ]]; then
      stamp_backup="$(mktemp "$stamp_dir/.netd.stamp.bak.XXXXXX")"
      temp_paths+=("$stamp_backup")
      ln -f "$stamp_path" "$stamp_backup"
    fi
    mv -f "$stamp_tmp" "$stamp_path"
  fi

  if ! mv -f "$staged_bin" "$dest"; then
    if [[ -n "$stamp_path" ]]; then
      if [[ -n "$stamp_backup" ]]; then
        if ! mv -f "$stamp_backup" "$stamp_path"; then
          echo "error: failed to restore stamp '$stamp_path' from backup '$stamp_backup' after helper commit failed" >&2
        fi
      else
        if ! rm -f "$stamp_path"; then
          echo "error: failed to remove uncommitted stamp '$stamp_path' after helper commit failed" >&2
        fi
      fi
    fi
    return 1
  fi
}

# Switching MAS -> Direct incrementally can leave Contents/Helpers absent if Xcode cached
# the Embed SSHMonAskpass phase; restore SSHMonAskpass from BUILT_PRODUCTS_DIR if needed.
if [[ ! -x "$askpass_dst" && -n "${BUILT_PRODUCTS_DIR:-}" && -f "$askpass_src" && -x "$askpass_src" ]]; then
  publish_helper "$askpass_dst" "$askpass_bundle_id" "" "" "" "$askpass_src"
  echo "note: Restored Contents/Helpers/SSHMonAskpass for Direct Developer ID track"
fi

target_archs=()
for arch in ${ARCHS:-$(uname -m)}; do
  case "$arch" in
    arm64|x86_64)
      if [[ "${#target_archs[@]}" -eq 0 || " ${target_archs[*]} " != *" $arch "* ]]; then
        target_archs+=("$arch")
      fi
      ;;
  esac
done
if [[ "${#target_archs[@]}" -eq 0 ]]; then
  echo "error: sshmon-netd 未生成任何有效架构切片" >&2
  exit 1
fi

min_mac="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
prebuilt_src=""
if [[ -n "${SSHMON_GO_MISSING:-}" ]]; then
  if [[ -f "$SRCROOT/build/sshmon-netd" && -x "$SRCROOT/build/sshmon-netd" ]]; then
    prebuilt_src="$SRCROOT/build/sshmon-netd"
  elif [[ -f "$SRCROOT/.build/mesh/sshmon-netd" && -x "$SRCROOT/.build/mesh/sshmon-netd" ]]; then
    prebuilt_src="$SRCROOT/.build/mesh/sshmon-netd"
  else
    echo "error: 未检测到 mesh/go.mod 要求的 Go 版本，安装方法见上一行提示，装好后重新编译。" >&2
    exit 1
  fi
  prebuilt_sha="$(/usr/bin/shasum -a 256 "$prebuilt_src" | awk '{print $1}')"
  source_key="prebuilt:${prebuilt_sha}"
else
  source_key="go:$(go env GOVERSION):${PLATFORM_NAME:-macosx}:${min_mac}:${SDKROOT:-}"
fi

stamp_prefix="${target_archs[*]}|${sign_key}|${netd_bundle_id}|${source_key}"

is_up_to_date() {
  [[ -x "$helper" && -s "$helper" && -f "$stamp" ]] || return 1
  [[ ! "$SRCROOT/scripts/xcode/build-netd.sh" -nt "$stamp" ]] || return 1
  [[ ! "$SRCROOT/scripts/xcode/go-env.sh" -nt "$stamp" ]] || return 1
  [[ ! -f "$SRCROOT/scripts/lib/go-toolchain.sh" || ! "$SRCROOT/scripts/lib/go-toolchain.sh" -nt "$stamp" ]] || return 1
  if [[ -z "${SSHMON_GO_MISSING:-}" && -n "$(sshmon_go_sources_newer_than "$stamp")" ]]; then
    return 1
  fi
  local helper_sha
  helper_sha="$(/usr/bin/shasum -a 256 "$helper" | awk '{print $1}')" || return 1
  [[ -n "$helper_sha" && "$(cat "$stamp")" == "${stamp_prefix}|${helper_sha}" ]] || return 1
  verify_helper "$helper" "${target_archs[*]}" >/dev/null 2>&1 || return 1
  verify_signature "$helper" >/dev/null 2>&1
}

# Fast path: helper, sources, scripts, and signing policy unchanged -> nothing to rebuild or re-sign.
if is_up_to_date; then
  echo "note: sshmon-netd is up to date"
  exit 0
fi

payloads=()
if [[ -n "${SSHMON_GO_MISSING:-}" ]]; then
  payloads=("$prebuilt_src")
else
  sshmon_configure_go_env
  clang_bin="$(xcrun --sdk "${PLATFORM_NAME:-macosx}" --find clang 2>/dev/null || command -v clang)"
  build_dir="$(mktemp -d "$slice_dir/.build.XXXXXX")"
  temp_paths+=("$build_dir")
  for arch in "${target_archs[@]}"; do
    case "$arch" in
      arm64) goarch="arm64" ;;
      x86_64) goarch="amd64" ;;
    esac
    cc_wrap="$build_dir/cc-${arch}.sh"
    if [[ -n "${SDKROOT:-}" && -d "${SDKROOT:-}" ]]; then
      printf '#!/bin/sh\nexec "%s" -isysroot "%s" "-mmacosx-version-min=%s" -arch "%s" "$@"\n' \
        "$clang_bin" "$SDKROOT" "$min_mac" "$arch" > "$cc_wrap"
    else
      printf '#!/bin/sh\nexec "%s" "-mmacosx-version-min=%s" -arch "%s" "$@"\n' \
        "$clang_bin" "$min_mac" "$arch" > "$cc_wrap"
    fi
    chmod 0755 "$cc_wrap"
    out_slice="$build_dir/sshmon-netd-${arch}"
    (
      cd "$SRCROOT/mesh"
      CGO_ENABLED=1 GOOS=darwin GOARCH="$goarch" CC="$cc_wrap" \
        go build -trimpath -o "$out_slice" ./netd/cmd/sshmon-netd
    )
    payloads+=("$out_slice")
  done
fi

publish_helper "$helper" "$netd_bundle_id" "${target_archs[*]}" "$stamp" "$stamp_prefix" "${payloads[@]}"

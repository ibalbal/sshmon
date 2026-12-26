#!/bin/bash
# Shared dual-track macOS distribution helper (sourced by build/check scripts).
#
# Tracks:
#   - direct (Primary, default): SSHMON_MAS_BUILD=NO  — Official Website Direct Developer ID,
#            non-sandboxed, Hardened Runtime + notarization ready, embeds
#            Contents/Helpers/{sshmon-netd,SSHMonAskpass} + libSSHMonCoreMac.a.
#   - mas    (Optional opt-in):  SSHMON_MAS_BUILD=YES — Mac App Store App Sandbox,
#            in-process Go core (SSHMonMobileCore), zero Contents/Helpers.

sshmon_repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd
}

# Read a setting from Config/Local.xcconfig using Xcode's last-assignment-wins semantics.
# Sets SSHMON_LOCAL_FOUND=1 and prints the value if defined; otherwise SSHMON_LOCAL_FOUND=0.
sshmon_read_local_xcconfig_file() {
  local key="$1"
  local root="${SSHMON_ROOT:-$(sshmon_repo_root)}"
  local local_file="$root/Config/Local.xcconfig"
  SSHMON_LOCAL_FOUND=0
  if [[ ! -f "$local_file" ]]; then
    return 0
  fi
  local result
  result="$(awk -v k="$key" '
    {
      sub(/\/\/.*/, "", $0)
      if (match($0, "^[[:space:]]*" k "[[:space:]]*=")) {
        val = substr($0, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", val)
        sub(/[[:space:]]+$/, "", val)
        gsub(/^"|"$/, "", val)
        found = 1
        last = val
      }
    }
    END {
      if (found) {
        print "FOUND:" last
      }
    }
  ' "$local_file")"
  if [[ "$result" == FOUND:* ]]; then
    SSHMON_LOCAL_FOUND=1
    printf '%s' "${result#FOUND:}"
  fi
}

# Read a setting with precedence: environment variable > Config/Local.xcconfig.
sshmon_read_local_setting() {
  local key="$1"
  if [[ -n "${!key+x}" ]]; then
    printf '%s' "${!key}"
    return 0
  fi
  sshmon_read_local_xcconfig_file "$key"
}

# Resolve DEVELOPMENT_TEAM with unified precedence:
#   CLI/env > Config/Local.xcconfig > SSHMon.xcodeproj/project.pbxproj > Config/Base.xcconfig
# Usage: sshmon_read_team_id [target_name] [configuration]
sshmon_read_team_id() {
  local target_name="${1:-}"
  local configuration="${2:-${CONFIGURATION:-}}"
  local root="${SSHMON_ROOT:-$(sshmon_repo_root)}"
  local sync_script="$root/scripts/sync-signing-config.py"
  if [[ ! -f "$sync_script" ]]; then
    sync_script="$(sshmon_repo_root)/scripts/sync-signing-config.py"
  fi
  local args=("--root" "$root" "--print-team")
  if [[ -n "$target_name" ]]; then
    args+=("--target" "$target_name")
  fi
  if [[ -n "$configuration" ]]; then
    args+=("--configuration" "$configuration")
  fi
  python3 -B "$sync_script" "${args[@]}"
}

sshmon_normalize_bool_flag() {
  local name="$1"
  local raw="$2"
  local upper
  upper="$(printf '%s' "$raw" | tr '[:lower:]' '[:upper:]')"
  case "$upper" in
    YES|1|TRUE|ON) printf 'YES' ;;
    NO|0|FALSE|OFF) printf 'NO' ;;
    *)
      echo "error: Invalid value for ${name}: '${raw}' (expected YES/NO, 1/0, true/false, or on/off)." >&2
      return 1
      ;;
  esac
}

sshmon_normalize_track_name() {
  local raw="$1"
  local lower
  lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    mas) printf 'mas' ;;
    direct) printf 'direct' ;;
    *)
      echo "error: Invalid track '${raw}' (expected 'direct' or 'mas')." >&2
      return 1
      ;;
  esac
}

# Resolve effective macOS distribution track.
# Usage: sshmon_resolve_track [cli_track_override] [default_source: local|direct|mas]
sshmon_resolve_track() {
  local cli_track="${1:-}"
  local default_source="${2:-local}"
  local resolved_mas=""

  if [[ -n "$cli_track" ]]; then
    local norm_cli
    norm_cli="$(sshmon_normalize_track_name "$cli_track")" || return 1
    if [[ "$norm_cli" == "mas" ]]; then
      resolved_mas="YES"
    else
      resolved_mas="NO"
    fi
  else
    local env_track_mas=""
    local env_flag_mas=""
    if [[ -n "${SSHMON_TRACK:-}" ]]; then
      local norm_env_track
      norm_env_track="$(sshmon_normalize_track_name "$SSHMON_TRACK")" || return 1
      [[ "$norm_env_track" == "mas" ]] && env_track_mas="YES" || env_track_mas="NO"
    fi
    if [[ -n "${SSHMON_MAS_BUILD:-}" ]]; then
      env_flag_mas="$(sshmon_normalize_bool_flag "SSHMON_MAS_BUILD" "$SSHMON_MAS_BUILD")" || return 1
    fi

    if [[ -n "$env_track_mas" && -n "$env_flag_mas" && "$env_track_mas" != "$env_flag_mas" ]]; then
      echo "error: Conflicting environment settings: SSHMON_TRACK=${SSHMON_TRACK} vs SSHMON_MAS_BUILD=${SSHMON_MAS_BUILD}." >&2
      return 1
    elif [[ -n "$env_flag_mas" ]]; then
      resolved_mas="$env_flag_mas"
    elif [[ -n "$env_track_mas" ]]; then
      resolved_mas="$env_track_mas"
    elif [[ "$default_source" == "local" ]]; then
      local local_track_val local_mas_val local_track_mas="" local_flag_mas=""
      local_track_val="$(sshmon_read_local_xcconfig_file SSHMON_TRACK)" || return 1
      if [[ -n "$local_track_val" ]]; then
        local norm_local_track
        norm_local_track="$(sshmon_normalize_track_name "$local_track_val")" || return 1
        [[ "$norm_local_track" == "mas" ]] && local_track_mas="YES" || local_track_mas="NO"
      fi
      local_mas_val="$(sshmon_read_local_xcconfig_file SSHMON_MAS_BUILD)" || return 1
      if [[ -n "$local_mas_val" ]]; then
        local_flag_mas="$(sshmon_normalize_bool_flag "SSHMON_MAS_BUILD (Config/Local.xcconfig)" "$local_mas_val")" || return 1
      fi
      if [[ -n "$local_track_mas" && -n "$local_flag_mas" && "$local_track_mas" != "$local_flag_mas" ]]; then
        echo "error: Conflicting Config/Local.xcconfig settings: SSHMON_TRACK=${local_track_val} vs SSHMON_MAS_BUILD=${local_mas_val}." >&2
        return 1
      elif [[ -n "$local_flag_mas" ]]; then
        resolved_mas="$local_flag_mas"
      elif [[ -n "$local_track_mas" ]]; then
        resolved_mas="$local_track_mas"
      fi
    fi
  fi

  if [[ -z "$resolved_mas" ]]; then
    if [[ "$default_source" == "mas" ]]; then
      resolved_mas="YES"
    else
      resolved_mas="NO"
    fi
  fi

  export SSHMON_MAS_BUILD="$resolved_mas"
  if [[ "$resolved_mas" == "YES" ]]; then
    export SSHMON_TRACK="mas"
    export SSHMON_MAS_BOOL=1
    export SSHMON_TRACK_LABEL="Mac App Store Sandbox (Opt-in, SSHMON_MAS_BUILD=YES)"
  else
    export SSHMON_TRACK="direct"
    export SSHMON_MAS_BOOL=0
    export SSHMON_TRACK_LABEL="Official Website Direct Developer ID (Default, SSHMON_MAS_BUILD=NO)"
  fi
}

# Verify a built/signed macOS .app bundle satisfies all invariants of the target track.
# Usage: sshmon_verify_bundle_track <app_dir> <direct|mas> [--universal] [--team <team_id>]
sshmon_verify_bundle_track() {
  local app_dir="$1"
  local track
  track="$(sshmon_normalize_track_name "$2")" || return 1
  shift 2
  local require_universal=0
  local expected_team=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --universal)
        require_universal=1
        shift
        ;;
      --team)
        if [[ $# -lt 2 || -z "${2// }" ]]; then
          echo "error: --team requires a non-empty 10-character Apple Team ID." >&2
          return 1
        fi
        expected_team="$2"
        shift 2
        ;;
      --team=*)
        expected_team="${1#*=}"
        if [[ -z "${expected_team// }" ]]; then
          echo "error: --team requires a non-empty 10-character Apple Team ID." >&2
          return 1
        fi
        shift
        ;;
      *)
        echo "error: Unknown sshmon_verify_bundle_track argument: $1" >&2
        return 1
        ;;
    esac
  done

  local root="${SSHMON_ROOT:-$(sshmon_repo_root)}"
  local main_bin="$app_dir/Contents/MacOS/SSHMonApp"
  local helpers_dir="$app_dir/Contents/Helpers"
  local askpass_bin="$helpers_dir/SSHMonAskpass"
  local netd_bin="$helpers_dir/sshmon-netd"
  local widget_appex="$app_dir/Contents/PlugIns/SSHMonWidget.appex"
  local widget_bin="$widget_appex/Contents/MacOS/SSHMonWidget"

  if [[ ! -x "$main_bin" ]]; then
    echo "error: Missing executable main binary: $main_bin" >&2
    return 1
  fi

  local verify_flags=(--verify --strict)
  if [[ "$require_universal" -eq 1 ]]; then
    verify_flags+=(--all-architectures)
  fi

  # 1. Verify in-process Go core (SSHMonMobileCore / libSSHMonCoreMac.a) is linked in BOTH tracks.
  if [[ "$require_universal" -eq 1 ]]; then
    local arch
    for arch in arm64 x86_64; do
      if ! /usr/bin/nm -arch "$arch" -gU "$main_bin" 2>/dev/null | awk '/SMMobile_Init/ { found = 1 } END { exit !found }'; then
        echo "error: $main_bin ($arch) is missing exported SMMobile_Init symbol (libSSHMonCoreMac.a / SSHMonMobileCore not linked)." >&2
        return 1
      fi
    done
  else
    if ! /usr/bin/nm -gU "$main_bin" 2>/dev/null | awk '/SMMobile_Init/ { found = 1 } END { exit !found }'; then
      echo "error: $main_bin is missing exported SMMobile_Init symbol (libSSHMonCoreMac.a / SSHMonMobileCore not linked)." >&2
      return 1
    fi
  fi

  # 2. Verify track-specific Contents/Helpers invariants.
  if [[ "$track" == "mas" ]]; then
    if [[ -e "$helpers_dir" ]]; then
      echo "error: MAS sandbox bundle must NOT contain Contents/Helpers, found: $helpers_dir" >&2
      ls -la "$helpers_dir" >&2 || true
      return 1
    fi
  else
    if [[ ! -x "$askpass_bin" ]]; then
      echo "error: Direct bundle is missing executable helper: $askpass_bin" >&2
      return 1
    fi
    /usr/bin/codesign "${verify_flags[@]}" "$askpass_bin" || return 1

    if [[ -f "$root/mesh/netd/cmd/sshmon-netd/main.go" ]]; then
      if [[ ! -x "$netd_bin" ]]; then
        echo "error: Direct bundle is missing executable helper: $netd_bin" >&2
        return 1
      fi
      /usr/bin/codesign "${verify_flags[@]}" "$netd_bin" || return 1
    fi
  fi

  # 3. Verify no hosted XCTest bundles leaked into Contents/PlugIns, then verify widget & deep app signature.
  if [[ -d "$app_dir/Contents/PlugIns" ]]; then
    local leaked_xctest
    leaked_xctest="$(find "$app_dir/Contents/PlugIns" -maxdepth 1 -name '*.xctest' -print -quit)" || return 1
    if [[ -n "$leaked_xctest" ]]; then
      echo "error: Packaged app bundle must NOT contain test bundles, found: $leaked_xctest" >&2
      return 1
    fi
  fi
  if [[ -d "$widget_appex" ]]; then
    /usr/bin/codesign "${verify_flags[@]}" "$widget_appex" || return 1
  fi
  /usr/bin/codesign "${verify_flags[@]}" --deep "$app_dir" || return 1

  # 4. Verify embedded entitlements match track (app-sandbox MUST be boolean true for MAS, absent for Direct),
  #    Widget stays sandboxed, native codesign TeamIdentifier matches expected --team (when non-adhoc / requested),
  #    and Developer ID notarization flags (Hardened Runtime + Timestamp) are present.
  python3 -B - "$app_dir" "$track" "$askpass_bin" "$netd_bin" "$widget_appex" "$expected_team" <<'PYEOF' || return 1
import os
import plistlib
import re
import subprocess
import sys

app_dir, track, askpass_bin, netd_bin, widget_appex, expected_team = sys.argv[1:7]


def inspect_entitlements(target: str) -> dict[str, object]:
    proc = subprocess.run(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", target],
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.stderr.write(f"error: codesign entitlement inspection failed for {target}: {proc.stderr.decode('utf-8', 'replace')}\n")
        sys.exit(1)
    return plistlib.loads(proc.stdout) if proc.stdout.strip() else {}


def inspect_codesign(target: str) -> str:
    res = subprocess.run(["/usr/bin/codesign", "-dvv", target], capture_output=True, text=True)
    if res.returncode != 0:
        sys.stderr.write(f"error: codesign -dvv failed for {target}: {res.stderr}\n")
        sys.exit(1)
    return res.stderr


entitlements = inspect_entitlements(app_dir)
if track == "mas":
    if entitlements.get("com.apple.security.app-sandbox") is not True:
        sys.stderr.write(f"error: MAS bundle {app_dir} must set com.apple.security.app-sandbox = true (boolean).\n")
        sys.exit(1)
    required = [
        "com.apple.security.network.client",
        "com.apple.security.network.server",
        "com.apple.security.files.user-selected.read-write",
        "com.apple.security.files.bookmarks.app-scope",
    ]
    missing = [k for k in required if entitlements.get(k) is not True]
    if missing:
        sys.stderr.write(f"error: MAS bundle {app_dir} is missing required sandbox entitlements: {', '.join(missing)}\n")
        sys.exit(1)
else:
    if "com.apple.security.app-sandbox" in entitlements:
        sys.stderr.write(f"error: Direct bundle {app_dir} MUST NOT carry com.apple.security.app-sandbox.\n")
        sys.exit(1)

if os.path.isdir(widget_appex):
    widget_ent = inspect_entitlements(widget_appex)
    if widget_ent.get("com.apple.security.app-sandbox") is not True:
        sys.stderr.write(f"error: macOS Widget {widget_appex} must set com.apple.security.app-sandbox = true.\n")
        sys.exit(1)

main_info = inspect_codesign(app_dir)
signed_targets = [app_dir]
if track == "direct":
    signed_targets.append(askpass_bin)
    if os.path.isfile(netd_bin):
        signed_targets.append(netd_bin)
if os.path.isdir(widget_appex):
    signed_targets.append(widget_appex)

if expected_team:
    for target in signed_targets:
        info = main_info if target == app_dir else inspect_codesign(target)
        m = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", info, re.MULTILINE)
        actual = m.group(1) if m else ""
        if "Signature=adhoc" in info or actual != expected_team:
            sys.stderr.write(
                f"error: Target {target} signed with TeamIdentifier={actual or '(none/adhoc)'!r}, "
                f"expected {expected_team!r}.\n"
            )
            sys.exit(1)

if track == "direct" and "Authority=Developer ID Application:" in main_info:
    for target in signed_targets:
        info = main_info if target == app_dir else inspect_codesign(target)
        if not re.search(r"flags=.*\bruntime\b", info):
            sys.stderr.write(f"error: Developer ID target {target} is missing Hardened Runtime (--options runtime).\n")
            sys.exit(1)
        if "Timestamp=" not in info:
            sys.stderr.write(f"error: Developer ID target {target} is missing a secure timestamp (--timestamp).\n")
            sys.exit(1)
PYEOF

  # 5. Verify universal architectures when requested.
  if [[ "$require_universal" -eq 1 ]]; then
    local bins=("$main_bin")
    if [[ "$track" == "direct" ]]; then
      bins+=("$askpass_bin")
      if [[ -x "$netd_bin" ]]; then
        bins+=("$netd_bin")
      fi
    fi
    if [[ -x "$widget_bin" ]]; then
      bins+=("$widget_bin")
    fi
    local bin archs
    for bin in "${bins[@]}"; do
      archs="$(/usr/bin/lipo -archs "$bin")" || return 1
      if [[ " $archs " != *" arm64 "* || " $archs " != *" x86_64 "* ]]; then
        echo "error: Expected universal binary (arm64 + x86_64) for $bin, got: $archs" >&2
        return 1
      fi
    done
  fi
}

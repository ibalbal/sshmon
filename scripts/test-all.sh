#!/usr/bin/env bash
# Whole-project gate for AirTTY: one command covers the standards checks, Go (vet, tests, race),
# both Swift packages, the macOS App tests against a netd fixture built from the current source,
# and the iOS + Widget build.
#
# Every run (pass, fail, interrupted) writes .build/test-all/<timestamp>-<pid>/summary.txt with the
# source state at start and end, fixture provenance, per-step timing and exit codes, parsed test
# results, skipped tests by category, the required real-process tests and the verdict:
#   PASS            full run, every step passed, required tests ran and passed, source unchanged,
#                   fixture built by this run
#   PARTIAL         --only was used and everything selected passed
#   NOT-ACCEPTANCE  an external netd fixture was supplied (exit code unchanged)
#   FAIL            a step failed or was interrupted, or the source changed during the run (STALE)

set -euo pipefail
set -m

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SSHMON_ROOT="$ROOT"
# shellcheck source=lib/dual-track.sh
source "$ROOT/scripts/lib/dual-track.sh"
# shellcheck source=lib/test-all-runner.sh
source "$ROOT/scripts/lib/test-all-runner.sh"
# shellcheck source=lib/go-toolchain.sh
source "$ROOT/scripts/lib/go-toolchain.sh"
sshmon_use_go_toolchain "$ROOT" || exit 1

usage() {
  cat <<'EOF'
Usage: ./scripts/test-all.sh [--track direct|mas] [--only <steps>]

Defaults to Official Website Direct Developer ID (SSHMON_MAS_BUILD=NO) unless overridden via
--track, SSHMON_TRACK, or SSHMON_MAS_BUILD so personal Config/Local.xcconfig overrides do not
silently drift CI/verification runs.

--only takes a comma-separated list of steps or groups and marks the run PARTIAL:
  standards  apple-standards, data-isolation, unwired-hooks, go-file-size
  go         go-vet, go-test, go-race
  swift      swift-sshmonkit, swift-swiftterm
  app        netd-fixture, macos-app
  ios        ios-build, ios-tests
  required-tests runs automatically after go-test, swift-sshmonkit or macos-app; macos-app pulls in netd-fixture; ios-tests pulls in ios-build.

The netd fixture is always built from the current source into the run directory and passed to the
App tests. Setting TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR (or AIRTTY_NETD_KILL_FIXTURE_DIR) passes
that directory instead; the run is then recorded as NOT-ACCEPTANCE.
EOF
}

command_line="./scripts/test-all.sh${*:+ $*}"
cli_track=""
only=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --track)
      [[ $# -ge 2 ]] || { echo "error: --track requires 'direct' or 'mas'." >&2; exit 1; }
      cli_track="$2"
      shift 2
      ;;
    --track=*)
      cli_track="${1#*=}"
      shift
      ;;
    --only)
      [[ $# -ge 2 ]] || { echo "error: --only requires a step list." >&2; exit 1; }
      only="$2"
      shift 2
      ;;
    --only=*)
      only="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# Default to Direct track unless explicitly overridden on CLI/env (ignores Local.xcconfig track override).
sshmon_resolve_track "$cli_track" "direct"

GO_RACE_PACKAGES=(./ptyhost/... ./connsvc/... ./netd/... ./conn/... ./sshcore/...)
XCODE_CONFIGURATION="Debug"

go_env() {
  export GOPATH="$ROOT/.build/gopath"
  export GOMODCACHE="$GOPATH/pkg/mod" GOCACHE="$ROOT/.build/gocache"
  export GOFLAGS="-mod=readonly"
}

step_apple_standards() {
  SSHMON_TRACK="$SSHMON_TRACK" SSHMON_MAS_BUILD="$SSHMON_MAS_BUILD" bash scripts/check-apple-standards.sh
}

step_data_isolation() {
  bash scripts/check-data-isolation.sh
}

step_unwired_hooks() {
  bash scripts/check-unwired-hooks.sh
}

step_go_file_size() {
  bash scripts/check-go-file-size.sh
}

step_go_vet() {
  go_env
  cd "$ROOT/mesh"
  go vet ./...
}

# Keep the original step and parser exit codes. Retries have separate logs and evidence.
diagnose_cases() {
  python3 -B "$ROOT/scripts/lib/test_all_diagnostics.py" "$RUN_DIR" "$@" ||
    echo "warning: diagnostic reruns incomplete for $1" >&2
}

# go_json_tests <source> <go test args...> — raw JSON kept in the run directory, then parsed.
go_json_tests() {
  local source="$1" rc=0 parse_rc=0
  shift
  go_env
  (cd "$ROOT/mesh" && go test -count=1 -json "$@") >"$RUN_DIR/$source.json" || rc=$?
  "${TA_REPORT[@]}" go "$RUN_DIR/$source.json" "$RUN_DIR/results/$source.tsv" "$source" || parse_rc=$?
  (cd "$ROOT/mesh" && diagnose_cases "$source" go test -count=1 -json)
  ta_combine_rc "$rc" "$parse_rc"
}

step_go_test() {
  go_json_tests go-test ./...
}

step_go_race() {
  go_json_tests go-race -race "${GO_RACE_PACKAGES[@]}"
}

# swift_package_tests <source> <package dir> <scratch dir> [extra swift test args...]
swift_package_tests() {
  local source="$1" package="$2" scratch="$3" rc=0 parse_rc=0
  shift 3
  mkdir -p "$ROOT/.build/spm-module-cache"
  # Xcode 27 ships the Metal toolchain as a separately installed component; xcodebuild finds it,
  # standalone SwiftPM does not. Point SwiftPM at it so .metal resources compile at build time.
  if [[ -z "${EXTERNAL_TOOLCHAINS_DIR:-}" ]]; then
    local metal_tc
    metal_tc="$(xcodebuild -showComponent MetalToolchain 2>/dev/null | awk -F': ' '/^Toolchain Search Path:/{print $2}')"
    if [[ -n "$metal_tc" ]]; then export EXTERNAL_TOOLCHAINS_DIR="$metal_tc"; fi
  fi
  export CLANG_MODULE_CACHE_PATH="$ROOT/.build/spm-module-cache"
  export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/spm-module-cache"
  local runner=(swift test --disable-sandbox "$@" --package-path "$package" --scratch-path "$scratch")
  "${runner[@]}" 2>&1 \
    | tee "$RUN_DIR/$source.out" || rc=$?
  "${TA_REPORT[@]}" swift "$RUN_DIR/$source.out" "$RUN_DIR/results/$source.tsv" "$source" || parse_rc=$?
  diagnose_cases "$source" "${runner[@]}" --skip-build
  ta_combine_rc "$rc" "$parse_rc"
}

step_swift_sshmonkit() {
  local root
  root="$(mktemp -d /tmp/airtty-kit.XXXXXX)"
  TMPDIR="$root" AIRTTY_DATA_ROOT="$root" swift_package_tests swift-sshmonkit "$ROOT/Packages/SSHMonKit" "$ROOT/.build/spm-sshmonkit"
}

step_swift_swiftterm() {
  swift_package_tests swift-swiftterm "$ROOT/Packages/SwiftTerm" "$ROOT/.build/spm-swiftterm"
}

step_netd_fixture() {
  bash "$ROOT/scripts/build-netd-fixture.sh" "$FIXTURE_BUILT_DIR"
}

# MAS track: the in-process runtime test runs AirTTYMASRemoteProbe against the loopback SSH fixture
# built with netd. The probe is opt-in inside the test, so the gate starts the fixture, passes its
# readiness file and requires the probe's completion line; a run without it fails the step.
MAS_PROBE_MARKER="received airtty-mas-remote. Exec exit 0"
MAS_FIXTURE_PID=""

start_mas_ssh_fixture() {
  local dir="$RUN_DIR/mas-ssh-fixture" ready deadline
  ready="$dir/ready.json"
  mkdir -p "$dir"
  "$TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR/connection-ssh" "$ready" >"$dir/fixture.log" 2>&1 &
  MAS_FIXTURE_PID=$!
  deadline=$(($(date +%s) + 30))
  until [[ -s "$ready" ]]; do
    if ! kill -0 "$MAS_FIXTURE_PID" 2>/dev/null || (($(date +%s) > deadline)); then
      echo "error: MAS loopback SSH fixture did not become ready (log: $dir/fixture.log)" >&2
      return 1
    fi
    sleep 0.2
  done
  export TEST_RUNNER_AIRTTY_MAS_SSH_FIXTURE="$ready"
  export TEST_RUNNER_AIRTTY_MAS_SSH_FIXTURE_PASSWORD="loopback-fixture-password"
  echo "MAS loopback SSH fixture ready: $ready"
}

stop_mas_ssh_fixture() {
  [[ -n "$MAS_FIXTURE_PID" ]] || return 0
  kill "$MAS_FIXTURE_PID" 2>/dev/null || true
  wait "$MAS_FIXTURE_PID" 2>/dev/null || true
  MAS_FIXTURE_PID=""
}

step_macos_app() {
  local bundle="$RUN_DIR/macos-app.xcresult" rc=0 parse_rc=0 probe_rc=0
  local xcode_log="$RUN_DIR/macos-app.xcodebuild.log"
  echo "netd fixture passed to the App tests: $TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR"
  if [[ "$SSHMON_TRACK" == "mas" ]]; then
    start_mas_ssh_fixture || { stop_mas_ssh_fixture; return 1; }
  fi
  python3 scripts/sync-signing-config.py
  export CLANG_MODULE_CACHE_PATH="$ROOT/.build/xcode-module-cache"
  export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/xcode-module-cache"
  export CFFIXED_USER_HOME="$ROOT/.build/xcode-user"
  export SSHMON_SKIP_PREACTION_SYNC=1
  # The App test host's only data root (AirTTYDataPaths); without it the host stops.
  # Under /tmp so <root>/run/c.sock fits sockaddr_un from any checkout path.
  export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"
  # Keep even framework-managed preferences out of the production app domain.
  export TEST_RUNNER_CFFIXED_USER_HOME="$TEST_RUNNER_AIRTTY_DATA_ROOT"
  export TEST_RUNNER_TMPDIR="$TEST_RUNNER_AIRTTY_DATA_ROOT"
  echo "App test data root: $TEST_RUNNER_AIRTTY_DATA_ROOT"
  mkdir -p "$CLANG_MODULE_CACHE_PATH" "$CFFIXED_USER_HOME"
  local runner=(xcodebuild -project SSHMon.xcodeproj -scheme SSHMon \
    -configuration "$XCODE_CONFIGURATION" \
    -destination 'platform=macOS' \
    -derivedDataPath "$ROOT/.build/XcodeDerivedData" \
    -clonedSourcePackagesDirPath "$ROOT/.build/XcodeSourcePackages" \
    -packageCachePath "$ROOT/.build/xcode-package-cache" \
    -disableAutomaticPackageResolution \
    -IDEPackageSupportDisableManifestSandbox=YES \
    AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host \
    CODE_SIGNING_ALLOWED=NO \
    ONLY_ACTIVE_ARCH=YES \
    "SSHMON_MAS_BUILD=$SSHMON_MAS_BUILD" \
    "SSHMON_SKIP_PREACTION_SYNC=1" \
    "CLANG_MODULE_CACHE_PATH=$CLANG_MODULE_CACHE_PATH" \
  )
  "${runner[@]}" -resultBundlePath "$bundle" test 2>&1 | tee "$xcode_log" || rc=$?
  "${TA_REPORT[@]}" xcresult "$bundle" "$RUN_DIR/results/macos-app.tsv" macos-app || parse_rc=$?
  diagnose_cases macos-app "${runner[@]}"
  stop_mas_ssh_fixture
  if [[ "$SSHMON_TRACK" == "mas" ]] && ! grep -qF "$MAS_PROBE_MARKER" "$xcode_log"; then
    echo "error: AirTTYMASRemoteProbe did not complete against the loopback SSH fixture (missing: $MAS_PROBE_MARKER)" >&2
    probe_rc=1
  fi
  ta_combine_rc "$rc" "$parse_rc" || return $?
  return "$probe_rc"
}

step_ios_build() {
  if [[ -z "${IOS_DESTINATION:-}" ]]; then
    local sim_udid="${IOS_SIMULATOR_IPHONE_UDID:-BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2}"
    if xcrun simctl list devices available 2>/dev/null | grep -q "$sim_udid"; then
      IOS_DESTINATION="id=$sim_udid" bash scripts/build-ios.sh
      return $?
    fi
  fi
  bash scripts/build-ios.sh
}

step_ios_tests() {
  local app_path="$ROOT/.build/IOSDerivedData/Build/Products/${CONFIGURATION:-Debug}-iphonesimulator/SSHMonIOS.app"
  local rc=0
  python3 -B "$ROOT/scripts/lib/test_all_ios_suite.py" "$app_path" "$RUN_DIR" || rc=$?
  diagnose_cases ios-tests "$app_path"
  return "$rc"
}

step_required_tests() {
  "${TA_REPORT[@]}" required "$SSHMON_TRACK" "$RUN_DIR" "$(ta_finished_steps)"
}

ta_plan_step apple-standards step_apple_standards
ta_plan_step data-isolation step_data_isolation
ta_plan_step unwired-hooks step_unwired_hooks
ta_plan_step go-file-size step_go_file_size
ta_plan_step go-vet step_go_vet
ta_plan_step go-test step_go_test
ta_plan_step go-race step_go_race
ta_plan_step swift-sshmonkit step_swift_sshmonkit
ta_plan_step swift-swiftterm step_swift_swiftterm
ta_plan_step netd-fixture step_netd_fixture
ta_plan_step macos-app step_macos_app
ta_plan_step ios-build step_ios_build
ta_plan_step ios-tests step_ios_tests
ta_plan_step required-tests step_required_tests

# Resolve the selection before anything is recorded so that a bad --only fails fast.
if [[ -z "$only" ]]; then
  for step in "${TA_NAMES[@]}"; do ta_select "$step"; done
else
  for item in $(printf '%s' "$only" | tr ',' ' '); do
    case "$item" in
      standards) ta_select apple-standards; ta_select data-isolation; ta_select unwired-hooks; ta_select go-file-size ;;
      go) ta_select go-vet; ta_select go-test; ta_select go-race ;;
      swift) ta_select swift-sshmonkit; ta_select swift-swiftterm ;;
      app) ta_select netd-fixture; ta_select macos-app ;;
      ios) ta_select ios-build; ta_select ios-tests ;;
      *) ta_select "$item" ;;
    esac
  done
  if ta_is_selected macos-app; then ta_select netd-fixture; fi
  if ta_is_selected ios-tests; then ta_select ios-build; fi
  if ta_is_selected go-test || ta_is_selected macos-app || ta_is_selected swift-sshmonkit; then ta_select required-tests; fi
fi
selected_count=0
for flag in "${TA_SELECTED[@]}"; do selected_count=$((selected_count + flag)); done

ta_init_run
python3 -B "$ROOT/scripts/lib/test_all_retention.py" "${RUN_DIR%/*}"
FIXTURE_BUILT_DIR="$RUN_DIR/netd-fixture"
fixture_env=""
fixture_used="$FIXTURE_BUILT_DIR"
if [[ -n "${TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR:-}" ]]; then
  fixture_env="TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR"
  fixture_used="$TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR"
elif [[ -n "${AIRTTY_NETD_KILL_FIXTURE_DIR:-}" ]]; then
  fixture_env="AIRTTY_NETD_KILL_FIXTURE_DIR"
  fixture_used="$AIRTTY_NETD_KILL_FIXTURE_DIR"
fi
unset AIRTTY_NETD_KILL_FIXTURE_DIR
export TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR="$fixture_used"

ta_meta command "$command_line"
ta_meta track "$SSHMON_TRACK"
ta_meta track_label "$SSHMON_TRACK_LABEL"
if [[ "$selected_count" -eq "${#TA_NAMES[@]}" ]]; then
  ta_meta selection full
else
  ta_meta selection partial
  ta_meta only "$only"
fi
ta_meta build_config "macOS: $XCODE_CONFIGURATION, SSHMON_MAS_BUILD=$SSHMON_MAS_BUILD, CODE_SIGNING_ALLOWED=NO, ONLY_ACTIVE_ARCH=YES, destination platform=macOS; iOS: ${CONFIGURATION:-Debug}, ${IOS_DESTINATION:-generic/platform=iOS Simulator}; Go: GOFLAGS=-mod=readonly, race packages ${GO_RACE_PACKAGES[*]}"
ta_meta toolchain "$(go version); $(xcodebuild -version | tr '\n' ' '); $(swift --version 2>&1 | head -n 1)"
ta_meta fixture_built_dir "$FIXTURE_BUILT_DIR"
if ! ta_is_selected macos-app; then
  ta_meta fixture_source unused
  ta_meta fixture_used_dir "(App 测试未运行)"
elif [[ -n "$fixture_env" ]]; then
  ta_meta fixture_source external
  ta_meta fixture_env "$fixture_env"
  ta_meta fixture_used_dir "$fixture_used"
  echo "warning: $fixture_env supplies an external netd fixture; this run is NOT-ACCEPTANCE." >&2
else
  ta_meta fixture_source built
  ta_meta fixture_used_dir "$fixture_used"
fi
"${TA_REPORT[@]}" snapshot "$ROOT" >"$RUN_DIR/source-start.txt"

# Window render-cadence tests need an unlocked console session: a locked screen occludes every
# window, so they would time out deterministically. Refuse up front instead of spending a run.
if ta_is_selected macos-app && ioreg -n Root -d1 -a 2>/dev/null | plutil -extract IOConsoleUsers.0.CGSSessionScreenIsLocked raw - 2>/dev/null | grep -qx true; then
  echo "error: the screen is locked; macOS App window tests cannot render. Unlock the Mac and rerun." >&2
  exit 2
fi

ta_run_plan

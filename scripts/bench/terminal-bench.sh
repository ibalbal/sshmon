#!/usr/bin/env bash
# ==============================================================================
# AirTTY Terminal Performance Baseline Script (Phase 0 / P0-02, for Phase 2 diff)
# ==============================================================================
#
# Measures three reproducible metrics inside the real hosted `SSH Mon.app`
# process (via opt-in `TerminalPerformanceBaselineBench` XCTest target), across
# BOTH netd-hosted local PTY (`LocalPTYSession` + `MacTerminalSurfaceView`) and
# SSH (`SSHTerminalSession` + the same surface and window render thread):
#
#   (a) 50 MiB text `cat` throughput & dropped frames:
#       - Generates a deterministic 50 MiB (52,428,800 bytes) ASCII log file
#         (655,360 lines x 80 bytes).
#       - Runs `cat <file> && printf '\n<sentinel>\n'` inside an on-screen
#         1120x680 Metal-enabled `SSHShellView` window.
#       - Records wall-clock duration, throughput (MiB/s), main-thread
#         `CADisplayLink` stalls (interval > 1.5 * targetPeriod), and frames the
#         window render thread actually presented (`presentedFrames`).
#
#   (b) 100,000-line scrollback continuous 10s scroll FPS:
#       - Sets `changeScrollback(100_000)` and fills 100,000 numbered lines via
#         `awk` through the active session.
#       - Drives `SSHShellView.smoothScroll(pixelDeltaY:began:ended:)` on every
#         `CADisplayLink` VSync tick for 10s (bouncing between top & bottom at
#         +/-140pt/tick).
#       - Records main-thread scroll-step FPS and the render thread's presented
#         FPS (average and worst 1s). On a 60 Hz panel the bench still requests
#         a 120 Hz cadence and reports the rate the display link delivers.
#
#   (c) 5 concurrent streaming sessions — App RSS memory & CPU:
#       - Opens 5 live side-by-side panes in a 1400x760 window; each runs a
#         sustained `python3` stdout producer (default 2,000 lines/s per session
#         = ~800 KB/s aggregate across 5 panes) for 10s after a 1s warmup.
#       - Samples `mach_task_basic_info.resident_size` (RSS),
#         `task_vm_info.phys_footprint`, and `getrusage(RUSAGE_SELF)` CPU%
#         every 250ms.
#
# SSH target modes (zero system network/sshd mutation):
#   - Default (no `--ssh-host`): spawns an ephemeral, unprivileged OpenSSH
#     `/usr/sbin/sshd` bound strictly to `127.0.0.1:<free_port>` with temporary
#     Ed25519 host/client keys under `/tmp`, pre-trusts only that ephemeral key
#     for the test run (restoring known_hosts on exit), and kills sshd in `trap`.
#   - External host (`--ssh-host <host> --ssh-user <user> [--ssh-port 22]
#     [--ssh-key <path>] [--ssh-remote-payload <path>]`): uploads or reuses the
#     50 MiB file on the remote host and benchmarks over the real network link.
#
# Usage:
#   ./scripts/bench/terminal-bench.sh [options]
#
# Options:
#   --mode local|ssh|all          Which session modes to run (default: all)
#   --ssh-engine native|openssh   SSHTerminalSession engine (default: native)
#   --ssh-host <host>             External SSH host (default: ephemeral 127.0.0.1 sshd)
#   --ssh-port <port>             External SSH port (default: 22)
#   --ssh-user <user>             External SSH username (default: current user)
#   --ssh-key <path>              SSH private key path for external host
#   --ssh-remote-payload <path>   Remote 50 MiB file path (default: auto-create in /tmp)
#   --payload-mb <int>            Payload size in MiB (default: 50)
#   --scroll-lines <int>          Scrollback line count (default: 100000)
#   --scroll-seconds <num>        Continuous scroll duration in s (default: 10)
#   --sessions <int>              Concurrent session count (default: 5)
#   --concurrent-seconds <num>    Concurrent sample duration in s (default: 10)
#   --lines-per-sec <int>         Lines/sec per concurrent session (default: 2000)
#   --skip-build                  Use existing DerivedData test bundle (`test-without-building`)
#   --out <path>                  Markdown output file
#                                 (default: docs/refactor/phase-2-evidence/p2-08/bench/terminal-bench.md)
#   -h, --help                    Show this help text

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

MODE="all"
SSH_ENGINE="native"
SSH_HOST=""
SSH_PORT="22"
SSH_USER="$(id -un)"
SSH_KEY=""
SSH_REMOTE_PAYLOAD=""
PAYLOAD_MB="50"
SCROLL_LINES="100000"
SCROLL_SECONDS="10"
CONCURRENT_SESSIONS="5"
CONCURRENT_SECONDS="10"
LINES_PER_SEC="2000"
SKIP_BUILD=0
OUT_MD="$ROOT/docs/refactor/phase-2-evidence/p2-08/bench/terminal-bench.md"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --ssh-engine) SSH_ENGINE="$2"; shift 2 ;;
    --ssh-host) SSH_HOST="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --ssh-remote-payload) SSH_REMOTE_PAYLOAD="$2"; shift 2 ;;
    --payload-mb) PAYLOAD_MB="$2"; shift 2 ;;
    --scroll-lines) SCROLL_LINES="$2"; shift 2 ;;
    --scroll-seconds) SCROLL_SECONDS="$2"; shift 2 ;;
    --sessions) CONCURRENT_SESSIONS="$2"; shift 2 ;;
    --concurrent-seconds) CONCURRENT_SECONDS="$2"; shift 2 ;;
    --lines-per-sec) LINES_PER_SEC="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --out) OUT_MD="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 1
      ;;
  esac
done

TMP_DIR="$(mktemp -d /tmp/airtty-term-bench.XXXXXX)"
DATA_ROOT=""
SSHD_PID=""
cleanup() {
  if [[ -n "$SSHD_PID" ]] && kill -0 "$SSHD_PID" 2>/dev/null; then
    kill "$SSHD_PID" 2>/dev/null || true
    wait "$SSHD_PID" 2>/dev/null || true
  fi
  if [[ "$DATA_ROOT" == /tmp/airtty-app.* || "$DATA_ROOT" == /private/tmp/airtty-app.* ]]; then
    rm -rf "$DATA_ROOT"
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PAYLOAD_FILE="$TMP_DIR/payload-${PAYLOAD_MB}mib.txt"
JSON_OUT="$TMP_DIR/results.json"
LOG_OUT="$TMP_DIR/xcodebuild.log"

echo "==> Generating deterministic ${PAYLOAD_MB} MiB ASCII log payload at ${PAYLOAD_FILE}..."
python3 -B - "$PAYLOAD_FILE" "$PAYLOAD_MB" <<'PYEOF'
import pathlib, sys
out = pathlib.Path(sys.argv[1])
target_bytes = int(sys.argv[2]) * 1024 * 1024
# Exactly 80 bytes per line (including '\n') for reproducible parsing/wrapping.
chunk_lines = [
    f"2026-12-08T14:00:00Z INFO airtty-bench row={i:06d} msg=0123456789abcdef012345678\n".encode("ascii")
    for i in range(4096)
]
assert all(len(line) == 80 for line in chunk_lines), f"unexpected len {len(chunk_lines[0])}"
chunk = b"".join(chunk_lines)
written = 0
with out.open("wb") as fh:
    while written + len(chunk) <= target_bytes:
        fh.write(chunk)
        written += len(chunk)
    rem = target_bytes - written
    if rem > 0:
        fh.write(chunk[:rem])
print(f"    Generated {out.stat().st_size} bytes ({out.stat().st_size / (1024*1024):.2f} MiB)")
PYEOF

SSH_TARGET_DESC="N/A (local-only run)"
SSH_HOSTKEY_PUB=""
SSH_PAYLOAD_ARG="$PAYLOAD_FILE"

if [[ "$MODE" == "all" || "$MODE" == "ssh" ]]; then
  if [[ -z "$SSH_HOST" ]]; then
    SSH_HOST="127.0.0.1"
    SSH_PORT="$(python3 -B -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
    echo "==> Starting ephemeral unprivileged loopback sshd on 127.0.0.1:${SSH_PORT}..."
    ssh-keygen -q -t ed25519 -N "" -f "$TMP_DIR/sshd_host_ed25519"
    ssh-keygen -q -t ed25519 -N "" -f "$TMP_DIR/client_ed25519"
    cp "$TMP_DIR/client_ed25519.pub" "$TMP_DIR/authorized_keys"
    chmod 600 "$TMP_DIR/authorized_keys" "$TMP_DIR/client_ed25519" "$TMP_DIR/sshd_host_ed25519"
    cat > "$TMP_DIR/sshd_config" <<EOF
ListenAddress 127.0.0.1
Port ${SSH_PORT}
HostKey ${TMP_DIR}/sshd_host_ed25519
AuthorizedKeysFile ${TMP_DIR}/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
PrintMotd no
PrintLastLog no
PidFile ${TMP_DIR}/sshd.pid
Subsystem sftp /usr/libexec/sftp-server
EOF
    /usr/sbin/sshd -D -e -f "$TMP_DIR/sshd_config" >"$TMP_DIR/sshd.log" 2>&1 &
    SSHD_PID="$!"
    SSH_KEY="$TMP_DIR/client_ed25519"
    SSH_HOSTKEY_PUB="$TMP_DIR/sshd_host_ed25519.pub"
    SSH_TARGET_DESC="ephemeral loopback OpenSSH sshd (127.0.0.1:${SSH_PORT}, engine=${SSH_ENGINE}; zero network latency)"

    # Wait for listener readiness & verify pubkey auth works.
    for _ in $(seq 1 40); do
      if nc -z -w 1 127.0.0.1 "$SSH_PORT" 2>/dev/null; then
        break
      fi
      sleep 0.1
    done
    if ! nc -z -w 1 127.0.0.1 "$SSH_PORT" 2>/dev/null; then
      echo "error: ephemeral sshd failed to listen on 127.0.0.1:${SSH_PORT}" >&2
      cat "$TMP_DIR/sshd.log" >&2 || true
      exit 1
    fi
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes \
      -i "$SSH_KEY" -p "$SSH_PORT" "${SSH_USER}@127.0.0.1" "echo __SSHD_OK__" >/dev/null
    echo "    Ephemeral loopback sshd verified (pid=${SSHD_PID})."
  else
    SSH_TARGET_DESC="external SSH host (${SSH_USER}@${SSH_HOST}:${SSH_PORT}, engine=${SSH_ENGINE})"
    if [[ -n "$SSH_REMOTE_PAYLOAD" ]]; then
      SSH_PAYLOAD_ARG="$SSH_REMOTE_PAYLOAD"
    else
      SSH_PAYLOAD_ARG="/tmp/airtty-bench-payload-${PAYLOAD_MB}mib.txt"
      echo "==> Generating ${PAYLOAD_MB} MiB payload on remote host ${SSH_HOST}:${SSH_PAYLOAD_ARG}..."
      ssh_opts=(-p "$SSH_PORT" -o BatchMode=yes)
      [[ -n "$SSH_KEY" ]] && ssh_opts+=(-i "$SSH_KEY")
      ssh "${ssh_opts[@]}" "${SSH_USER}@${SSH_HOST}" \
        "python3 -c 'import pathlib; p=pathlib.Path(\"${SSH_PAYLOAD_ARG}\"); b=b\"\".join(f\"2026-12-08T14:00:00Z INFO airtty-bench row={i:06d} msg=0123456789abcdef012345678\\n\".encode() for i in range(4096)); t=${PAYLOAD_MB}*1024*1024; f=p.open(\"wb\"); w=0\nwhile w+len(b)<=t: f.write(b); w+=len(b)\nf.write(b[:t-w]); f.close()'"
    fi
  fi
fi

export CLANG_MODULE_CACHE_PATH="$ROOT/.build/xcode-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/xcode-module-cache"
export CFFIXED_USER_HOME="$ROOT/.build/xcode-user"
export SSHMON_SKIP_PREACTION_SYNC=1
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$CFFIXED_USER_HOME"

# Same fixture and isolated data root as scripts/test-all.sh step_macos_app.
# xcodebuild forwards TEST_RUNNER_* into the test host with the prefix removed.
FIXTURE_DIR="$TMP_DIR/netd-fixture"
echo "==> Building netd fixture from source into ${FIXTURE_DIR}..."
bash "$ROOT/scripts/build-netd-fixture.sh" "$FIXTURE_DIR"
unset AIRTTY_NETD_KILL_FIXTURE_DIR
export TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR="$FIXTURE_DIR"
DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"
export TEST_RUNNER_AIRTTY_DATA_ROOT="$DATA_ROOT"
export TEST_RUNNER_CFFIXED_USER_HOME="$DATA_ROOT"
export TEST_RUNNER_TMPDIR="$DATA_ROOT"
echo "App test data root: $DATA_ROOT"
echo "netd fixture: $TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR"

if ioreg -n Root -d1 -a 2>/dev/null | plutil -extract IOConsoleUsers.0.CGSSessionScreenIsLocked raw - 2>/dev/null | grep -qx true; then
  echo "error: the screen is locked; the bench window cannot present frames. Unlock the Mac and rerun." >&2
  exit 2
fi

XCODE_ACTION="test"
if (( SKIP_BUILD == 1 )); then
  XCODE_ACTION="test-without-building"
else
  python3 scripts/sync-signing-config.py
fi

echo "==> Running TerminalPerformanceBaselineBench (${XCODE_ACTION}, mode=${MODE})..."
TEST_RUNNER_AIRTTY_RUN_TERMINAL_BENCH=1 \
TEST_RUNNER_AIRTTY_BENCH_MODE="$MODE" \
TEST_RUNNER_AIRTTY_BENCH_OUTPUT_JSON="$JSON_OUT" \
TEST_RUNNER_AIRTTY_BENCH_PAYLOAD_50MB="$PAYLOAD_FILE" \
TEST_RUNNER_AIRTTY_BENCH_SSH_PAYLOAD_50MB="$SSH_PAYLOAD_ARG" \
TEST_RUNNER_AIRTTY_BENCH_SSH_HOST="$SSH_HOST" \
TEST_RUNNER_AIRTTY_BENCH_SSH_PORT="$SSH_PORT" \
TEST_RUNNER_AIRTTY_BENCH_SSH_USER="$SSH_USER" \
TEST_RUNNER_AIRTTY_BENCH_SSH_KEY="$SSH_KEY" \
TEST_RUNNER_AIRTTY_BENCH_SSH_HOSTKEY_PUB="$SSH_HOSTKEY_PUB" \
TEST_RUNNER_AIRTTY_BENCH_SSH_ENGINE="$SSH_ENGINE" \
TEST_RUNNER_AIRTTY_BENCH_SCROLL_LINES="$SCROLL_LINES" \
TEST_RUNNER_AIRTTY_BENCH_SCROLL_SECONDS="$SCROLL_SECONDS" \
TEST_RUNNER_AIRTTY_BENCH_CONCURRENT_SESSIONS="$CONCURRENT_SESSIONS" \
TEST_RUNNER_AIRTTY_BENCH_CONCURRENT_SECONDS="$CONCURRENT_SECONDS" \
TEST_RUNNER_AIRTTY_BENCH_STREAM_LINES_PER_SEC="$LINES_PER_SEC" \
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$ROOT/.build/XcodeDerivedData" \
  -clonedSourcePackagesDirPath "$ROOT/.build/XcodeSourcePackages" \
  -packageCachePath "$ROOT/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution \
  -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO \
  ONLY_ACTIVE_ARCH=YES \
  SSHMON_MAS_BUILD=NO \
  SSHMON_SKIP_PREACTION_SYNC=1 \
  "CLANG_MODULE_CACHE_PATH=$CLANG_MODULE_CACHE_PATH" \
  -only-testing:SSHMonAppTests/TerminalPerformanceBaselineBench/testRunTerminalPerformanceBaselineWhenRequested \
  "$XCODE_ACTION" >"$LOG_OUT" 2>&1 || {
    echo "FAIL: xcodebuild benchmark run failed." >&2
    mkdir -p "$(dirname "$OUT_MD")"
    if [[ -n "$DATA_ROOT" && -f "$DATA_ROOT/mesh/netd.log" ]]; then
      cp "$DATA_ROOT/mesh/netd.log" "$(dirname "$OUT_MD")/netd-failure.log" || true
    fi
    grep '\[AIRTTY-BENCH\]' "$LOG_OUT" >&2 || true
    echo "Tail of log:" >&2
    tail -n 40 "$LOG_OUT" >&2
    exit 1
  }

grep '\[AIRTTY-BENCH\]' "$LOG_OUT" || true

if [[ ! -f "$JSON_OUT" ]]; then
  echo "error: expected JSON output missing at $JSON_OUT" >&2
  tail -n 60 "$LOG_OUT" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT_MD")"
cp "$JSON_OUT" "${OUT_MD%.md}.json"

HW_MODEL="$(sysctl -n hw.model 2>/dev/null || echo unknown)"
CPU_BRAND="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
CPU_CORES="$(sysctl -n hw.ncpu 2>/dev/null || echo unknown)"
MEM_GB="$(python3 -B -c "import subprocess; print(int(subprocess.check_output(['sysctl','-n','hw.memsize']).strip()) // (1024**3))")"
OS_VER="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
OS_BUILD="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"
GIT_SHA="n/a"
DISPLAY_INFO="$(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Display Type|Resolution|UI Looks like|Main Display|Chipset Model/{gsub(/^ +/,"",$1); printf "%s=%s; ",$1,$2}' || echo unavailable)"

python3 -B - "$JSON_OUT" "$OUT_MD" "$HW_MODEL" "$CPU_BRAND" "$CPU_CORES" "$MEM_GB" "$OS_VER" "$OS_BUILD" "$GIT_SHA" "$SSH_TARGET_DESC" "$DISPLAY_INFO" <<'PYEOF'
import json, pathlib, sys

json_path, md_path, hw_model, cpu_brand, cpu_cores, mem_gb, os_ver, os_build, git_sha, ssh_desc, display_info = sys.argv[1:]
data = json.loads(pathlib.Path(json_path).read_text(encoding="utf-8"))
modes = data.get("modes", {})

lines = [
    "# Terminal Performance Run (Phase 2 · P2-08a)",
    "",
    "> 与 `docs/refactor/phase-0-evidence/terminal-baseline.md` 同设备、同 Debug 构建、同数据集。",
    "> 原始 JSON 数据同目录保存于 `" + pathlib.Path(md_path).with_suffix(".json").name + "`。",
    "",
    "## 1. 测试环境",
    "",
    "| 项目 | 值 |",
    "| --- | --- |",
    f"| 采集时间 (UTC) | `{data['timestampISO8601']}` |",
    f"| 提交 | `{git_sha}` |",
    f"| 构建配置 | `Debug`（Hosted `SSH Mon.app` via `xcodebuild`, `SSHMON_MAS_BUILD=NO`） |",
    f"| 机型 | `{hw_model}` |",
    f"| CPU | `{cpu_brand}`（{cpu_cores} 核） |",
    f"| 内存 | `{mem_gb} GiB` |",
    f"| 操作系统 | `macOS {os_ver} ({os_build})` |",
    f"| 显示器 / 帧节拍模式 | `{data.get('displayMode', 'N/A')}`（scale `{data['screenBackingScale']:.1f}x`）；{display_info.strip() or 'N/A'} |",
    f"| Metal 硬件支持 | `{data['metalHardwareSupported']}` |",
    f"| SSH 测试目标 | {ssh_desc} |",
    "",
    "## 2. 测量方法与复现命令",
    "",
    "- **复现命令**：",
    "  ```sh",
    "  ./scripts/bench/terminal-bench.sh",
    "  # 指定外部真实远端 SSH 主机：",
    "  # ./scripts/bench/terminal-bench.sh --ssh-host <host> --ssh-user <user> --ssh-key ~/.ssh/id_ed25519",
    "  ```",
    "- **宿主**：`TerminalPerformanceBaselineBench` 在真实 `SSH Mon.app` 内打开可见窗口。本机是 netd 托管的 `LocalPTYSession`，SSH 是 `SSHTerminalSession`。两者都用 `MacTerminalSurfaceView` 和窗口上的 `MacWindowRenderHost` 渲染线程。",
    "- **帧率**：主线程 `CADisplayLink` 只衡量主线程阻塞。滚动帧率取渲染线程 `presentedFrames`（`MTLDrawable.presentedTime`）。无 ProMotion 时策略请求 120 Hz，并记下屏幕实际刷新率。",
    f"- **三组负载**：",
    f"  - **(a) 50 MiB `cat`**：确定性 `{data['payloadBytes']:,}` 字节（`{data['payloadBytes']/(1024*1024):.2f} MiB`，80 B/行）ASCII 日志文件，发送 `cat <file> && printf '\\n<sentinel>\\n'` 至终端末行命中哨兵。",
    f"  - **(b) 100,000 行 scrollback 滚动**：设置 `changeScrollback({data['scrollLinesTarget']:,})` 并经会话 `awk` 灌满 `{data['scrollLinesTarget']:,}` 行，随后在每个 `CADisplayLink` tick 调用 `SSHShellView.smoothScroll(pixelDeltaY: ±140pt)` 往返持续滚动 `{data['scrollSecondsTarget']:.0f}` 秒；分别输出平均 FPS、最差 1 秒窗口 FPS 与最差瞬时 FPS（`1 / maxDt`）。",
    f"  - **(c) {data['concurrentSessionsTarget']} 会话并行持续输出**：5 个并排可见终端窗格同时以 `python3` 每 50ms 批量输出（每会话 `{data['streamLinesPerSecPerSession']:,}` 行/秒，约 `160 KiB/s`，5 会话合计约 `800 KiB/s`），预热 1s 后每 250ms 采样一次 `mach_task_basic_info.resident_size`（RSS）、`task_vm_info.phys_footprint` 与 `getrusage(RUSAGE_SELF)` 进程 CPU%，持续 `{data['concurrentSecondsTarget']:.0f}` 秒。",
    "",
    "## 3. 汇总结果",
    "",
    "### (a) `cat` 50 MiB 文本文件耗时与掉帧",
    "",
    "| 会话模式 | 渲染器 | 网格 (col×row) | 耗时 (s) | 吞吐 (MiB/s) | 目标 Hz | VSync 回调数 | VSync 掉帧数 | 掉帧率 (%) | P95 帧间隔 (ms) | 最大主线程阻塞 (ms) | 上屏帧数 |",
    "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
]

for key in ("local", "ssh"):
    if key not in modes:
        continue
    m = modes[key]
    c = m["cat50MB"]
    ren = "Metal" if m["usingMetalRenderer"] else "CoreText/CA"
    lines.append(
        f"| `{m['modeLabel']}` | {ren} | {m['terminalCols']}×{m['terminalRows']} | "
        f"{c['elapsedSeconds']:.3f} | {c['throughputMiBPerSec']:.2f} | {c['targetFPS']} | "
        f"{c['vsyncTicksDelivered']} | {c['vsyncDroppedFrames']} | {c['vsyncDropRatePercent']:.1f}% | "
        f"{c['p95FrameIntervalMs']:.2f} | {c['maxFrameIntervalMs']:.2f} | {c['metalFramesDrawn']} |"
    )

lines += [
    "",
    "### (b) 100,000 行 scrollback 持续滚动 10 秒 FPS",
    "",
    "| 会话模式 | 灌满耗时 (s) | 实际 `yBase` | 滚动步数 | 主线程步进 FPS | 主线程最差 1s | 最差瞬时 FPS | 主线程掉帧 | P95 / P99 / Max (ms) | 上屏平均 FPS | 上屏最差 1s | 上屏帧数 |",
    "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |",
]

for key in ("local", "ssh"):
    if key not in modes:
        continue
    m = modes[key]
    s = m["scroll100k"]
    lines.append(
        f"| `{m['modeLabel']}` | {s['fillElapsedSeconds']:.2f} | {s['scrollbackLinesActual']:,} | "
        f"{s['scrollStepsApplied']} | {s['vsyncAvgFPS']:.1f} | {s['vsyncWorst1sFPS']:.1f} | "
        f"{s['vsyncWorstInstantFPS']:.1f} | {s['vsyncDroppedFrames']} | "
        f"{s['vsyncP95IntervalMs']:.2f} / {s['vsyncP99IntervalMs']:.2f} / {s['vsyncMaxIntervalMs']:.2f} | "
        f"{s['metalAvgFPS']:.1f} | {s['metalWorst1sFPS']:.1f} | {s['metalFramesDrawn']} |"
    )

lines += [
    "",
    "### (c) 5 会话并行持续输出：App 内存（RSS / Physical Footprint）与 CPU",
    "",
    "| 会话模式 | 采样点数 | 基线 RSS (MiB) | 平均 RSS (MiB) | 峰值 RSS (MiB) | RSS 增量 (MiB) | 峰值 Footprint (MiB) | 平均 CPU (%) | 峰值 CPU (%) |",
    "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
]

for key in ("local", "ssh"):
    if key not in modes:
        continue
    m = modes[key]
    p = m["concurrent5"]
    delta = p["peakRSSMiB"] - p["baselineRSSMiB"]
    lines.append(
        f"| `{m['modeLabel']}` | {p['sampleCount']} | {p['baselineRSSMiB']:.1f} | "
        f"{p['avgRSSMiB']:.1f} | {p['peakRSSMiB']:.1f} | +{delta:.1f} | "
        f"{p['peakFootprintMiB']:.1f} | {p['avgCPUPercent']:.1f}% | {p['peakCPUPercent']:.1f}% |"
    )

if data.get("notes"):
    lines += ["", "## 4. 备注", ""]
    for note in data["notes"]:
        lines.append(f"- {note}")

lines += [
    "",
    "## 说明与局限",
    "",
    "- CPU% 由 `getrusage(RUSAGE_SELF)` `(utime + stime) / wall × 100%` 计算（多核可超过 100%），仅计 `SSH Mon.app` 宿主进程（含进程内 Go `sshcore` 运行时），不含外部 shell/`python3`/`sshd` 子进程。",
    "- 本次 `Debug` 构建基线用于与阶段 2 同样 `Debug` 配置下跑同一脚本做同口径对比；若需发布态对比，可将脚本中 `-configuration Debug` 改为 `Release`。",
    "- 默认 SSH 模式使用本机临时回环 `sshd`（`127.0.0.1`），剥离公网抖动以聚焦 SSH 加解密/通道/合并器/解析/渲染开销；如需测真实广域网 SSH，传入 `--ssh-host <host> --ssh-user <user>`。",
    "",
]

pathlib.Path(md_path).write_text("\n".join(lines), encoding="utf-8")
print(f"==> Wrote Markdown baseline report to {md_path}")
PYEOF

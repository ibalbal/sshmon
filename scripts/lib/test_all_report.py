#!/usr/bin/env python3
"""Result parsing, the required-test list and summary rendering for scripts/test-all.sh.

Run with `python3 -B` so nothing is written next to this file. Subcommands (absolute paths):

  snapshot <root>                       print the source-state snapshot of the work tree
  go <test.json> <out.tsv> <source>     parse `go test -json` into test-level rows
  swift <log> <out.tsv> <source>        parse the XCTest / Swift Testing output of `swift test`
  xcresult <bundle> <out.tsv> <source>  parse an Xcode result bundle with `xcrun xcresulttool`
  required <track> <run_dir> <sources>  check the required real-process tests (sources: steps that ran)
  render <run_dir>                      write <run_dir>/summary.txt, print "<verdict> <exit code>"

Result rows (results/<source>.tsv): source, test id, status, skip category, detail.
status is passed | failed | skipped | no-tests; skip category is env | bench | other | no-tests.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
import time

# The only list of required real-process tests. A required test must appear in the parsed output
# of its step and pass; missing, undiscovered or skipped counts as a failure. SwiftPM tests do not
# depend on the track, so ConnectionNetdIntegrationTests is required on both tracks. Direct App
# cases are compiled out of the MAS build (and the reverse), so each track lists only its own.
REQUIRED = {
    "direct": (
        ("swift-sshmonkit", "SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdSFTPRoundTripAndMonitorFrameWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdControlPlaneWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYDaemonStatusTests/testRealUnixSocketRefreshesSettingsFromDaemonStatusEvent"),
    ),
    "mas": (
        ("swift-sshmonkit", "SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd"),
        ("macos-app", "SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealInProcessRuntimeSharesMeshAndLocalPTY"),
        ("macos-app", "SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealCBridgeRefreshesSettingsFromDaemonStatusEvent"),
    ),
}

# Source-state scope: everything that can take part in a build. Documentation is excluded because
# task cards and reviews are edited concurrently and never compiled.
SOURCE_PATHSPEC = (".", ":(exclude)docs", ":(exclude)*.md")
# Ignored by git but read by the Xcode build (signing / track overrides).
IGNORED_BUILD_INPUTS = ("Config/Local.xcconfig",)
SNAPSHOT_KEYS = (
    "head", "status_sha256", "staged_diff_sha256", "unstaged_diff_sha256",
    "untracked_source_sha256", "ignored_input_sha256",
)

# Skip classification. Opt-in benchmarks are recognised by name or reason; skips that name a
# missing tool, platform or environment switch are environment skips; anything else is listed as
# "other" so that unconditional skips stay visible.
BENCH_RE = re.compile(r"bench|opt-in", re.IGNORECASE)
ENV_RE = re.compile(
    r"unavailable|not available|requires|require |only|cgo|darwin|windows|unix|posix|restricted|"
    r"metal device|set [A-Z_]+|run via|build \S+ first|environment",
    re.IGNORECASE,
)

STEP_LABELS = {
    "apple-standards": "Apple 标准检查",
    "unwired-hooks": "未接线钩子检查",
    "go-file-size": "Go 文件行数检查",
    "go-vet": "go vet ./...",
    "go-test": "go test -count=1 -json ./...",
    "go-race": "go test -race（ptyhost connsvc netd conn sshcore）",
    "swift-sshmonkit": "swift test SSHMonKit",
    "swift-swiftterm": "swift test SwiftTerm",
    "netd-fixture": "从当前源码构建 netd 夹具",
    "macos-app": "macOS App 测试（xcodebuild test）",
    "ios-build": "iOS 与 Widget 构建",
    "required-tests": "必跑真实进程用例",
}
CATEGORY_LABELS = (
    ("no-tests", "无测试包"),
    ("env", "环境跳过"),
    ("bench", "默认关闭的基准"),
    ("other", "其他跳过（测试内无条件跳过，需人工确认）"),
)


class ReportError(Exception):
    pass


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def clean(text: str) -> str:
    return " ".join(text.replace("\t", " ").split())


def classify_skip(test_id: str, reason: str) -> str:
    if BENCH_RE.search(reason) or BENCH_RE.search(test_id.rsplit("/", 1)[-1]):
        return "bench"
    if ENV_RE.search(reason):
        return "env"
    return "other"


def write_rows(out_path: str, rows: list) -> None:
    tmp = out_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write("\t".join(clean(str(field)) for field in row) + "\n")
    os.replace(tmp, out_path)


def read_tsv(path: str) -> list:
    with open(path, encoding="utf-8") as handle:
        return [line.rstrip("\n").split("\t") for line in handle if line.strip()]


def print_counts(source: str, rows: list) -> None:
    counts = {"passed": 0, "failed": 0, "skipped": 0, "no-tests": 0}
    for row in rows:
        counts[row[2]] += 1
    print(f"{source}: {counts['passed']} passed, {counts['failed']} failed, {counts['skipped']} skipped"
          + (f", {counts['no-tests']} packages without tests" if counts["no-tests"] else ""))
    for row in rows:
        if row[2] == "failed":
            print(f"  FAILED {row[1]}: {clean(row[4])[:300]}")


# ---------------------------------------------------------------- snapshot

def git(root: str, *args: str) -> bytes:
    proc = subprocess.run(
        ["git", "--no-optional-locks", "-C", root, *args],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise ReportError(f"git {' '.join(args)} failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return proc.stdout


def cmd_snapshot(root: str) -> int:
    head = git(root, "rev-parse", "HEAD").decode().strip()
    status = git(root, "status", "--short", "--untracked-files=all", "--", *SOURCE_PATHSPEC)
    staged = git(root, "diff", "--cached", "--binary", "--no-color", "--no-ext-diff", "--", *SOURCE_PATHSPEC)
    unstaged = git(root, "diff", "--binary", "--no-color", "--no-ext-diff", "--", *SOURCE_PATHSPEC)
    untracked = [p for p in git(root, "ls-files", "-z", "--others", "--exclude-standard", "--",
                                *SOURCE_PATHSPEC).decode().split("\0") if p]
    untracked_digest = hashlib.sha256()
    for rel in sorted(untracked):
        untracked_digest.update(rel.encode() + b"\0" + sha256_file(os.path.join(root, rel)).encode() + b"\n")
    ignored = []
    for rel in IGNORED_BUILD_INPUTS:
        path = os.path.join(root, rel)
        ignored.append(f"{rel}:{sha256_file(path) if os.path.isfile(path) else 'absent'}")
    lines = status.decode("utf-8", "replace").splitlines()
    print(f"head={head}")
    print(f"status_sha256={sha256_bytes(status)}")
    print(f"staged_diff_sha256={sha256_bytes(staged)}")
    print(f"unstaged_diff_sha256={sha256_bytes(unstaged)}")
    print(f"untracked_source_count={len(untracked)}")
    print(f"untracked_source_sha256={untracked_digest.hexdigest()}")
    print(f"ignored_input_sha256={' '.join(ignored)}")
    print(f"status_count={len(lines)}")
    for line in lines:
        print(f"status: {line}")
    return 0


def read_snapshot(path: str) -> dict | None:
    if not os.path.isfile(path) or os.path.getsize(path) == 0:
        return None
    values: dict = {"status": []}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if line.startswith("status: "):
                values["status"].append(line[len("status: "):])
            elif "=" in line:
                key, value = line.split("=", 1)
                values[key] = value
    return values


# ---------------------------------------------------------------- go test -json

def cmd_go(json_path: str, out_path: str, source: str) -> int:
    tests: dict = {}
    packages: dict = {}
    order: list = []
    builds: dict = {}
    build_failed: list = []
    stray: list = []
    with open(json_path, encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            line = raw.strip()
            if not line:
                continue
            if not line.startswith("{"):
                stray.append(line)
                continue
            event = json.loads(line)
            action = event.get("Action")
            if action == "build-output":
                builds.setdefault(event.get("ImportPath", "?"), []).append(event.get("Output", ""))
                continue
            if action == "build-fail":
                build_failed.append(event.get("ImportPath", "?"))
                continue
            package = event.get("Package", "?")
            name = event.get("Test")
            if name:
                key = (package, name)
                if key not in tests:
                    tests[key] = {"status": None, "out": []}
                    order.append(key)
                entry = tests[key]
            else:
                entry = packages.setdefault(package, {"status": None, "out": []})
            if action == "output":
                entry["out"].append(event.get("Output", ""))
            elif action in ("pass", "fail", "skip"):
                entry["status"] = action

    rows = []
    for package, name in order:
        entry = tests[(package, name)]
        test_id = f"{package}/{name}"
        detail = [clean(o) for o in entry["out"] if clean(o) and not clean(o).startswith(("=== ", "--- "))]
        if entry["status"] == "pass":
            rows.append((source, test_id, "passed", "", ""))
        elif entry["status"] == "skip":
            reason = " | ".join(detail) or "(no reason given)"
            rows.append((source, test_id, "skipped", classify_skip(test_id, reason), reason))
        elif entry["status"] == "fail":
            rows.append((source, test_id, "failed", "", " | ".join(detail)[-600:]))
        else:
            rows.append((source, test_id, "failed", "", "no result: panic, timeout or interrupted run"))
    failing_packages = {p for (p, _), t in tests.items() if t["status"] != "pass" and t["status"] != "skip"}
    for package, entry in sorted(packages.items()):
        text = "".join(entry["out"])
        if entry["status"] == "skip" and "[no test files]" in text:
            rows.append((source, package, "no-tests", "no-tests", "[no test files]"))
        elif entry["status"] == "fail" and package not in failing_packages:
            tail = [clean(o) for o in entry["out"] if clean(o)][-5:]
            rows.append((source, package, "failed", "", "package failed: " + " | ".join(tail)))
    for import_path in build_failed:
        tail = [clean(o) for o in builds.get(import_path, []) if clean(o)][-5:]
        rows.append((source, import_path, "failed", "", "build failed: " + " | ".join(tail)))
    if stray:
        print(f"{source}: {len(stray)} non-JSON output lines (see the step log); first: {stray[0][:200]}")
    write_rows(out_path, rows)
    print_counts(source, rows)
    return 0


# ---------------------------------------------------------------- swift test

CASE_RE = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' (started|passed|failed|skipped)")
SKIP_RE = re.compile(r"^.*?:\d+: -\[(\S+) (\S+)\] : Test skipped(?: - (.*))?$")
FAIL_RE = re.compile(r"^.*?:\d+: error: -\[(\S+) (\S+)\] : (.*)$")
SWT_CASE_RE = re.compile(r"^[^\w\s]+\s+Test (.+?) (passed|failed|skipped)\b(.*)$")
SWT_RUN_RE = re.compile(r"Test run with (\d+) tests?\b.*?(passed|failed)")


def cmd_swift(log_path: str, out_path: str, source: str) -> int:
    state: dict = {}
    order: list = []
    skips: dict = {}
    failures: dict = {}
    swt_rows = []
    swt_total = None
    with open(log_path, encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            match = CASE_RE.match(line)
            if match:
                test_id = f"{match.group(1)}/{match.group(2)}"
                if test_id not in state:
                    order.append(test_id)
                state[test_id] = match.group(3)
                continue
            match = SKIP_RE.match(line)
            if match:
                skips[f"{match.group(1)}/{match.group(2)}"] = match.group(3) or ""
                continue
            match = FAIL_RE.match(line)
            if match:
                failures.setdefault(f"{match.group(1)}/{match.group(2)}", match.group(3))
                continue
            match = SWT_RUN_RE.search(line)
            if match and "Test run with" in line:
                swt_total = int(match.group(1))
                continue
            match = SWT_CASE_RE.match(line)
            if match and "recorded an issue" not in line:
                status = {"passed": "passed", "failed": "failed", "skipped": "skipped"}[match.group(2)]
                name = f"swift-testing/{match.group(1)}"
                category = classify_skip(name, match.group(3)) if status == "skipped" else ""
                swt_rows.append((source, name, status, category, match.group(3)))
    rows = []
    for test_id in order:
        result = state[test_id]
        if result == "passed":
            rows.append((source, test_id, "passed", "", ""))
        elif result == "skipped":
            reason = skips.get(test_id, "") or "(no reason given)"
            rows.append((source, test_id, "skipped", classify_skip(test_id, reason), reason))
        elif result == "failed":
            rows.append((source, test_id, "failed", "", failures.get(test_id, "")))
        else:
            rows.append((source, test_id, "failed", "", "started without a result: crash or interrupted run"))
    rows.extend(swt_rows)
    write_rows(out_path, rows)
    print_counts(source, rows)
    if swt_total is not None:
        print(f"{source}: Swift Testing reported {swt_total} tests")
    return 0


# ---------------------------------------------------------------- xcresult

def cmd_xcresult(bundle: str, out_path: str, source: str) -> int:
    if not os.path.isdir(bundle):
        raise ReportError(f"result bundle missing: {bundle}")
    proc = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise ReportError(f"xcresulttool failed ({proc.returncode}): {proc.stderr.decode('utf-8', 'replace').strip()}")
    data = json.loads(proc.stdout)
    rows = []

    def walk(node: dict, bundle_name: str) -> None:
        kind = node.get("nodeType")
        if kind in ("Unit test bundle", "UI test bundle"):
            bundle_name = node.get("name", bundle_name)
        if kind == "Test Case":
            ident = node.get("nodeIdentifier") or node.get("name", "?")
            ident = re.sub(r"\(\)$", "", ident)
            test_id = f"{bundle_name}.{ident}"
            result = node.get("result", "")
            messages = [c.get("name", "") for c in node.get("children", [])
                        if c.get("nodeType") in ("Skip Message", "Failure Message")]
            detail = " | ".join(messages)
            if result == "Passed":
                rows.append((source, test_id, "passed", "", ""))
            elif result == "Expected Failure":
                rows.append((source, test_id, "passed", "", "expected failure"))
            elif result == "Skipped":
                reason = re.sub(r"^Test skipped( - )?", "", detail) or "(no reason given)"
                rows.append((source, test_id, "skipped", classify_skip(test_id, reason), reason))
            else:
                rows.append((source, test_id, "failed", "", f"{result}: {detail}"))
            return
        for child in node.get("children", []):
            walk(child, bundle_name)

    for node in data.get("testNodes", []):
        walk(node, "?")
    write_rows(out_path, rows)
    print_counts(source, rows)
    for device in data.get("devices", []):
        print(f"{source}: destination {device.get('platform')} {device.get('osVersion')} {device.get('architecture')}")
    return 0


# ---------------------------------------------------------------- required tests

def load_results(run_dir: str) -> dict:
    results: dict = {}
    directory = os.path.join(run_dir, "results")
    if not os.path.isdir(directory):
        return results
    for name in sorted(os.listdir(directory)):
        if name.endswith(".tsv"):
            for row in read_tsv(os.path.join(directory, name)):
                row = (row + [""] * 5)[:5]
                results[(row[0], row[1])] = row
    return results


def cmd_required(track: str, run_dir: str, sources: str) -> int:
    if track not in REQUIRED:
        raise ReportError(f"unknown track {track}")
    ran = {s for s in sources.split(",") if s}
    results = load_results(run_dir)
    rows = []
    bad = 0
    for source, test_id in REQUIRED[track]:
        if source not in ran:
            rows.append(("NOT-EVALUATED", source, test_id, "步骤未执行"))
            continue
        row = results.get((source, test_id))
        if row is None:
            rows.append(("MISSING", source, test_id, "测试输出中未发现该用例"))
            bad += 1
        elif row[2] == "passed":
            rows.append(("PASS", source, test_id, ""))
        elif row[2] == "skipped":
            rows.append(("SKIPPED", source, test_id, row[4]))
            bad += 1
        else:
            rows.append(("FAILED", source, test_id, row[4]))
            bad += 1
    own = set(REQUIRED[track])
    for other, cases in REQUIRED.items():
        if other == track:
            continue
        for source, test_id in cases:
            if (source, test_id) not in own:
                rows.append(("N/A", source, test_id, f"{other} 轨道用例，本轨道编译排除，不计为通过"))
    with open(os.path.join(run_dir, "required.tsv"), "w", encoding="utf-8") as handle:
        handle.write(f"track\t{track}\n")
        for row in rows:
            handle.write("\t".join(clean(str(f)) for f in row) + "\n")
    for row in rows:
        print(f"{row[0]:<14} {row[1]:<16} {row[2]}" + (f"  — {row[3]}" if row[3] else ""))
    if bad:
        print(f"required-tests: {bad} required test(s) missing, skipped or failed")
        return 1
    return 0


# ---------------------------------------------------------------- summary

def read_meta(run_dir: str) -> dict:
    meta: dict = {}
    path = os.path.join(run_dir, "meta.txt")
    if os.path.isfile(path):
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                if "=" in line:
                    key, value = line.rstrip("\n").split("=", 1)
                    meta[key] = value
    return meta


def fmt_time(epoch: str) -> str:
    if not epoch:
        return "-"
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(int(epoch)))


def fmt_duration(seconds: int) -> str:
    minutes, secs = divmod(max(seconds, 0), 60)
    return f"{minutes}m{secs:02d}s"


def fixture_hashes(directory: str) -> list:
    out = []
    for name in ("sshmon-netd", "connection-ssh"):
        path = os.path.join(directory, name) if directory else ""
        out.append((name, sha256_file(path) if path and os.path.isfile(path) else "absent"))
    return out


def cmd_render(run_dir: str) -> int:
    meta = read_meta(run_dir)
    steps = read_tsv(os.path.join(run_dir, "steps.tsv")) if os.path.isfile(os.path.join(run_dir, "steps.tsv")) else []
    start = read_snapshot(os.path.join(run_dir, "source-start.txt"))
    end = read_snapshot(os.path.join(run_dir, "source-end.txt"))
    results = load_results(run_dir)
    out: list = []
    add = out.append

    stale_keys = []
    if start is None or end is None:
        stale_keys.append("快照缺失")
    else:
        stale_keys = [k for k in SNAPSHOT_KEYS if start.get(k) != end.get(k)]
    external = meta.get("fixture_source") == "external"
    partial = meta.get("selection") == "partial"
    interrupted = meta.get("interrupted", "")
    script_error = meta.get("script_error", "")
    failed_steps = [s[0] for s in steps if s[1] in ("FAIL", "INTERRUPTED")]
    incomplete = [s[0] for s in steps if s[1] in ("NOT-RUN", "RUNNING")]

    flags = []
    if stale_keys:
        flags.append("STALE")
    if external:
        flags.append("NOT-ACCEPTANCE")
    if partial:
        flags.append("PARTIAL")
    if interrupted:
        flags.append("INTERRUPTED")
    if failed_steps or incomplete or interrupted or script_error or stale_keys:
        verdict = "FAIL"
    elif external:
        verdict = "NOT-ACCEPTANCE"
    elif partial:
        verdict = "PARTIAL"
    else:
        verdict = "PASS"

    add("# AirTTY test-all summary")
    add(f"运行目录: {run_dir}")
    add(f"命令: {meta.get('command', '?')}")
    add(f"开始: {fmt_time(meta.get('start_epoch', ''))}    结束: {fmt_time(meta.get('end_epoch', ''))}    "
        f"总耗时: {fmt_duration(int(meta.get('end_epoch', '0') or 0) - int(meta.get('start_epoch', '0') or 0))}")
    add(f"选择: {'全量（默认）' if not partial else '分步 --only ' + meta.get('only', '')}")
    add(f"轨道: {meta.get('track', '?')} — {meta.get('track_label', '')}")
    add(f"构建配置: {meta.get('build_config', '?')}")
    add(f"工具链: {meta.get('toolchain', '?')}")
    add("")
    add(f"结论: {verdict}")
    add(f"标记: {' '.join(flags) if flags else '无'}")
    if failed_steps:
        add(f"失败步骤: {' '.join(failed_steps)}")
    if incomplete:
        add(f"未执行完的步骤: {' '.join(incomplete)}")
    if interrupted:
        stopped = [s[0] for s in steps if s[1] == "INTERRUPTED"]
        add(f"中断: 收到 {interrupted}，" + (f"已终止正在执行的步骤 {' '.join(stopped)}" if stopped else "当时没有正在执行的步骤"))
    if script_error:
        add(f"脚本错误: {script_error}")
    step_rc = int(meta.get("step_exit_code", "1") or 1)
    exit_code = step_rc if step_rc != 0 else (1 if verdict == "FAIL" else 0)
    add(f"退出码: {exit_code}" + ("（NOT-ACCEPTANCE 不改变退出码）" if external else ""))

    add("")
    add("## 源码状态（范围: 仓库全部路径，排除 docs/ 与 *.md；另记被忽略的构建输入）")
    for label, snap in (("开始", start), ("结束", end)):
        if snap is None:
            add(f"[{label}] 快照缺失")
            continue
        add(f"[{label}] HEAD {snap.get('head')}")
        add(f"[{label}] git status --short（源码范围）{snap.get('status_count')} 项，sha256 {snap.get('status_sha256')}")
        for line in snap["status"]:
            add(f"[{label}]   {line}")
        add(f"[{label}] 暂存差异 sha256 {snap.get('staged_diff_sha256')}")
        add(f"[{label}] 未暂存差异 sha256 {snap.get('unstaged_diff_sha256')}")
        add(f"[{label}] 未跟踪源码 {snap.get('untracked_source_count')} 个，内容 sha256 {snap.get('untracked_source_sha256')}")
        add(f"[{label}] 被忽略的构建输入 {snap.get('ignored_input_sha256')}")
    add("源码一致性: " + ("一致" if not stale_keys else "STALE（运行中源码变化，证据无效）: " + ", ".join(stale_keys)))

    add("")
    add("## netd 夹具")
    built_dir = meta.get("fixture_built_dir", "")
    used_dir = meta.get("fixture_used_dir", "")
    if external:
        add(f"来源: 外部指定（{meta.get('fixture_env', '')}）— NOT-ACCEPTANCE，退出码不受影响")
    else:
        add("来源: 本次运行从当前源码构建")
    add(f"构建目录: {built_dir}")
    add(f"传给测试的目录 (TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR): {used_dir}")
    built = fixture_hashes(built_dir)
    if meta.get("fixture_source") == "unused":
        add("App 测试未运行，夹具未传给任何测试。")
    else:
        used = fixture_hashes(used_dir)
        for (name, built_hash), (_, used_hash) in zip(built, used):
            same = built_hash == used_hash and built_hash != "absent"
            add(f"{name}: 本次构建 sha256 {built_hash}")
            add(f"{name}: 传给测试 sha256 {used_hash}  " + ("（与本次构建相同）" if same else "（与本次构建不同）"))
    add("SSHMonKit ConnectionNetdIntegrationTests 在测试内从当前源码自行构建 netd，不读夹具目录。")

    add("")
    add("## 步骤")
    add(f"{'步骤':<18}{'结果':<13}{'退出码':<7}{'开始':<21}{'耗时':<9}说明")
    for name, status, rc, began, ended, log in ((s + [""] * 6)[:6] for s in steps):
        duration = fmt_duration(int(ended) - int(began)) if began and ended else "-"
        add(f"{name:<18}{status:<13}{rc or '-':<7}{fmt_time(began):<21}{duration:<9}{STEP_LABELS.get(name, '')}")
    add("日志: <运行目录>/logs/<步骤>.log；原始结果: go-test.json、go-race.json、macos-app.xcresult")

    add("")
    add("## 测试计数（解析自测试输出）")
    by_source: dict = {}
    for row in results.values():
        by_source.setdefault(row[0], []).append(row)
    if not by_source:
        add("无（没有执行任何测试步骤）")
    for source in sorted(by_source):
        rows = by_source[source]
        count = {k: sum(1 for r in rows if r[2] == k) for k in ("passed", "failed", "skipped", "no-tests")}
        add(f"{source}: 通过 {count['passed']}，失败 {count['failed']}，跳过 {count['skipped']}"
            + (f"，无测试包 {count['no-tests']}" if count["no-tests"] else ""))

    add("")
    required_path = os.path.join(run_dir, "required.tsv")
    if os.path.isfile(required_path):
        lines = read_tsv(required_path)
        track = lines[0][1] if lines and lines[0][0] == "track" else "?"
        add(f"## 必跑真实进程用例（{track} 轨道）")
        for row in lines[1:]:
            row = (row + [""] * 4)[:4]
            add(f"{row[0]:<14}{row[1]:<16}{row[2]}" + (f" — {row[3]}" if row[3] else ""))
    else:
        add("## 必跑真实进程用例")
        add("未评估（required-tests 步骤未执行）")

    add("")
    add("## 跳过项")
    skipped = [r for r in results.values() if r[2] in ("skipped", "no-tests")]
    for category, label in CATEGORY_LABELS:
        items = sorted((r for r in skipped if r[3] == category), key=lambda r: (r[0], r[1]))
        add(f"### {label}（{len(items)}）")
        for row in items:
            add(f"- [{row[0]}] {row[1]}" + (f" — {row[4]}" if category != "no-tests" else ""))
    deselected = [s[0] for s in steps if s[1] == "DESELECTED"]
    add(f"### 未选择的步骤（{len(deselected)}）")
    for name in deselected:
        add(f"- {name}")

    failing = sorted((r for r in results.values() if r[2] == "failed"), key=lambda r: (r[0], r[1]))
    add("")
    add(f"## 失败用例（{len(failing)}）")
    for row in failing[:100]:
        add(f"- [{row[0]}] {row[1]} — {row[4][:300]}")
    if len(failing) > 100:
        add(f"- ……另有 {len(failing) - 100} 项，见 results/*.tsv")

    tmp = os.path.join(run_dir, "summary.txt.tmp")
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write("\n".join(out) + "\n")
    os.replace(tmp, os.path.join(run_dir, "summary.txt"))
    print(f"{verdict} {exit_code}")
    return 0


def main(argv: list) -> int:
    commands = {
        "snapshot": (cmd_snapshot, 1), "go": (cmd_go, 3), "swift": (cmd_swift, 3),
        "xcresult": (cmd_xcresult, 3), "required": (cmd_required, 3), "render": (cmd_render, 1),
    }
    if len(argv) < 2 or argv[1] not in commands or len(argv) - 2 != commands[argv[1]][1]:
        sys.stderr.write(__doc__)
        return 2
    try:
        return commands[argv[1]][0](*argv[2:])
    except (ReportError, OSError, ValueError) as error:
        sys.stderr.write(f"test_all_report {argv[1]}: {error}\n")
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))

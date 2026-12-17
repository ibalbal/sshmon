"""Go test results, shared TSV helpers and mandatory real-process cases."""

import json
import os
import re

GO_REQUIRED = tuple(
    ("go-test", "sshmon/mesh/connsvc/" + name)
    for name in (
        "TestP209R34ProxyJumpCertificate",
        "TestP209R34MasterBusiness",
        "TestP209R34CancelDial",
    )
)

# The only list of required real-process tests. A required test must appear in the parsed output
# of its step and pass; missing, undiscovered or skipped counts as a failure. SwiftPM tests do not
# depend on the track, so ConnectionNetdIntegrationTests is required on both tracks. Direct App
# cases are compiled out of the MAS build (and the reverse), so each track lists only its own.
REQUIRED = {
    "direct": GO_REQUIRED + (
        ("swift-sshmonkit", "SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdSFTPRoundTripAndMonitorFrameWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce"),
        ("macos-app", "SSHMonAppTests.AirTTYNetdKillTests/testRealNetdControlPlaneWhenRequested"),
        ("macos-app", "SSHMonAppTests.AirTTYDaemonStatusTests/testRealUnixSocketRefreshesSettingsFromDaemonStatusEvent"),
    ),
    "mas": GO_REQUIRED + (
        ("swift-sshmonkit", "SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd"),
        ("macos-app", "SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealInProcessRuntimeSharesMeshAndLocalPTY"),
        ("macos-app", "SSHMonAppTests.MacAppStoreSandboxComplianceTests/testRealCBridgeRefreshesSettingsFromDaemonStatusEvent"),
    ),
}

# Skip classification. Opt-in benchmarks are recognised by name or reason; skips that name a
# missing tool, platform or environment switch are environment skips; anything else is listed as
# "other" so that unconditional skips stay visible.
BENCH_RE = re.compile(r"bench|opt-in", re.IGNORECASE)
ENV_RE = re.compile(
    r"unavailable|not available|requires|require |only|cgo|darwin|windows|unix|posix|restricted|"
    r"metal device|set [A-Z_]+|run via|build \S+ first|environment",
    re.IGNORECASE,
)

class ReportError(Exception):
    pass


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

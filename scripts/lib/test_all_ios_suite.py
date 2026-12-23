#!/usr/bin/env python3
"""Run MobileIOSFeatureVerificationSuite on iPhone and iPad simulators for scripts/test-all.sh.

Usage:
  python3 -B scripts/lib/test_all_ios_suite.py <app_path> <run_dir>

Verifies:
  1. Built SSHMonIOS.app/Info.plist has CADisableMinimumFrameDurationOnPhone == true.
  2. Launches SSHMonIOS.app with --run-ios-unit-tests on BOTH iPhone and iPad simulators.
  3. Writes parsed per-test results into <run_dir>/results/ios-tests.tsv and exits non-zero on
     any failure, missing report, or zero-test run.
"""
from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile

from test_all_results import ReportError, print_counts, write_rows

DEFAULT_IPHONE_UDID = "BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2"
DEFAULT_IPAD_UDID = "712D2D73-BD69-4766-AFB3-BB85E8B2B52F"
SIMULATOR_TIMEOUT_SECONDS = 300


def run_cmd(args: list[str], timeout: int = 120) -> subprocess.CompletedProcess:
    return subprocess.run(
        args,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=timeout,
    )


def verify_info_plist(app_path: str) -> str:
    plist_path = os.path.join(app_path, "Info.plist")
    if not os.path.isfile(plist_path):
        raise ReportError(f"Built iOS Info.plist missing: {plist_path}")
    with open(plist_path, "rb") as handle:
        info = plistlib.load(handle)
    promotion = info.get("CADisableMinimumFrameDurationOnPhone")
    if promotion is not True:
        raise ReportError(
            f"Built Info.plist must set CADisableMinimumFrameDurationOnPhone=true (got {promotion!r})"
        )
    bundle_id = info.get("CFBundleIdentifier")
    if not isinstance(bundle_id, str) or not bundle_id.strip():
        raise ReportError("Built Info.plist missing CFBundleIdentifier")
    print(f"ios-tests: verified Info.plist bundle={bundle_id} CADisableMinimumFrameDurationOnPhone=true")
    return bundle_id.strip()


def resolve_simulators() -> list[tuple[str, str, str]]:
    proc = run_cmd(["xcrun", "simctl", "list", "devices", "available", "-j"], timeout=30)
    if proc.returncode != 0:
        raise ReportError(f"xcrun simctl list failed: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    all_devices: list[dict] = []
    for runtime, devices in sorted(data.get("devices", {}).items()):
        if "iOS" not in runtime:
            continue
        for dev in devices:
            if dev.get("isAvailable"):
                all_devices.append(dev)

    def pick(env_var: str, preferred_udid: str, family_prefix: str) -> tuple[str, str]:
        override = os.environ.get(env_var, "").strip()
        wanted = override or preferred_udid
        for dev in all_devices:
            if dev.get("udid") == wanted:
                return dev["udid"], dev.get("name", wanted)
        if override:
            raise ReportError(f"Requested {env_var}={override} is not an available iOS Simulator")
        # Prefer already-booted device in family, else newest listed in family.
        family = [d for d in all_devices if d.get("name", "").startswith(family_prefix)]
        booted = [d for d in family if d.get("state") == "Booted"]
        if booted:
            return booted[0]["udid"], booted[0].get("name", booted[0]["udid"])
        if family:
            return family[-1]["udid"], family[-1].get("name", family[-1]["udid"])
        raise ReportError(f"No available {family_prefix} simulator found")

    iphone_udid, iphone_name = pick("IOS_SIMULATOR_IPHONE_UDID", DEFAULT_IPHONE_UDID, "iPhone")
    ipad_udid, ipad_name = pick("IOS_SIMULATOR_IPAD_UDID", DEFAULT_IPAD_UDID, "iPad")
    return [("iphone", iphone_udid, iphone_name), ("ipad", ipad_udid, ipad_name)]


def ensure_simulator_ready(udid: str) -> None:
    boot = run_cmd(["xcrun", "simctl", "boot", udid], timeout=60)
    if boot.returncode not in (0, 149) and "Unable to boot device in current state: Booted" not in boot.stderr:
        raise ReportError(f"simctl boot {udid} failed ({boot.returncode}): {boot.stderr.strip()}")
    status = run_cmd(["xcrun", "simctl", "bootstatus", udid, "-b"], timeout=180)
    if status.returncode != 0:
        raise ReportError(f"simctl bootstatus {udid} failed ({status.returncode}): {status.stderr.strip()}")


def run_on_simulator(
    label: str,
    udid: str,
    device_name: str,
    app_path: str,
    bundle_id: str,
    run_dir: str,
    selected: str | None = None,
) -> tuple[list[tuple[str, str, str, str, str]], bool]:
    print(f"ios-tests: [{label}] preparing {device_name} ({udid})...")
    ensure_simulator_ready(udid)
    run_cmd(["xcrun", "simctl", "terminate", udid, bundle_id], timeout=30)

    install = run_cmd(["xcrun", "simctl", "install", udid, app_path], timeout=120)
    if install.returncode != 0:
        raise ReportError(f"[{label}] simctl install failed ({install.returncode}): {install.stderr.strip()}")

    container_proc = run_cmd(["xcrun", "simctl", "get_app_container", udid, bundle_id, "data"], timeout=30)
    if container_proc.returncode != 0 or not container_proc.stdout.strip():
        raise ReportError(f"[{label}] simctl get_app_container failed: {container_proc.stderr.strip()}")
    tmp_dir = os.path.join(container_proc.stdout.strip(), "tmp")
    os.makedirs(tmp_dir, exist_ok=True)
    device_report = os.path.join(tmp_dir, "ios-verification-report.txt")
    if os.path.exists(device_report):
        os.remove(device_report)

    console_log = os.path.join(run_dir, f"ios-tests-{label}.console.log")
    print(f"ios-tests: [{label}] launching MobileIOSFeatureVerificationSuite...")
    try:
        # simctl launches an application without XCTest. Give process-scoped
        # stores (including the Keychain service) a unique, short root too.
        with tempfile.TemporaryDirectory(prefix="airtty-ios-", dir="/tmp") as root, open(
            console_log, "w", encoding="utf-8"
        ) as log_handle:
            launch = subprocess.run(
                [
                    "xcrun", "simctl", "launch", "--terminate-running-process", "--console-pty",
                    udid, bundle_id,
                    "--run-ios-unit-tests", f"--test-report={device_report}",
                    *([f"--only-ios-test={selected}"] if selected is not None else []),
                ],
                env={**os.environ, "SIMCTL_CHILD_AIRTTY_DATA_ROOT": root},
                stdin=subprocess.DEVNULL,
                stdout=log_handle,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=SIMULATOR_TIMEOUT_SECONDS,
            )
    except subprocess.TimeoutExpired as exc:
        raise ReportError(f"[{label}] verification suite timed out after {SIMULATOR_TIMEOUT_SECONDS}s (log: {console_log})") from exc

    saved_report = os.path.join(run_dir, f"ios-tests-{label}.report.txt")
    if not os.path.isfile(device_report):
        tail = ""
        if os.path.isfile(console_log):
            with open(console_log, encoding="utf-8", errors="replace") as handle:
                tail = handle.read()[-800:]
        raise ReportError(
            f"[{label}] verification report missing (exit {launch.returncode}); console tail: {tail.strip()}"
        )
    shutil.copyfile(device_report, saved_report)

    rows: list[tuple[str, str, str, str, str]] = []
    passed_header = 0
    failed_header = -1
    with open(saved_report, encoding="utf-8", errors="replace") as handle:
        for idx, raw in enumerate(handle):
            line = raw.rstrip("\n")
            if idx == 0 and line.startswith("PASSED="):
                for token in line.split():
                    if token.startswith("PASSED="):
                        passed_header = int(token.split("=", 1)[1])
                    elif token.startswith("FAILED="):
                        failed_header = int(token.split("=", 1)[1])
                continue
            if line.startswith("PASS\t"):
                rows.append(("ios-tests", f"{label}/{line[5:]}", "passed", "", ""))
            elif line.startswith("FAIL\t"):
                detail = line[5:]
                name, sep, msg = detail.partition("\t")
                rows.append(("ios-tests", f"{label}/{name}", "failed", "", msg if sep else detail))

    if failed_header < 0 or passed_header + failed_header <= 0:
        raise ReportError(f"[{label}] malformed or empty report header: PASSED={passed_header} FAILED={failed_header}")

    if not rows:
        # Backward-compatible fallback if report contained only the summary line.
        rows.append(("ios-tests", f"{label}/MobileIOSFeatureVerificationSuite", "passed" if failed_header == 0 else "failed", "", ""))

    ok = (failed_header == 0 and launch.returncode == 0)
    print(f"ios-tests: [{label}] {device_name} — PASSED={passed_header} FAILED={failed_header} (exit {launch.returncode})")
    return rows, ok


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.stderr.write(__doc__ or "")
        return 2
    app_path, run_dir = argv[1], argv[2]
    results_dir = os.path.join(run_dir, "results")
    os.makedirs(results_dir, exist_ok=True)
    out_tsv = os.path.join(results_dir, "ios-tests.tsv")

    all_rows: list[tuple[str, str, str, str, str]] = []
    all_ok = True
    try:
        bundle_id = verify_info_plist(app_path)
        all_rows.append(("ios-tests", "info-plist/CADisableMinimumFrameDurationOnPhone", "passed", "", ""))
        targets = resolve_simulators()
        for label, udid, device_name in targets:
            try:
                rows, ok = run_on_simulator(label, udid, device_name, app_path, bundle_id, run_dir)
                all_rows.extend(rows)
                if not ok:
                    all_ok = False
            except ReportError as error:
                all_rows.append(("ios-tests", f"{label}/suite-launch", "failed", "", str(error)))
                print(f"ios-tests: [{label}] ERROR: {error}", file=sys.stderr)
                all_ok = False
    except ReportError as error:
        all_rows.append(("ios-tests", "setup", "failed", "", str(error)))
        print(f"ios-tests: ERROR: {error}", file=sys.stderr)
        all_ok = False

    write_rows(out_tsv, all_rows)
    print_counts("ios-tests", all_rows)
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))

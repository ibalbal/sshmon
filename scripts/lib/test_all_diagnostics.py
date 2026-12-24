"""Isolated failure diagnostics. Never write inside the gate's results/ directory."""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from test_all_report import cmd_swift, cmd_xcresult
from test_all_results import ReportError, cmd_go, read_tsv


def selection(source: str, test: str) -> list[str]:
    if source.startswith("go-"):
        match = re.search(r"/(Test|Example|Fuzz)[^/]*(?:/|$)", test)
        if not match:
            raise ValueError("no test name")
        package, name = test[:match.start()], test[match.start() + 1:]
        pattern = "/".join("^" + re.escape(part) + "$" for part in name.split("/"))
        return (["-race"] if source == "go-race" else []) + ["-run", pattern, package]
    if source == "macos-app":
        return ["-only-testing:" + test.replace(".", "/", 1), "test-without-building"]
    if source.startswith("swift-"):
        return ["--filter", "^" + re.escape(test) + "$"]
    raise ValueError("unsupported source")


def attempt(source: str, test: str, command: list[str], directory: Path) -> str:
    if source == "ios-tests":
        from test_all_ios_suite import resolve_simulators, run_on_simulator, verify_info_plist
        label, name = test.split("/", 1)
        device = next(d for d in resolve_simulators() if d[0] == label)
        app = command[0]
        rows, ok = run_on_simulator(*device, app, verify_info_plist(app), str(directory), name)
    else:
        args = command + selection(source, test)
        log, results = directory / "output.log", str(directory / "case.tsv")
        bundle = str(directory / "retry.xcresult")
        if source == "macos-app":
            args += ["-resultBundlePath", bundle]
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="airtty-retry.") as root, log.open("wb") as output:
            env = os.environ.copy()
            prefix = "TEST_RUNNER_" if source == "macos-app" else ""
            for key in ("AIRTTY_DATA_ROOT", "TMPDIR", "CFFIXED_USER_HOME"):
                env[prefix + key] = root
            proc = subprocess.run(args, env=env, stdout=output, stderr=subprocess.STDOUT, timeout=600)
            ok = proc.returncode == 0
        if source == "macos-app":
            cmd_xcresult(bundle, results, source)
        elif source.startswith("go-"):
            cmd_go(str(log), results, source)
        else:
            cmd_swift(str(log), results, source)
        rows = read_tsv(results)
    matches = [row[2] for row in rows if row[0] == source and row[1] == test]
    if matches == ["failed"]:
        return "failed"
    if matches == ["passed"] and ok:
        return "passed"
    return "unverified"


def diagnose(run: Path, source: str, command: list[str]) -> None:
    failures = dict.fromkeys(row[1] for row in read_tsv(str(run / "results" / (source + ".tsv")))
                             if row[2] == "failed")
    if not failures:
        return
    base = run / "diagnostics" / source
    base.mkdir(parents=True, exist_ok=True)
    with (base / "summary.txt").open("w", encoding="utf-8") as summary:
        for index, test in enumerate(failures, 1):
            if test == "setup" or test.endswith("/suite-launch") or (
                source.startswith("go-") and not re.search(r"/(Test|Example|Fuzz)", test)
            ):
                print(f"- [{source}] {test} 无独立用例标识", file=summary, flush=True)
                continue
            results = []
            for number in range(1, 4):
                directory = base / str(index) / str(number)
                directory.mkdir(parents=True)
                try:
                    status = attempt(source, test, command, directory)
                except (OSError, ValueError, ReportError, subprocess.SubprocessError, StopIteration) as error:
                    (directory / "error.txt").write_text(str(error), encoding="utf-8")
                    status = "unverified"
                results.append(status)
            message = f"- [{source}] {test} 单独重跑 {results.count('failed')}/3 失败"
            if "unverified" in results:
                message += f"，{results.count('unverified')}/3 无有效结果"
            print(f"{message} ({', '.join(results)})  diagnostics/{source}/{index}/", file=summary, flush=True)


if __name__ == "__main__":
    diagnose(Path(sys.argv[1]), sys.argv[2], sys.argv[3:])

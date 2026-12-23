"""Run with python3 -B scripts/lib/test_gate_diagnostics.py -v. No project build or snapshot."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

from test_all_report import cmd_render
from test_all_results import write_rows


class GateDiagnosticsTests(unittest.TestCase):
    def test_original_failure_survives_all_retry_outcomes(self):
        for statuses in (["passed"] * 3, ["failed"] * 3, ["passed", "failed", "missing"]):
            with self.subTest(statuses=statuses), tempfile.TemporaryDirectory() as root:
                run = Path(root)
                (run / "results").mkdir()
                (run / "meta.txt").write_text("step_exit_code=65\nfixture_source=unused\n")
                (run / "steps.tsv").write_text("swift-sshmonkit\tFAIL\t65\n")
                for stage in ("start", "end"):
                    (run / f"source-{stage}.txt").write_text(json.dumps({"status": []}))
                source = "swift-sshmonkit"
                test = "Kit.Suite/testOne"
                original = run / "results" / f"{source}.tsv"
                write_rows(str(original), [(source, test, "failed", "", "original failure")])
                before = original.read_bytes()
                import test_all_diagnostics as diagnostic
                script = run / "fake_runner.py"
                script.write_text("""import sys, os
from pathlib import Path
assert sys.argv[-2:] == ['--filter', r'^Kit\\.Suite/testOne$']
assert os.environ['AIRTTY_DATA_ROOT'] == os.environ['TMPDIR']
counter = Path(__file__).with_suffix('.txt')
index = len(counter.read_text().splitlines()) if counter.exists() else 0
with counter.open("a") as f: print(os.environ['AIRTTY_DATA_ROOT'], file=f)
status = sys.argv[1:4][index]
if status != 'missing': print("Test Case '-[Kit.Suite testOne]' " + status)
sys.exit(int(status == 'failed'))
""")
                diagnostic.diagnose(run, source, [sys.executable, str(script), *statuses])
                self.assertEqual(len(set(script.with_suffix(".txt").read_text().splitlines())), 3)
                self.assertEqual(original.read_bytes(), before)
                cmd_render(root)
                summary = (run / "summary.txt").read_text()
                for value in ["结论: FAIL", "退出码: 65", "original failure",
                              f"单独重跑 {statuses.count('failed')}/3 失败"]:
                    self.assertIn(value, summary)
                if "missing" in statuses:
                    self.assertIn("1/3 无有效结果", summary)

    def test_failed_row_with_zero_runner_exit_is_still_a_failure(self):
        with tempfile.TemporaryDirectory() as root:
            run = Path(root)
            (run / "results").mkdir()
            (run / "meta.txt").write_text("step_exit_code=0\n")
            (run / "steps.tsv").write_text("go-test\tPASS\t0\n")
            for stage in ("start", "end"):
                (run / f"source-{stage}.txt").write_text(json.dumps({"status": []}))
            write_rows(str(run / "results/go-test.tsv"), [("go-test", "pkg/TestX", "failed", "", "")])
            cmd_render(root)
            summary = (run / "summary.txt").read_text()
            self.assertIn("结论: FAIL", summary)
            self.assertIn("退出码: 1", summary)

    def test_ios_retries_only_original_device_and_preserves_case_punctuation(self):
        import subprocess
        from unittest.mock import patch
        import test_all_ios_suite as ios
        from test_all_diagnostics import diagnose

        case = "[06C-B] reuse: tab/A"
        roots = set()
        def launch(args, **kwargs):
            self.assertIn("tablet-id", args)
            self.assertEqual(args[-1], "--only-ios-test=" + case)
            roots.add(kwargs["env"]["SIMCTL_CHILD_AIRTTY_DATA_ROOT"])
            report = Path(args[-2].split("=", 1)[1])
            report.write_text(f"PASSED=0 FAILED=1\nFAIL\t{case}\tunexpected: state\n")
            return subprocess.CompletedProcess(args, 1)

        with tempfile.TemporaryDirectory() as root:
            run = Path(root)
            (run / "results").mkdir()
            write_rows(str(run / "results/ios-tests.tsv"), [("ios-tests", "ipad/" + case, "failed", "", "")])
            devices = [("iphone", "phone-id", "phone"), ("ipad", "tablet-id", "tablet")]
            command = subprocess.CompletedProcess([], 0, stdout=root)
            with patch.object(ios, "resolve_simulators", return_value=devices), \
                 patch.object(ios, "verify_info_plist", return_value="test.app"), \
                 patch.object(ios, "ensure_simulator_ready"), patch.object(ios, "run_cmd", return_value=command), \
                 patch.object(ios.subprocess, "run", side_effect=launch):
                diagnose(run, "ios-tests", ["test.app"])
            self.assertEqual(len(roots), 3)
            self.assertIn("单独重跑 3/3 失败", (run / "diagnostics/ios-tests/summary.txt").read_text())

    def test_go_nested_selector_and_race(self):
        from test_all_diagnostics import selection
        self.assertEqual(selection("go-race", "sshmon/mesh/pkg/TestA/sub.a+x"),
                         ["-race", "-run", r"^TestA$/^sub\.a\+x$", "sshmon/mesh/pkg"])

    def test_app_case(self):
        from test_all_diagnostics import selection
        self.assertEqual(selection("macos-app", "App.Suite/testA"),
                         ["-only-testing:App/Suite/testA", "test-without-building"])


if __name__ == "__main__":
    unittest.main()

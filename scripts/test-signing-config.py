#!/usr/bin/env python3
"""Deterministic, self-contained tests for AirTTY Xcode signing alignment and dual-track invariants.

All tests run in isolated temporary directories so they never mutate the repository and never
break when capabilities are later added to Config/*.entitlements.
"""
from __future__ import annotations

import importlib.util
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SYNC_SCRIPT = REPO_ROOT / "scripts" / "sync-signing-config.py"
DUAL_TRACK_SH = REPO_ROOT / "scripts" / "lib" / "dual-track.sh"
BUILD_APP_SH = REPO_ROOT / "scripts" / "build-app.sh"


def load_sync_module():
    spec = importlib.util.spec_from_file_location("sync_signing_config_test", SYNC_SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def compile_macho_stub(out_path: pathlib.Path, *, export_smmobile: bool = False) -> None:
    src = out_path.with_suffix(".c")
    code = "int SMMobile_Init(void) { return 0; }\nint main(void) { return SMMobile_Init(); }\n" if export_smmobile else "int main(void) { return 0; }\n"
    src.write_text(code, encoding="utf-8")
    subprocess.run(["/usr/bin/cc", str(src), "-o", str(out_path)], check=True, capture_output=True)
    src.unlink()


def create_temp_repo(root: pathlib.Path) -> None:
    (root / "Config").mkdir(parents=True, exist_ok=True)
    (root / "scripts" / "lib").mkdir(parents=True, exist_ok=True)
    (root / "SSHMon.xcodeproj").mkdir(parents=True, exist_ok=True)
    (root / "Packages" / "SwiftTerm").mkdir(parents=True, exist_ok=True)
    (root / "Packages" / "SwiftTerm" / "LICENSE").write_text("MIT\n", encoding="utf-8")
    (root / "mesh" / "netd" / "cmd" / "sshmon-netd").mkdir(parents=True, exist_ok=True)
    (root / "mesh" / "netd" / "cmd" / "sshmon-netd" / "main.go").write_text("package main\nfunc main() {}\n", encoding="utf-8")

    shutil.copy2(SYNC_SCRIPT, root / "scripts" / "sync-signing-config.py")
    shutil.copy2(DUAL_TRACK_SH, root / "scripts" / "lib" / "dual-track.sh")
    shutil.copy2(BUILD_APP_SH, root / "scripts" / "build-app.sh")
    shutil.copy2(REPO_ROOT / "Config" / "Base.xcconfig", root / "Config" / "Base.xcconfig")
    shutil.copy2(REPO_ROOT / "SSHMon.xcodeproj" / "project.pbxproj", root / "SSHMon.xcodeproj" / "project.pbxproj")

    (root / "Config" / "macOS.entitlements").write_bytes(plistlib.dumps({}))
    (root / "Config" / "macOS-MAS.entitlements").write_bytes(
        plistlib.dumps(
            {
                "com.apple.security.app-sandbox": True,
                "com.apple.security.network.client": True,
                "com.apple.security.network.server": True,
                "com.apple.security.files.user-selected.read-write": True,
                "com.apple.security.files.bookmarks.app-scope": True,
            }
        )
    )
    (root / "Config" / "macOSWidget.entitlements").write_bytes(
        plistlib.dumps({"com.apple.security.app-sandbox": True})
    )
    (root / "Config" / "iOS.entitlements").write_bytes(
        plistlib.dumps(
            {
                "com.apple.security.application-groups": ["$(SSHMON_IOS_GROUP)"],
                "keychain-access-groups": ["$(AppIdentifierPrefix)$(AIRTTY_IOS_KEYCHAIN_GROUP)"],
                "aps-environment": "development",
                "com.apple.developer.usernotifications.time-sensitive": True,
            }
        )
    )
    (root / "Config" / "iOSWidget.entitlements").write_bytes(
        plistlib.dumps(
            {
                "com.apple.security.application-groups": ["$(SSHMON_IOS_GROUP)"],
                "keychain-access-groups": ["$(AppIdentifierPrefix)$(AIRTTY_IOS_KEYCHAIN_GROUP)"],
            }
        )
    )


def create_stub_app(root: pathlib.Path, *, configuration: str = "Debug", include_widget: bool = True, include_helpers: bool = True) -> pathlib.Path:
    app = root / ".build" / "XcodeDerivedData" / "Build" / "Products" / configuration / "SSH Mon.app"
    if app.exists():
        shutil.rmtree(app)
    (app / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    compile_macho_stub(app / "Contents" / "MacOS" / "SSHMonApp", export_smmobile=True)
    (app / "Contents" / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.airtty.mac",
                "CFBundleExecutable": "SSHMonApp",
                "CFBundlePackageType": "APPL",
                "SSHMonAppGroup": "",
            }
        )
    )
    if include_helpers:
        (app / "Contents" / "Helpers").mkdir(parents=True, exist_ok=True)
        compile_macho_stub(app / "Contents" / "Helpers" / "SSHMonAskpass")
        compile_macho_stub(app / "Contents" / "Helpers" / "sshmon-netd")
    if include_widget:
        widget = app / "Contents" / "PlugIns" / "SSHMonWidget.appex"
        (widget / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
        compile_macho_stub(widget / "Contents" / "MacOS" / "SSHMonWidget")
        (widget / "Contents" / "Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "CFBundleIdentifier": "com.airtty.mac.widgets",
                    "CFBundleExecutable": "SSHMonWidget",
                    "CFBundlePackageType": "XPC!",
                    "SSHMonAppGroup": "",
                }
            )
        )
    return app


class SigningConfigTests(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load_sync_module()

    def _run_sync(self, root: pathlib.Path, args: list[str], *, env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        for k in (
            "DEVELOPMENT_TEAM",
            "SSHMON_APP_GROUP",
            "SSHMON_TRACK",
            "SSHMON_MAS_BUILD",
            "SSHMON_SKIP_PREACTION_SYNC",
            "CODE_SIGNING_ALLOWED",
            "CODESIGN_IDENTITY",
            "CODE_SIGN_IDENTITY",
            "CONFIGURATION",
        ):
            env.pop(k, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            [sys.executable, "-B", str(root / "scripts" / "sync-signing-config.py"), "--root", str(root), *args],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_team_resolution_precedence_and_xcode_preaction(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            create_temp_repo(root)

            # 1. Without Config/Local.xcconfig -> falls back cleanly to project.pbxproj (KFP79FTT2F)
            r_pbx = self._run_sync(root, ["--print-team"])
            self.assertEqual(r_pbx.returncode, 0, r_pbx.stderr)
            self.assertEqual(r_pbx.stdout.strip(), "KFP79FTT2F")

            # Shell helper sshmon_read_team_id uses the same fallback
            r_sh = subprocess.run(
                ["bash", "-c", f'SSHMON_ROOT="{root}" source "{root}/scripts/lib/dual-track.sh" && sshmon_read_team_id SSHMonApp Debug'],
                env={k: v for k, v in os.environ.items() if k != "DEVELOPMENT_TEAM"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_sh.returncode, 0, r_sh.stderr)
            self.assertEqual(r_sh.stdout.strip(), "KFP79FTT2F")

            # 2. Local.xcconfig overrides project.pbxproj; env overrides Local; CLI --team overrides env
            (root / "Config" / "Local.xcconfig").write_text("DEVELOPMENT_TEAM = LOC1111111\n", encoding="utf-8")
            self.assertEqual(self._run_sync(root, ["--print-team"]).stdout.strip(), "LOC1111111")
            self.assertEqual(self._run_sync(root, ["--print-team"], env_extra={"DEVELOPMENT_TEAM": "ENV2222222"}).stdout.strip(), "ENV2222222")
            self.assertEqual(self._run_sync(root, ["--team", "CLI3333333", "--print-team"], env_extra={"DEVELOPMENT_TEAM": "ENV2222222"}).stdout.strip(), "CLI3333333")

            # 3. Xcode Pre-Action trusts Xcode's authoritative DEVELOPMENT_TEAM (and warns if Local.xcconfig differs)
            r_pre = self._run_sync(root, ["--xcode-preaction", "--print-team"], env_extra={"DEVELOPMENT_TEAM": "KFP79FTT2F"})
            self.assertEqual(r_pre.returncode, 0, r_pre.stderr)
            self.assertEqual(r_pre.stdout.strip(), "KFP79FTT2F")
            self.assertIn("warning:", r_pre.stderr)

            # 4. Empty --team and malformed DEVELOPMENT_TEAM fail fast
            self.assertNotEqual(self._run_sync(root, ["--team", "", "--print-team"]).returncode, 0)
            self.assertNotEqual(self._run_sync(root, ["--print-team"], env_extra={"DEVELOPMENT_TEAM": "bad$team"}).returncode, 0)

    def test_capability_preservation_direct_mas_and_ios(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            create_temp_repo(root)

            # Clean baseline without Local.xcconfig leaves entitlements pointing directly to Config/macOS.entitlements
            r0 = self._run_sync(root, ["--track", "direct", "--print-summary"])
            self.assertEqual(r0.returncode, 0, r0.stderr)
            self.assertIn("entitlements=Config/macOS.entitlements", r0.stdout)
            self.assertFalse((root / ".build" / "XcodeConfig" / "macOS.entitlements").exists())

            # Target-specific macro expansion for App Group discovery (App vs Widget PRODUCT_BUNDLE_IDENTIFIER):
            (root / "Config" / "macOS.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.application-groups": ["group.$(PRODUCT_BUNDLE_IDENTIFIER)"]})
            )
            (root / "Config" / "macOSWidget.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.application-groups": ["group.$(PRODUCT_BUNDLE_IDENTIFIER)"]})
            )
            self.assertEqual(self._run_sync(root, ["--track", "direct", "--print-app-group"]).stdout.strip(), "")

            (root / "Config" / "macOS.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.application-groups": ["group.com.airtty.mac.widgets"]})
            )
            self.assertEqual(self._run_sync(root, ["--track", "direct", "--print-app-group"]).stdout.strip(), "group.com.airtty.mac.widgets")

            # Stale Signing.xcconfig SSHMON_APP_GROUP must NOT echo back into discovery!
            (root / "Config" / "macOS.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.application-groups": ["$(SSHMON_APP_GROUP)"]})
            )
            (root / "Config" / "macOSWidget.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.application-groups": ["$(SSHMON_APP_GROUP)"]})
            )
            (root / ".build" / "XcodeConfig").mkdir(parents=True, exist_ok=True)
            (root / ".build" / "XcodeConfig" / "Signing.xcconfig").write_text("SSHMON_APP_GROUP = group.previous\n", encoding="utf-8")
            self.assertEqual(self._run_sync(root, ["--track", "direct", "--print-app-group"]).stdout.strip(), "")

            # Env macro SSHMON_APP_GROUP='group.$(PRODUCT_BUNDLE_IDENTIFIER)' MUST stay identical across
            # sync, --print-app-group, App render, AND Widget render!
            macro_env = {"SSHMON_APP_GROUP": "group.$(PRODUCT_BUNDLE_IDENTIFIER)"}
            self.assertEqual(self._run_sync(root, ["--track", "direct"], env_extra=macro_env).returncode, 0)
            self.assertEqual(self._run_sync(root, ["--track", "direct", "--print-app-group"], env_extra=macro_env).stdout.strip(), "group.com.airtty.mac")
            app_out = root / ".build" / "rendered-app.plist"
            widget_out = root / ".build" / "rendered-widget.plist"
            self.assertEqual(
                self._run_sync(
                    root,
                    ["--track", "direct", "--target", "SSHMonApp", "--bundle-id", "com.airtty.mac", "--render-entitlements", str(root / "Config" / "macOS.entitlements"), "--output", str(app_out)],
                    env_extra=macro_env,
                ).returncode,
                0,
            )
            self.assertEqual(
                self._run_sync(
                    root,
                    ["--track", "direct", "--target", "SSHMonWidget", "--bundle-id", "com.airtty.mac.widgets", "--render-entitlements", str(root / "Config" / "macOSWidget.entitlements"), "--output", str(widget_out)],
                    env_extra=macro_env,
                ).returncode,
                0,
            )
            self.assertEqual(plistlib.loads(app_out.read_bytes())["com.apple.security.application-groups"], ["group.com.airtty.mac"])
            self.assertEqual(plistlib.loads(widget_out.read_bytes())["com.apple.security.application-groups"], ["group.com.airtty.mac"])

            # Add iCloud, APNs, Associated Domains, and App Groups directly in tracked Config/macOS.entitlements & MAS
            extra_caps = {
                "com.apple.security.application-groups": ["KFP79FTT2F.com.airtty.shared"],
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.airtty.mac"],
                "com.apple.developer.aps-environment": "development",
                "com.apple.developer.associated-domains": ["webcredentials:airtty.example"],
            }
            (root / "Config" / "macOS.entitlements").write_bytes(plistlib.dumps(extra_caps))
            mas_caps = plistlib.loads((root / "Config" / "macOS-MAS.entitlements").read_bytes())
            mas_caps.update(extra_caps)
            (root / "Config" / "macOS-MAS.entitlements").write_bytes(plistlib.dumps(mas_caps))
            (root / "Config" / "macOSWidget.entitlements").write_bytes(
                plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.application-groups": ["KFP79FTT2F.com.airtty.shared"]})
            )

            # Without Local override: Xcode-native shared App Group is derived into Signing.xcconfig,
            # while SSHMON_APP_ENTITLEMENTS stays pointed directly to tracked Config/*.entitlements!
            r_direct = self._run_sync(root, ["--track", "direct", "--print-summary"])
            self.assertEqual(r_direct.returncode, 0, r_direct.stderr)
            self.assertIn("app_group=KFP79FTT2F.com.airtty.shared", r_direct.stdout)
            self.assertIn("entitlements=Config/macOS.entitlements", r_direct.stdout)
            self.assertFalse((root / ".build" / "XcodeConfig" / "macOS.entitlements").exists())
            signing_txt = (root / ".build" / "XcodeConfig" / "Signing.xcconfig").read_text(encoding="utf-8")
            self.assertIn("SSHMON_APP_GROUP = KFP79FTT2F.com.airtty.shared", signing_txt)
            self.assertNotIn("SSHMON_APP_ENTITLEMENTS =", signing_txt)

            r_mas = self._run_sync(root, ["--track", "mas", "--print-summary"])
            self.assertEqual(r_mas.returncode, 0, r_mas.stderr)
            self.assertIn("entitlements=Config/macOS-MAS.entitlements", r_mas.stdout)
            self.assertFalse((root / ".build" / "XcodeConfig" / "macOS.entitlements").exists())

            # Local override SSHMON_APP_GROUP merges WITHOUT erasing iCloud/APNs/Associated Domains and preserves track invariants
            (root / "Config" / "Local.xcconfig").write_text("SSHMON_APP_GROUP = KFP79FTT2F.com.airtty.extra\n", encoding="utf-8")
            self.assertEqual(self._run_sync(root, ["--track", "direct"]).returncode, 0)
            merged_direct = plistlib.loads((root / ".build" / "XcodeConfig" / "macOS.entitlements").read_bytes())
            self.assertNotIn("com.apple.security.app-sandbox", merged_direct)
            self.assertEqual(merged_direct["com.apple.developer.icloud-container-identifiers"], ["iCloud.com.airtty.mac"])
            self.assertEqual(merged_direct["com.apple.developer.aps-environment"], "development")
            self.assertEqual(merged_direct["com.apple.developer.associated-domains"], ["webcredentials:airtty.example"])
            self.assertIn("KFP79FTT2F.com.airtty.extra", merged_direct["com.apple.security.application-groups"])

            self.assertEqual(self._run_sync(root, ["--track", "mas"]).returncode, 0)
            merged_mas = plistlib.loads((root / ".build" / "XcodeConfig" / "macOS.entitlements").read_bytes())
            self.assertIs(merged_mas.get("com.apple.security.app-sandbox"), True)
            self.assertEqual(merged_mas["com.apple.developer.icloud-container-identifiers"], ["iCloud.com.airtty.mac"])
            self.assertIn("KFP79FTT2F.com.airtty.extra", merged_mas["com.apple.security.application-groups"])

            # iOS free-team disables pop ONLY disabled keys while preserving custom iCloud/Associated Domains
            ios_ent = plistlib.loads((root / "Config" / "iOS.entitlements").read_bytes())
            ios_ent["com.apple.developer.associated-domains"] = ["webcredentials:airtty.example"]
            (root / "Config" / "iOS.entitlements").write_bytes(plistlib.dumps(ios_ent))
            (root / "Config" / "Local.xcconfig").write_text("SSHMON_IOS_PUSH = NO\nSSHMON_IOS_GROUP =\n", encoding="utf-8")
            self.assertEqual(self._run_sync(root, ["--track", "direct"]).returncode, 0)
            merged_ios = plistlib.loads((root / ".build" / "XcodeConfig" / "iOS.entitlements").read_bytes())
            self.assertNotIn("aps-environment", merged_ios)
            self.assertNotIn("com.apple.security.application-groups", merged_ios)
            self.assertEqual(merged_ios["com.apple.developer.associated-domains"], ["webcredentials:airtty.example"])
            # Removing macOS override cleaned up stale .build/XcodeConfig/macOS.entitlements
            self.assertFalse((root / ".build" / "XcodeConfig" / "macOS.entitlements").exists())

    def test_sandbox_invariants_enforced_strictly(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            create_temp_repo(root)

            # Direct track MUST reject com.apple.security.app-sandbox
            (root / "Config" / "macOS.entitlements").write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
            r_bad_direct = self._run_sync(root, ["--track", "direct"])
            self.assertNotEqual(r_bad_direct.returncode, 0)
            self.assertIn("app-sandbox", r_bad_direct.stderr)

            # MAS track MUST reject missing/false app-sandbox
            (root / "Config" / "macOS.entitlements").write_bytes(plistlib.dumps({}))
            (root / "Config" / "macOS-MAS.entitlements").write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": "false"}))
            self.assertNotEqual(self._run_sync(root, ["--track", "mas"]).returncode, 0)

            # Widget MUST reject missing app-sandbox
            (root / "Config" / "macOSWidget.entitlements").write_bytes(plistlib.dumps({}))
            self.assertNotEqual(self._run_sync(root, ["--track", "direct"]).returncode, 0)

    def test_build_app_applies_direct_entitlements_preserves_profile_and_safe_publish(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            work = pathlib.Path(td)
            root = work / "repo"
            create_temp_repo(root)
            stub_xcode = root / "scripts" / "build-xcode.sh"
            stub_xcode.write_text("#!/bin/bash\nset -euo pipefail\npython3 -B scripts/sync-signing-config.py\n", encoding="utf-8")
            os.chmod(stub_xcode, 0o755)

            # Direct entitlements with capabilities AND zero App Group (has_valid_app_group == 0)
            (root / "Config" / "macOS.entitlements").write_bytes(
                plistlib.dumps(
                    {
                        "com.apple.developer.icloud-container-identifiers": ["iCloud.com.airtty.mac"],
                        "com.apple.developer.aps-environment": "development",
                        "com.apple.developer.associated-domains": ["webcredentials:airtty.example"],
                    }
                )
            )
            built = create_stub_app(root, include_widget=True, include_helpers=True)
            (built / "Contents" / "embedded.provisionprofile").write_bytes(b"xcode-embedded-profile-bytes")

            out_dir = work / "out"
            out_dir.mkdir()
            env = {k: v for k, v in os.environ.items() if k not in ("DEVELOPMENT_TEAM", "SSHMON_APP_GROUP", "SSHMON_TRACK", "SSHMON_MAS_BUILD", "CODE_SIGN_IDENTITY")}
            env["CODESIGN_IDENTITY"] = "-"

            # 1. Refuse empty --output and non-bundle directory `precious.app/` (even if `ls` fails!)
            self.assertNotEqual(subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--output", ""], env=env, capture_output=True, text=True).returncode, 0)
            self.assertNotEqual(subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--output="], env=env, capture_output=True, text=True).returncode, 0)
            precious = out_dir / "precious.app"
            precious.mkdir()
            (precious / "keep.txt").write_text("safe", encoding="utf-8")
            r_prec = subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--output", str(precious)], env=env, capture_output=True, text=True)
            self.assertNotEqual(r_prec.returncode, 0)
            self.assertEqual((precious / "keep.txt").read_text(encoding="utf-8"), "safe")

            # Non-bundle directory containing ONLY a newline-named file MUST NOT be treated as empty!
            nl_dir = out_dir / "newline-only.app"
            nl_dir.mkdir()
            (nl_dir / "\n").write_text("secret", encoding="utf-8")
            r_nl = subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--output", str(nl_dir)], env=env, capture_output=True, text=True)
            self.assertNotEqual(r_nl.returncode, 0, "Directory with newline-only filename MUST NOT be treated as empty")
            self.assertEqual((nl_dir / "\n").read_text(encoding="utf-8"), "secret")

            find_fail_dir = work / "find_fail_bin"
            find_fail_dir.mkdir()
            find_shim = find_fail_dir / "find"
            find_shim.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            os.chmod(find_shim, 0o755)
            env_find_fail = dict(env)
            env_find_fail["PATH"] = f"{find_fail_dir}:{os.environ.get('PATH', '')}"
            r_find_fail = subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--output", str(precious)], env=env_find_fail, capture_output=True, text=True)
            self.assertNotEqual(r_find_fail.returncode, 0, "Failing find MUST NOT treat precious.app as empty")
            self.assertEqual((precious / "keep.txt").read_text(encoding="utf-8"), "safe")

            # Dual-track case-insensitivity (MAS / Direct) + sshmon_verify_bundle_track --team rejects ad-hoc
            r_case = subprocess.run(
                ["bash", "-c", f'SSHMON_ROOT="{root}" source "{root}/scripts/lib/dual-track.sh" && printf "%s|%s" "$(sshmon_normalize_track_name MAS)" "$(sshmon_normalize_track_name Direct)"'],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_case.returncode, 0, r_case.stderr)
            self.assertEqual(r_case.stdout, "mas|direct")

            # 2. Build targeting `previous.app` when an existing valid bundle already exists (no path collision!)
            target = out_dir / "previous.app"
            shutil.copytree(built, target)
            r_ok = subprocess.run(["bash", str(root / "scripts" / "build-app.sh"), "--track", "direct", "--output", str(target)], env=env, capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, f"build-app failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertFalse((target / "previous.app").exists())
            # Embedded profile MUST be preserved untouched!
            self.assertEqual((target / "Contents" / "embedded.provisionprofile").read_bytes(), b"xcode-embedded-profile-bytes")
            # Direct entitlements MUST be applied even when has_valid_app_group == 0!
            signed_ent = plistlib.loads(
                subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(target)], check=True, capture_output=True).stdout
            )
            self.assertEqual(signed_ent.get("com.apple.developer.icloud-container-identifiers"), ["iCloud.com.airtty.mac"])
            self.assertEqual(signed_ent.get("com.apple.developer.aps-environment"), "development")
            self.assertEqual(signed_ent.get("com.apple.developer.associated-domains"), ["webcredentials:airtty.example"])
            self.assertNotIn("com.apple.security.app-sandbox", signed_ent)

            # 3. Verify sshmon_verify_bundle_track --team rejects ad-hoc / mismatched team AND MAS rejects string "false"
            r_team_reject = subprocess.run(
                ["bash", "-c", f'SSHMON_ROOT="{root}" source "{root}/scripts/lib/dual-track.sh" && sshmon_verify_bundle_track "{target}" direct --team KFP79FTT2F'],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_team_reject.returncode, 0, "--team must reject ad-hoc / wrong-team bundle")

            mas_app = create_stub_app(root, configuration="Release", include_widget=False, include_helpers=False)
            bad_mas = work / "bad-mas.entitlements"
            bad_mas.write_bytes(
                plistlib.dumps(
                    {
                        "com.apple.security.app-sandbox": "false",
                        "com.apple.security.network.client": True,
                        "com.apple.security.network.server": True,
                        "com.apple.security.files.user-selected.read-write": True,
                        "com.apple.security.files.bookmarks.app-scope": True,
                    }
                )
            )
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--entitlements", str(bad_mas), str(mas_app)], check=True)
            r_bad_mas = subprocess.run(
                ["bash", "-c", f'SSHMON_ROOT="{root}" source "{root}/scripts/lib/dual-track.sh" && sshmon_verify_bundle_track "{mas_app}" mas'],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_bad_mas.returncode, 0)

    def test_live_repo_invariants_and_pbxproj_matrix(self) -> None:
        self.assertFalse(hasattr(self.mod, "MACOS_MAS_ENTITLEMENTS"))
        line_count = len(SYNC_SCRIPT.read_text(encoding="utf-8").splitlines())
        self.assertLessEqual(line_count, 380, f"sync-signing-config.py should stay concise (<= 380 lines), got {line_count}")

        pbx_path = REPO_ROOT / "SSHMon.xcodeproj" / "project.pbxproj"
        pbx_data = self.mod.load_pbxproj_json(pbx_path)
        for target in ("SSHMonApp", "SSHMonAskpass", "SSHMonWidget", "SSHMonAppTests", "SSHMonIOS", "SSHMonIOSWidget"):
            for cfg in ("Debug", "Release"):
                settings = self.mod.read_pbxproj_target_settings(pbx_path, target, cfg, pbx_data=pbx_data)
                self.assertEqual(settings.get("DEVELOPMENT_TEAM"), "KFP79FTT2F", f"{target} ({cfg}) missing DEVELOPMENT_TEAM=KFP79FTT2F")

        self.assertNotIn("com.apple.security.app-sandbox", self.mod.load_entitlements(REPO_ROOT / "Config" / "macOS.entitlements"))
        self.assertIs(self.mod.load_entitlements(REPO_ROOT / "Config" / "macOS-MAS.entitlements").get("com.apple.security.app-sandbox"), True)
        self.assertIs(self.mod.load_entitlements(REPO_ROOT / "Config" / "macOSWidget.entitlements").get("com.apple.security.app-sandbox"), True)


if __name__ == "__main__":
    unittest.main()

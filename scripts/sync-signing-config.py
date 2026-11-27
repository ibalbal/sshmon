#!/usr/bin/env python3
"""Sync local signing overrides from Config/Local.xcconfig into gitignored .build/XcodeConfig/.

Never mutates SSHMon.xcodeproj or tracked source files.
"""
from __future__ import annotations
import os
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
from_xcode_preaction = "--xcode-preaction" in sys.argv[1:]
platform_name = os.environ.get("PLATFORM_NAME", "").lower()
is_mobile_or_watch = bool(
    os.environ.get("IOS_DESTINATION")
    or os.environ.get("WATCH_DESTINATION")
    or platform_name.startswith(("iphone", "watch"))
)
local = ROOT / "Config" / "Local.xcconfig"
local_text = local.read_text(encoding="utf-8") if local.exists() else ""

def local_file_override(key: str) -> tuple[bool, str]:
    for line in local_text.splitlines():
        line = line.partition("//")[0]
        match = re.fullmatch(r"\s*" + key + r"\s*=\s*(.*?)\s*", line)
        if match:
            return True, match.group(1).strip().strip('"')
    return False, ""

def local_override(key: str) -> tuple[bool, str]:
    if key in os.environ:
        return True, os.environ[key].strip()
    return local_file_override(key)

def local_setting(key: str) -> str:
    return local_override(key)[1]

def is_disabled_flag(raw: str) -> bool:
    return raw.strip().upper() in ("NO", "0", "FALSE", "OFF")

MACOS_MAS_ENTITLEMENTS: dict[str, object] = {
    "com.apple.security.app-sandbox": True,
    "com.apple.security.network.client": True,
    "com.apple.security.network.server": True,
    "com.apple.security.files.user-selected.read-write": True,
    "com.apple.security.files.bookmarks.app-scope": True,
}

has_mas_build, mas_build_raw = local_override("SSHMON_MAS_BUILD")
mas_build = not (has_mas_build and is_disabled_flag(mas_build_raw))
local_has_mas_build, local_mas_build_raw = local_file_override("SSHMON_MAS_BUILD")
local_mas_disabled = local_has_mas_build and is_disabled_flag(local_mas_build_raw)

team, group = local_setting("DEVELOPMENT_TEAM"), local_setting("SSHMON_APP_GROUP")
if group and (not re.fullmatch(r"[A-Z0-9]{10}", team) or not group.startswith(team + ".") or "$" in group):
    raise SystemExit("macOS App Group 必须使用你的真实 Team ID 前缀；请配置 Config/Local.xcconfig 中的 DEVELOPMENT_TEAM 和 SSHMON_APP_GROUP。")
if (
    not from_xcode_preaction
    and os.environ.get("CODE_SIGNING_ALLOWED") == "YES"
    and not is_mobile_or_watch
    and (not team or not group)
):
    raise SystemExit("签名小组件构建需要真实 DEVELOPMENT_TEAM 与 SSHMON_APP_GROUP；请先配置 Config/Local.xcconfig。")

entitlement_directory = ROOT / ".build" / "XcodeConfig"
entitlement_directory.mkdir(parents=True, exist_ok=True)
signing_xcconfig = entitlement_directory / "Signing.xcconfig"
signing_lines: list[str] = []

macos_entitlements: dict[str, object] = dict(MACOS_MAS_ENTITLEMENTS) if mas_build else {}
if group:
    macos_entitlements["com.apple.security.application-groups"] = [group]
(entitlement_directory / "macOS.entitlements").write_bytes(plistlib.dumps(macos_entitlements))

widget_entitlements: dict[str, object] = {"com.apple.security.app-sandbox": True}
if group:
    widget_entitlements["com.apple.security.application-groups"] = [group]
(entitlement_directory / "macOSWidget.entitlements").write_bytes(plistlib.dumps(widget_entitlements))

if not mas_build:
    signing_lines.append("SSHMON_MAS_BUILD = NO")
elif local_mas_disabled:
    signing_lines.append("SSHMON_MAS_BUILD = YES")

if group or not mas_build:
    signing_lines.append("SSHMON_APP_ENTITLEMENTS = .build/XcodeConfig/macOS.entitlements")
if group:
    signing_lines.append("SSHMON_WIDGET_ENTITLEMENTS = .build/XcodeConfig/macOSWidget.entitlements")

has_ios_group, ios_group = local_override("SSHMON_IOS_GROUP")
has_ios_push, ios_push = local_override("SSHMON_IOS_PUSH")
has_ios_ts, ios_ts = local_override("SSHMON_IOS_TIME_SENSITIVE")
ios_group_empty = has_ios_group and not ios_group
ios_push_disabled = has_ios_push and is_disabled_flag(ios_push)
ios_ts_disabled = ios_push_disabled or (has_ios_ts and is_disabled_flag(ios_ts))
if ios_group_empty or ios_push_disabled or ios_ts_disabled:
    ios_override: dict = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.ios.shared"]}
    ios_widget_override: dict = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.ios.shared"]}
    if not ios_group_empty:
        ios_override["com.apple.security.application-groups"] = ["$(SSHMON_IOS_GROUP)"]
        ios_widget_override["com.apple.security.application-groups"] = ["$(SSHMON_IOS_GROUP)"]
    if not ios_push_disabled:
        ios_override["aps-environment"] = "development"
        if not ios_ts_disabled:
            ios_override["com.apple.developer.usernotifications.time-sensitive"] = True
    (entitlement_directory / "iOS.entitlements").write_bytes(plistlib.dumps(ios_override))
    (entitlement_directory / "iOSWidget.entitlements").write_bytes(plistlib.dumps(ios_widget_override))
    signing_lines.extend([
        "SSHMON_IOS_ENTITLEMENTS = .build/XcodeConfig/iOS.entitlements",
        "SSHMON_IOS_WIDGET_ENTITLEMENTS = .build/XcodeConfig/iOSWidget.entitlements",
    ])

has_watch_group, watch_group = local_override("SSHMON_WATCH_GROUP")
if has_watch_group and not watch_group:
    watch_override = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.watch.shared"]}
    for name in ["watchOS", "watchOSWidget"]:
        (entitlement_directory / f"{name}.entitlements").write_bytes(plistlib.dumps(watch_override))
    signing_lines.extend([
        "SSHMON_WATCH_ENTITLEMENTS = .build/XcodeConfig/watchOS.entitlements",
        "SSHMON_WATCH_WIDGET_ENTITLEMENTS = .build/XcodeConfig/watchOSWidget.entitlements",
    ])

if signing_lines:
    signing_xcconfig.write_text("// Generated local entitlement overrides (gitignored).\n" + "\n".join(signing_lines) + "\n", encoding="utf-8")
elif signing_xcconfig.exists():
    signing_xcconfig.unlink()

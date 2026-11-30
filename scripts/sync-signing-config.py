#!/usr/bin/env python3
"""Sync local signing and dual-track overrides from Config/Local.xcconfig into gitignored .build/XcodeConfig/.

Tracks:
  - Track A (MAS Sandbox, default): SSHMON_MAS_BUILD=YES / SSHMON_TRACK=mas
      App Sandbox enabled, in-process Go core (SSHMonMobileCore), zero Contents/Helpers.
  - Track B (Direct Developer ID):  SSHMON_MAS_BUILD=NO  / SSHMON_TRACK=direct
      Non-sandboxed, Hardened Runtime + notarization ready, embeds Contents/Helpers.

Never mutates SSHMon.xcodeproj, Config/Local.xcconfig, or any tracked source file.
"""
from __future__ import annotations
import os
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
LOCAL_XCCONFIG = ROOT / "Config" / "Local.xcconfig"
ENTITLEMENT_DIR = ROOT / ".build" / "XcodeConfig"
SIGNING_XCCONFIG = ENTITLEMENT_DIR / "Signing.xcconfig"

TRUTHY_FLAGS = {"YES", "1", "TRUE", "ON"}
FALSY_FLAGS = {"NO", "0", "FALSE", "OFF"}

MACOS_MAS_ENTITLEMENTS: dict[str, object] = {
    "com.apple.security.app-sandbox": True,
    "com.apple.security.network.client": True,
    "com.apple.security.network.server": True,
    "com.apple.security.files.user-selected.read-write": True,
    "com.apple.security.files.bookmarks.app-scope": True,
}


def parse_args(argv: list[str]) -> tuple[bool, str | None, bool]:
    from_xcode_preaction = False
    cli_track: str | None = None
    print_summary = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--xcode-preaction":
            from_xcode_preaction = True
        elif arg == "--print-summary":
            print_summary = True
        elif arg == "--track":
            if i + 1 >= len(argv):
                raise SystemExit("error: --track requires 'mas' or 'direct'.")
            cli_track = argv[i + 1]
            i += 1
        elif arg.startswith("--track="):
            cli_track = arg.split("=", 1)[1]
        elif arg in ("-h", "--help"):
            print(
                "Usage: python3 scripts/sync-signing-config.py [--track mas|direct] [--print-summary] [--xcode-preaction]\n"
                "Environment overrides: SSHMON_TRACK=mas|direct, SSHMON_MAS_BUILD=YES|NO, DEVELOPMENT_TEAM, SSHMON_APP_GROUP"
            )
            raise SystemExit(0)
        else:
            raise SystemExit(f"error: Unknown argument: {arg}")
        i += 1
    return from_xcode_preaction, cli_track, print_summary


def read_xcconfig_key(text: str, key: str) -> tuple[bool, str]:
    """Read a key from xcconfig content using Xcode's last-assignment-wins semantics."""
    found = False
    value = ""
    pattern = re.compile(r"\s*" + re.escape(key) + r"\s*=\s*(.*?)\s*")
    for raw_line in text.splitlines():
        line = raw_line.partition("//")[0]
        match = pattern.fullmatch(line)
        if match:
            found = True
            value = match.group(1).strip().strip('"')
    return found, value


def parse_bool_flag(name: str, raw: str) -> bool:
    upper = raw.strip().upper()
    if upper in TRUTHY_FLAGS:
        return True
    if upper in FALSY_FLAGS:
        return False
    raise SystemExit(
        f"error: Invalid value for {name}: {raw!r} (expected YES/NO, 1/0, true/false, or on/off)."
    )


def parse_track(name: str, raw: str) -> bool:
    lower = raw.strip().lower()
    if lower == "mas":
        return True
    if lower == "direct":
        return False
    raise SystemExit(f"error: Invalid value for {name}: {raw!r} (expected 'mas' or 'direct').")


def is_disabled_flag(raw: str) -> bool:
    return raw.strip().upper() in FALSY_FLAGS


def resolve_mas_build(
    *,
    cli_track: str | None,
    from_xcode_preaction: bool,
    local_text: str,
    prev_signing_text: str,
) -> tuple[bool, bool, str]:
    """Return (mas_build, local_has_mas_setting, local_raw_mas_value)."""
    local_has_mas, local_mas_raw = read_xcconfig_key(local_text, "SSHMON_MAS_BUILD")
    local_has_track, local_track_raw = read_xcconfig_key(local_text, "SSHMON_TRACK")

    local_mas_val: bool | None = None
    if local_has_mas and local_mas_raw:
        local_mas_val = parse_bool_flag("SSHMON_MAS_BUILD (Config/Local.xcconfig)", local_mas_raw)
    local_track_val: bool | None = None
    if local_has_track and local_track_raw:
        local_track_val = parse_track("SSHMON_TRACK (Config/Local.xcconfig)", local_track_raw)
    if local_mas_val is not None and local_track_val is not None and local_mas_val != local_track_val:
        raise SystemExit(
            f"error: Conflicting Config/Local.xcconfig settings: SSHMON_TRACK={local_track_raw} vs SSHMON_MAS_BUILD={local_mas_raw}."
        )
    local_effective = local_mas_val if local_mas_val is not None else local_track_val

    if cli_track is not None:
        return parse_track("--track", cli_track), local_has_mas, local_mas_raw

    env_mas_raw = os.environ.get("SSHMON_MAS_BUILD", "").strip()
    env_track_raw = os.environ.get("SSHMON_TRACK", "").strip()

    if from_xcode_preaction:
        # In Xcode Scheme Pre-Actions, EnvironmentBuildable exports target build settings into os.environ,
        # which can echo a stale SSHMON_MAS_BUILD from the previous .build/XcodeConfig/Signing.xcconfig.
        prev_has_mas, prev_mas_raw = read_xcconfig_key(prev_signing_text, "SSHMON_MAS_BUILD")
        prev_mas_val = parse_bool_flag("previous Signing.xcconfig SSHMON_MAS_BUILD", prev_mas_raw) if (prev_has_mas and prev_mas_raw) else None
        env_mas_val = parse_bool_flag("SSHMON_MAS_BUILD", env_mas_raw) if env_mas_raw else None
        env_track_val = parse_track("SSHMON_TRACK", env_track_raw) if env_track_raw else None

        if env_track_val is not None:
            if env_mas_val is not None and env_mas_val != env_track_val and env_mas_val != prev_mas_val:
                raise SystemExit(
                    f"error: Conflicting settings: SSHMON_TRACK={env_track_raw} vs SSHMON_MAS_BUILD={env_mas_raw}."
                )
            return env_track_val, local_has_mas, local_mas_raw

        # If os.environ matches stale Signing.xcconfig, trust Config/Local.xcconfig (or Base.xcconfig default YES)
        # so Xcode GUI never gets trapped in a previous CLI build's track.
        if prev_mas_val is not None and env_mas_val == prev_mas_val:
            return (local_effective if local_effective is not None else True), local_has_mas, local_mas_raw

        if local_effective is not None:
            # Explicit raw `xcodebuild SSHMON_MAS_BUILD=...` overriding Local.xcconfig differs from Local.xcconfig.
            if env_mas_val is not None and env_mas_val != local_effective:
                return env_mas_val, local_has_mas, local_mas_raw
            return local_effective, local_has_mas, local_mas_raw

        if env_mas_val is not None:
            return env_mas_val, local_has_mas, local_mas_raw
        return True, local_has_mas, local_mas_raw

    # Direct CLI invocation: env overrides Config/Local.xcconfig > Base.xcconfig default (YES).
    env_mas_val = parse_bool_flag("SSHMON_MAS_BUILD", env_mas_raw) if env_mas_raw else None
    env_track_val = parse_track("SSHMON_TRACK", env_track_raw) if env_track_raw else None
    if env_mas_val is not None and env_track_val is not None and env_mas_val != env_track_val:
        raise SystemExit(
            f"error: Conflicting environment settings: SSHMON_TRACK={env_track_raw} vs SSHMON_MAS_BUILD={env_mas_raw}."
        )
    if env_mas_val is not None:
        return env_mas_val, local_has_mas, local_mas_raw
    if env_track_val is not None:
        return env_track_val, local_has_mas, local_mas_raw
    if local_effective is not None:
        return local_effective, local_has_mas, local_mas_raw
    return True, local_has_mas, local_mas_raw


def main() -> None:
    from_xcode_preaction, cli_track, print_summary = parse_args(sys.argv[1:])

    # Wrapper scripts (build-xcode.sh, build-ios.sh, build-watch.sh, test-all.sh) invoke
    # sync-signing-config.py explicitly right before xcodebuild and set SSHMON_SKIP_PREACTION_SYNC=1
    # so the Scheme Pre-Action does not redundantly re-sync or overwrite CLI overrides.
    if from_xcode_preaction and os.environ.get("SSHMON_SKIP_PREACTION_SYNC") == "1":
        return

    platform_name = os.environ.get("PLATFORM_NAME", "").lower()
    is_mobile_or_watch = bool(
        os.environ.get("IOS_DESTINATION")
        or os.environ.get("WATCH_DESTINATION")
        or platform_name.startswith(("iphone", "watch"))
    )

    local_text = LOCAL_XCCONFIG.read_text(encoding="utf-8") if LOCAL_XCCONFIG.exists() else ""
    prev_signing_text = SIGNING_XCCONFIG.read_text(encoding="utf-8") if SIGNING_XCCONFIG.exists() else ""

    def local_override(key: str) -> tuple[bool, str]:
        if from_xcode_preaction:
            found, val = read_xcconfig_key(local_text, key)
            if found:
                return True, val
            if key in os.environ and os.environ[key].strip():
                return True, os.environ[key].strip()
            return False, ""
        if key in os.environ:
            return True, os.environ[key].strip()
        return read_xcconfig_key(local_text, key)

    def local_setting(key: str) -> str:
        return local_override(key)[1]

    mas_build, local_has_mas_build, local_mas_build_raw = resolve_mas_build(
        cli_track=cli_track,
        from_xcode_preaction=from_xcode_preaction,
        local_text=local_text,
        prev_signing_text=prev_signing_text,
    )

    team, group = local_setting("DEVELOPMENT_TEAM"), local_setting("SSHMON_APP_GROUP")
    if group and (not re.fullmatch(r"[A-Z0-9]{10}", team) or not group.startswith(team + ".") or "$" in group):
        raise SystemExit(
            "macOS App Group 必须使用你的真实 Team ID 前缀；请配置 Config/Local.xcconfig 中的 DEVELOPMENT_TEAM 和 SSHMON_APP_GROUP。"
        )
    if (
        not from_xcode_preaction
        and os.environ.get("CODE_SIGNING_ALLOWED") == "YES"
        and not is_mobile_or_watch
        and (not team or not group)
    ):
        raise SystemExit("签名小组件构建需要真实 DEVELOPMENT_TEAM 与 SSHMON_APP_GROUP；请先配置 Config/Local.xcconfig。")

    ENTITLEMENT_DIR.mkdir(parents=True, exist_ok=True)
    signing_lines: list[str] = []

    macos_entitlements: dict[str, object] = dict(MACOS_MAS_ENTITLEMENTS) if mas_build else {}
    if group:
        macos_entitlements["com.apple.security.application-groups"] = [group]
    (ENTITLEMENT_DIR / "macOS.entitlements").write_bytes(plistlib.dumps(macos_entitlements))

    widget_entitlements: dict[str, object] = {"com.apple.security.app-sandbox": True}
    if group:
        widget_entitlements["com.apple.security.application-groups"] = [group]
    (ENTITLEMENT_DIR / "macOSWidget.entitlements").write_bytes(plistlib.dumps(widget_entitlements))

    if not mas_build:
        signing_lines.append("SSHMON_MAS_BUILD = NO")
    elif local_has_mas_build and local_mas_build_raw.strip() != "YES":
        # Override Local.xcconfig when it had NO or non-canonical truthy values (e.g. "yes"/"true"/"1")
        # so $(SSHMON_MAS_SWIFT_FLAGS_$(SSHMON_MAS_BUILD)) resolves to SSHMON_MAS.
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
        ios_override: dict[str, object] = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.ios.shared"]}
        ios_widget_override: dict[str, object] = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.ios.shared"]}
        if not ios_group_empty:
            ios_override["com.apple.security.application-groups"] = ["$(SSHMON_IOS_GROUP)"]
            ios_widget_override["com.apple.security.application-groups"] = ["$(SSHMON_IOS_GROUP)"]
        if not ios_push_disabled:
            ios_override["aps-environment"] = "development"
            if not ios_ts_disabled:
                ios_override["com.apple.developer.usernotifications.time-sensitive"] = True
        (ENTITLEMENT_DIR / "iOS.entitlements").write_bytes(plistlib.dumps(ios_override))
        (ENTITLEMENT_DIR / "iOSWidget.entitlements").write_bytes(plistlib.dumps(ios_widget_override))
        signing_lines.extend([
            "SSHMON_IOS_ENTITLEMENTS = .build/XcodeConfig/iOS.entitlements",
            "SSHMON_IOS_WIDGET_ENTITLEMENTS = .build/XcodeConfig/iOSWidget.entitlements",
        ])
    else:
        for stale in ("iOS.entitlements", "iOSWidget.entitlements"):
            stale_path = ENTITLEMENT_DIR / stale
            if stale_path.exists():
                stale_path.unlink()

    has_watch_group, watch_group = local_override("SSHMON_WATCH_GROUP")
    if has_watch_group and not watch_group:
        watch_override: dict[str, object] = {"keychain-access-groups": ["$(AppIdentifierPrefix)com.sshmon.watch.shared"]}
        for name in ("watchOS", "watchOSWidget"):
            (ENTITLEMENT_DIR / f"{name}.entitlements").write_bytes(plistlib.dumps(watch_override))
        signing_lines.extend([
            "SSHMON_WATCH_ENTITLEMENTS = .build/XcodeConfig/watchOS.entitlements",
            "SSHMON_WATCH_WIDGET_ENTITLEMENTS = .build/XcodeConfig/watchOSWidget.entitlements",
        ])
    else:
        for stale in ("watchOS.entitlements", "watchOSWidget.entitlements"):
            stale_path = ENTITLEMENT_DIR / stale
            if stale_path.exists():
                stale_path.unlink()

    if signing_lines:
        SIGNING_XCCONFIG.write_text(
            "// Generated local entitlement & track overrides (gitignored).\n" + "\n".join(signing_lines) + "\n",
            encoding="utf-8",
        )
    elif SIGNING_XCCONFIG.exists():
        SIGNING_XCCONFIG.unlink()

    if print_summary:
        track = "mas" if mas_build else "direct"
        ent_path = ".build/XcodeConfig/macOS.entitlements" if (group or not mas_build) else "Config/macOS.entitlements"
        print(
            f"track={track} SSHMON_MAS_BUILD={'YES' if mas_build else 'NO'} "
            f"sandbox={'YES' if mas_build else 'NO'} app_group={group or '(none)'} entitlements={ent_path}"
        )


if __name__ == "__main__":
    main()

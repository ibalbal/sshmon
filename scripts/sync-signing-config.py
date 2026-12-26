#!/usr/bin/env python3
"""Sync local signing and dual-track overrides into gitignored .build/XcodeConfig/.

Tracks:
  - Direct Developer ID (default): SSHMON_MAS_BUILD=NO  — non-sandboxed (Config/macOS.entitlements).
  - MAS Sandbox (opt-in):          SSHMON_MAS_BUILD=YES — App Sandbox (Config/macOS-MAS.entitlements).

Single source of truth: loads real tracked Config/*.entitlements plists (never hardcodes capability dicts)
and leaves SSHMON_*_ENTITLEMENTS pointing directly to Config/*.entitlements unless a local override changes them.
Never mutates SSHMon.xcodeproj, Config/Local.xcconfig, or any tracked source file.
"""
from __future__ import annotations

import argparse
import copy
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TRUTHY_FLAGS = {"YES", "1", "TRUE", "ON"}
FALSY_FLAGS = {"NO", "0", "FALSE", "OFF"}
TEAM_ID_RE = re.compile(r"^[A-Z0-9]{10}$")
MACRO_RE = re.compile(r"\$\(([A-Za-z0-9_]+)\)|\$\{([A-Za-z0-9_]+)\}")
XCCONFIG_LINE_RE = re.compile(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*")


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Sync AirTTY local signing & dual-track config into .build/XcodeConfig/.")
    for flag in ("--xcode-preaction", "--print-summary", "--print-team", "--print-app-group"):
        p.add_argument(flag, action="store_true")
    p.add_argument("--track", dest="cli_track", default=None)
    p.add_argument("--team", dest="cli_team", default=None)
    for flag in ("--target", "--configuration", "--render-entitlements", "--output", "--bundle-id"):
        p.add_argument(flag, default="")
    p.add_argument("--root", type=lambda s: pathlib.Path(s).resolve(), default=ROOT)
    ns = p.parse_args(argv)
    if ns.cli_team is not None and not ns.cli_team.strip():
        raise SystemExit("error: --team requires a non-empty 10-character Apple Team ID.")
    return ns


def parse_xcconfig(text: str) -> dict[str, str]:
    settings: dict[str, str] = {}
    for raw_line in text.splitlines():
        m = XCCONFIG_LINE_RE.fullmatch(raw_line.partition("//")[0])
        if m:
            settings[m.group(1)] = m.group(2).strip().strip('"')
    return settings


def parse_bool_flag(name: str, raw: str) -> bool:
    u = raw.strip().upper()
    if u in TRUTHY_FLAGS or u in FALSY_FLAGS:
        return u in TRUTHY_FLAGS
    raise SystemExit(f"error: Invalid value for {name}: {raw!r} (expected YES/NO, 1/0, true/false, or on/off).")


def parse_track(name: str, raw: str) -> bool:
    low = raw.strip().lower()
    if low in ("mas", "direct"):
        return low == "mas"
    raise SystemExit(f"error: Invalid value for {name}: {raw!r} (expected 'direct' or 'mas').")


def validate_team_id(team: str) -> str:
    s = team.strip()
    if s and not TEAM_ID_RE.fullmatch(s):
        raise SystemExit(f"error: Invalid DEVELOPMENT_TEAM {s!r} (expected 10-character Apple Team ID [A-Z0-9]{{10}}).")
    return s


def load_pbxproj_json(pbxproj_path: pathlib.Path) -> dict[str, object] | None:
    if not pbxproj_path.exists():
        return None
    proc = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(pbxproj_path)], capture_output=True, text=True)
    if proc.returncode != 0:
        raise SystemExit(f"error: Failed to parse {pbxproj_path}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def read_pbxproj_target_settings(pbxproj_path: pathlib.Path, target_name: str, configuration: str = "", pbx_data: dict[str, object] | None = None) -> dict[str, str]:
    """Read string build settings for a target (project overlaid by target) from project.pbxproj."""
    data = pbx_data if pbx_data is not None else load_pbxproj_json(pbxproj_path)
    objects = data.get("objects", {}) if isinstance(data, dict) else {}
    project = objects.get(str(data.get("rootObject", "")), {}) if isinstance(objects, dict) and isinstance(data, dict) else {}
    if not isinstance(objects, dict) or not isinstance(project, dict):
        return {}

    def pick(cfg_list_id: str) -> dict[str, str]:
        cfg_list = objects.get(cfg_list_id, {})
        cfg_ids = cfg_list.get("buildConfigurations", []) if isinstance(cfg_list, dict) else []
        cfgs = [objects[c] for c in cfg_ids if c in objects and isinstance(objects[c], dict)]
        if configuration:
            cfgs = [c for c in cfgs if str(c.get("name", "")).lower() == configuration.strip().lower()] or cfgs
        raw = cfgs[0].get("buildSettings", {}) if cfgs else {}
        return {k: v.strip() for k, v in raw.items() if isinstance(v, str) and "$(inherited)" not in v and "[" not in k} if isinstance(raw, dict) else {}

    merged = pick(str(project.get("buildConfigurationList", "")))
    targets = project.get("targets", [])
    if isinstance(targets, list):
        for tid in targets:
            t = objects.get(tid, {})
            if isinstance(t, dict) and t.get("name") == target_name:
                merged.update(pick(str(t.get("buildConfigurationList", ""))))
                return merged
        if not merged.get("DEVELOPMENT_TEAM"):
            for tid in targets:
                t = objects.get(tid, {})
                team = pick(str(t.get("buildConfigurationList", ""))).get("DEVELOPMENT_TEAM", "") if isinstance(t, dict) else ""
                if team:
                    merged["DEVELOPMENT_TEAM"] = team
                    break
    return merged


def expand_macros(raw: str, settings: dict[str, str], *, strict: bool = False) -> str:
    rendered = raw
    for _ in range(12):
        changed = False

        def repl(m: re.Match[str]) -> str:
            nonlocal changed
            key = m.group(1) or m.group(2)
            if key and key in settings and settings[key] != m.group(0):
                changed = True
                return settings[key]
            return m.group(0)

        rendered = MACRO_RE.sub(repl, rendered)
        if not changed:
            break
    if strict and MACRO_RE.search(rendered):
        raise SystemExit(f"error: Unexpanded Xcode macro in entitlements value: {rendered!r} (from {raw!r}).")
    return rendered


def expand_plist_value(value: object, settings: dict[str, str], *, strict: bool = False) -> object:
    if isinstance(value, dict):
        return {k: expand_plist_value(v, settings, strict=strict) for k, v in value.items()}
    if isinstance(value, list):
        return [expand_plist_value(v, settings, strict=strict) for v in value]
    return expand_macros(value, settings, strict=strict) if isinstance(value, str) else value


def resolve_development_team(*, cli_team: str | None, local_settings: dict[str, str], base_settings: dict[str, str], pbx_settings: dict[str, str], from_xcode_preaction: bool, target_name: str) -> str:
    """Resolve DEVELOPMENT_TEAM: CLI -> env -> Local.xcconfig -> project.pbxproj -> Base.xcconfig."""
    if cli_team is not None:
        return validate_team_id(cli_team)
    local_team = local_settings.get("DEVELOPMENT_TEAM", "").strip()
    if from_xcode_preaction and "DEVELOPMENT_TEAM" in os.environ:
        xcode_team = os.environ["DEVELOPMENT_TEAM"].strip()
        if local_team and xcode_team and local_team != xcode_team:
            print(f"warning: Config/Local.xcconfig sets DEVELOPMENT_TEAM={local_team}, but Xcode target {target_name} resolved DEVELOPMENT_TEAM={xcode_team}; using {xcode_team}.", file=sys.stderr)
        return validate_team_id(xcode_team)
    for cand in (os.environ.get("DEVELOPMENT_TEAM", "").strip(), local_team, pbx_settings.get("DEVELOPMENT_TEAM", "").strip(), base_settings.get("DEVELOPMENT_TEAM", "").strip()):
        if cand:
            return validate_team_id(cand)
    return ""


def resolve_mas_build(*, cli_track: str | None, from_xcode_preaction: bool, local_settings: dict[str, str], prev_signing: dict[str, str]) -> tuple[bool, bool, str]:
    local_has_mas, local_mas_raw = "SSHMON_MAS_BUILD" in local_settings, local_settings.get("SSHMON_MAS_BUILD", "")
    local_track_raw = local_settings.get("SSHMON_TRACK", "")
    local_mas = parse_bool_flag("SSHMON_MAS_BUILD (Config/Local.xcconfig)", local_mas_raw) if local_mas_raw else None
    local_track = parse_track("SSHMON_TRACK (Config/Local.xcconfig)", local_track_raw) if local_track_raw else None
    if local_mas is not None and local_track is not None and local_mas != local_track:
        raise SystemExit(f"error: Conflicting Config/Local.xcconfig settings: SSHMON_TRACK={local_track_raw} vs SSHMON_MAS_BUILD={local_mas_raw}.")
    local_eff = local_mas if local_mas is not None else local_track
    if cli_track is not None:
        return parse_track("--track", cli_track), local_has_mas, local_mas_raw

    env_mas_raw, env_track_raw = os.environ.get("SSHMON_MAS_BUILD", "").strip(), os.environ.get("SSHMON_TRACK", "").strip()
    env_mas = parse_bool_flag("SSHMON_MAS_BUILD", env_mas_raw) if env_mas_raw else None
    env_track = parse_track("SSHMON_TRACK", env_track_raw) if env_track_raw else None
    if from_xcode_preaction:
        prev_raw = prev_signing.get("SSHMON_MAS_BUILD", "")
        prev_val = parse_bool_flag("previous Signing.xcconfig SSHMON_MAS_BUILD", prev_raw) if prev_raw else None
        if env_track is not None:
            if env_mas is not None and env_mas != env_track and env_mas != prev_val:
                raise SystemExit(f"error: Conflicting settings: SSHMON_TRACK={env_track_raw} vs SSHMON_MAS_BUILD={env_mas_raw}.")
            return env_track, local_has_mas, local_mas_raw
        if prev_val is not None and env_mas == prev_val:
            return (local_eff if local_eff is not None else False), local_has_mas, local_mas_raw
        if local_eff is not None:
            return (env_mas if (env_mas is not None and env_mas != local_eff) else local_eff), local_has_mas, local_mas_raw
        return (env_mas if env_mas is not None else False), local_has_mas, local_mas_raw

    if env_mas is not None and env_track is not None and env_mas != env_track:
        raise SystemExit(f"error: Conflicting environment settings: SSHMON_TRACK={env_track_raw} vs SSHMON_MAS_BUILD={env_mas_raw}.")
    return next((v for v in (env_mas, env_track, local_eff) if v is not None), False), local_has_mas, local_mas_raw


def load_entitlements(path: pathlib.Path) -> dict[str, object]:
    if not path.exists():
        raise SystemExit(f"error: Missing entitlements file: {path}")
    data = plistlib.loads(path.read_bytes())
    if not isinstance(data, dict):
        raise SystemExit(f"error: Entitlements plist root must be a dictionary: {path}")
    return dict(data)


def merge_app_group(base: dict[str, object], group: str, settings: dict[str, str]) -> dict[str, object]:
    merged = copy.deepcopy(base)
    if not group:
        return merged
    existing = merged.get("com.apple.security.application-groups")
    groups: list[str] = [x for x in (existing if isinstance(existing, list) else []) if isinstance(x, str)]
    deduped = list(dict.fromkeys(groups))
    seen_expanded = {expand_macros(x, settings).strip() for x in deduped}
    if group not in deduped and group not in seen_expanded:
        deduped.append(group)
    merged["com.apple.security.application-groups"] = deduped
    return merged


def is_valid_app_group(group: str, team: str) -> bool:
    if not group or "$" in group or any(c.isspace() for c in group):
        return False
    return (group.startswith("group.") and len(group) > 6) or bool(TEAM_ID_RE.fullmatch(team) and group.startswith(f"{team}.") and len(group) > len(team) + 1)


def discover_shared_app_group(app_ent: dict[str, object], app_eff: dict[str, str], widget_ent: dict[str, object], widget_eff: dict[str, str], team: str) -> str:
    def extract(ent: dict[str, object], eff: dict[str, str]) -> list[str]:
        raw = ent.get("com.apple.security.application-groups")
        return [expand_macros(x.strip(), eff).strip() for x in raw if isinstance(x, str) and x.strip()] if isinstance(raw, list) else []

    w_set = set(extract(widget_ent, widget_eff))
    return next((g for g in extract(app_ent, app_eff) if g in w_set and is_valid_app_group(g, team)), "")


def write_or_clean_override(ent_dir: pathlib.Path, filename: str, xcconfig_key: str, base: dict[str, object], merged: dict[str, object], signing_lines: list[str]) -> bool:
    override = ent_dir / filename
    if merged != base:
        ent_dir.mkdir(parents=True, exist_ok=True)
        override.write_bytes(plistlib.dumps(merged))
        signing_lines.append(f"{xcconfig_key} = .build/XcodeConfig/{filename}")
        return True
    if override.exists():
        override.unlink()
    return False


def main() -> None:
    ns = parse_args(sys.argv[1:])
    if ns.xcode_preaction and os.environ.get("SSHMON_SKIP_PREACTION_SYNC") == "1":
        return

    is_ios = bool(os.environ.get("IOS_DESTINATION") or os.environ.get("PLATFORM_NAME", "").lower().startswith("iphone"))
    target_name = ns.target.strip() or ("SSHMonIOS" if is_ios else "SSHMonApp")
    configuration = ns.configuration.strip() or os.environ.get("CONFIGURATION", "").strip()
    config_dir, ent_dir = ns.root / "Config", ns.root / ".build" / "XcodeConfig"
    signing_xcconfig = ent_dir / "Signing.xcconfig"

    base_settings = parse_xcconfig((config_dir / "Base.xcconfig").read_text(encoding="utf-8")) if (config_dir / "Base.xcconfig").exists() else {}
    local_settings = parse_xcconfig((config_dir / "Local.xcconfig").read_text(encoding="utf-8")) if (config_dir / "Local.xcconfig").exists() else {}
    prev_signing = parse_xcconfig(signing_xcconfig.read_text(encoding="utf-8")) if signing_xcconfig.exists() else {}
    pbx_path = ns.root / "SSHMon.xcodeproj" / "project.pbxproj"
    pbx_data = load_pbxproj_json(pbx_path)
    pbx_settings = read_pbxproj_target_settings(pbx_path, target_name, configuration, pbx_data=pbx_data)

    team = resolve_development_team(cli_team=ns.cli_team, local_settings=local_settings, base_settings=base_settings, pbx_settings=pbx_settings, from_xcode_preaction=ns.xcode_preaction, target_name=target_name)
    if ns.print_team:
        if team: print(team)
        return

    mas_build, local_has_mas, local_mas_raw = resolve_mas_build(cli_track=ns.cli_track, from_xcode_preaction=ns.xcode_preaction, local_settings=local_settings, prev_signing=prev_signing)

    def make_eff(t_pbx: dict[str, str], *, include_prev: bool, bundle_id: str = "", resolved_group: str = "") -> dict[str, str]:
        d = {**base_settings, **t_pbx, **local_settings, **(prev_signing if include_prev else {}), "CONFIGURATION": configuration or "Debug", "SSHMON_MAS_BUILD": "YES" if mas_build else "NO"}
        if not ns.xcode_preaction:
            d.update({k: v.strip() for k, v in os.environ.items() if k in d or k.startswith(("SSHMON_", "AIRTTY_"))})
        if team:
            d.update({"DEVELOPMENT_TEAM": team, "TeamIdentifierPrefix": f"{team}.", "AppIdentifierPrefix": f"{team}."})
        bid = bundle_id.strip() or (expand_macros(d["PRODUCT_BUNDLE_IDENTIFIER"], d) if "PRODUCT_BUNDLE_IDENTIFIER" in d else "")
        if bid:
            d["PRODUCT_BUNDLE_IDENTIFIER"] = d["CFBundleIdentifier"] = bid
        if resolved_group:
            d["SSHMON_APP_GROUP"] = resolved_group
        return d

    def local_override(key: str) -> tuple[bool, str]:
        if ns.xcode_preaction:
            if key in local_settings:
                return True, local_settings[key]
            val = os.environ.get(key, "").strip()
            return (True, val) if (val and not (key == "SSHMON_APP_GROUP" and val == prev_signing.get(key, ""))) else (False, "")
        return (True, os.environ[key].strip()) if key in os.environ else ((True, local_settings[key]) if key in local_settings else (False, ""))

    app_eff = make_eff(read_pbxproj_target_settings(pbx_path, "SSHMonApp", configuration, pbx_data=pbx_data), include_prev=False)
    widget_eff = make_eff(read_pbxproj_target_settings(pbx_path, "SSHMonWidget", configuration, pbx_data=pbx_data), include_prev=False)
    has_group, raw_group = local_override("SSHMON_APP_GROUP")
    explicit_group = expand_macros(raw_group, app_eff).strip() if (has_group and raw_group) else ""
    if explicit_group and not is_valid_app_group(explicit_group, team):
        raise SystemExit("macOS App Group 必须使用真实 10 位 Team ID 前缀（或 group.<id>）；请检查 DEVELOPMENT_TEAM 与 SSHMON_APP_GROUP。")
    if explicit_group:
        app_eff["SSHMON_APP_GROUP"] = widget_eff["SSHMON_APP_GROUP"] = explicit_group

    if ns.render_entitlements:
        if not ns.output:
            raise SystemExit("error: --render-entitlements requires --output <path>.")
        render_eff = make_eff(pbx_settings, include_prev=True, bundle_id=ns.bundle_id, resolved_group=explicit_group or prev_signing.get("SSHMON_APP_GROUP", ""))
        rendered = expand_plist_value(load_entitlements(pathlib.Path(ns.render_entitlements)), render_eff, strict=True)
        out = pathlib.Path(ns.output)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(plistlib.dumps(rendered))
        print(len(rendered) if isinstance(rendered, dict) else 0)
        return

    app_base_rel = "Config/macOS-MAS.entitlements" if mas_build else "Config/macOS.entitlements"
    app_base, widget_base = load_entitlements(ns.root / app_base_rel), load_entitlements(config_dir / "macOSWidget.entitlements")
    derived_group = "" if explicit_group else discover_shared_app_group(app_base, app_eff, widget_base, widget_eff, team)
    effective_group = explicit_group or derived_group

    if ns.print_app_group:
        if effective_group: print(effective_group)
        return

    if not ns.xcode_preaction and os.environ.get("CODE_SIGNING_ALLOWED") == "YES" and not is_ios and not TEAM_ID_RE.fullmatch(team):
        raise SystemExit("签名构建需要有效的 10 位 DEVELOPMENT_TEAM；请在 Xcode Signing & Capabilities 中选择团队或配置 Config/Local.xcconfig。")
    if not mas_build and "com.apple.security.app-sandbox" in app_base:
        raise SystemExit("error: Direct track entitlements (Config/macOS.entitlements) must NOT contain com.apple.security.app-sandbox.")
    if mas_build and app_base.get("com.apple.security.app-sandbox") is not True:
        raise SystemExit("error: MAS track entitlements (Config/macOS-MAS.entitlements) must set com.apple.security.app-sandbox = true.")
    if widget_base.get("com.apple.security.app-sandbox") is not True:
        raise SystemExit("error: macOS Widget entitlements (Config/macOSWidget.entitlements) must set com.apple.security.app-sandbox = true.")

    macos_merged, widget_merged = merge_app_group(app_base, explicit_group, app_eff), merge_app_group(widget_base, explicit_group, widget_eff)
    if not mas_build and "com.apple.security.app-sandbox" in macos_merged:
        raise SystemExit("error: Direct track merged entitlements must NOT contain com.apple.security.app-sandbox.")

    signing_lines: list[str] = []
    if mas_build:
        signing_lines.append("SSHMON_MAS_BUILD = YES")
    elif local_has_mas and local_mas_raw.strip() != "NO":
        signing_lines.append("SSHMON_MAS_BUILD = NO")
    if derived_group or (explicit_group and (explicit_group != raw_group or "SSHMON_APP_GROUP" in os.environ)):
        signing_lines.append(f"SSHMON_APP_GROUP = {effective_group}")

    wrote_app_override = write_or_clean_override(ent_dir, "macOS.entitlements", "SSHMON_APP_ENTITLEMENTS", app_base, macos_merged, signing_lines)
    write_or_clean_override(ent_dir, "macOSWidget.entitlements", "SSHMON_WIDGET_ENTITLEMENTS", widget_base, widget_merged, signing_lines)

    ios_base, ios_widget_base = load_entitlements(config_dir / "iOS.entitlements"), load_entitlements(config_dir / "iOSWidget.entitlements")
    ios_merged, ios_widget_merged = copy.deepcopy(ios_base), copy.deepcopy(ios_widget_base)
    has_ios_g, ios_g = local_override("SSHMON_IOS_GROUP")
    has_ios_p, ios_p = local_override("SSHMON_IOS_PUSH")
    has_ios_ts, ios_ts = local_override("SSHMON_IOS_TIME_SENSITIVE")
    if has_ios_g and not ios_g:
        ios_merged.pop("com.apple.security.application-groups", None)
        ios_widget_merged.pop("com.apple.security.application-groups", None)
    if has_ios_p and ios_p.strip().upper() in FALSY_FLAGS:
        ios_merged.pop("aps-environment", None)
        ios_merged.pop("com.apple.developer.usernotifications.time-sensitive", None)
    elif has_ios_ts and ios_ts.strip().upper() in FALSY_FLAGS:
        ios_merged.pop("com.apple.developer.usernotifications.time-sensitive", None)

    write_or_clean_override(ent_dir, "iOS.entitlements", "SSHMON_IOS_ENTITLEMENTS", ios_base, ios_merged, signing_lines)
    write_or_clean_override(ent_dir, "iOSWidget.entitlements", "SSHMON_IOS_WIDGET_ENTITLEMENTS", ios_widget_base, ios_widget_merged, signing_lines)

    for stale in ("watchOS.entitlements", "watchOSWidget.entitlements", ".generated-manifest.json"):
        (ent_dir / stale).unlink(missing_ok=True)
    if signing_lines:
        ent_dir.mkdir(parents=True, exist_ok=True)
        signing_xcconfig.write_text("// Generated local entitlement & track overrides (gitignored).\n" + "\n".join(signing_lines) + "\n", encoding="utf-8")
    else:
        signing_xcconfig.unlink(missing_ok=True)
    if ns.print_summary:
        ent_path = ".build/XcodeConfig/macOS.entitlements" if wrote_app_override else app_base_rel
        print(f"track={'mas' if mas_build else 'direct'} SSHMON_MAS_BUILD={'YES' if mas_build else 'NO'} sandbox={'YES' if mas_build else 'NO'} team={team or '(none)'} app_group={effective_group or '(none)'} entitlements={ent_path}")


if __name__ == "__main__":
    main()

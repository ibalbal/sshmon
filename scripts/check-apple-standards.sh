#!/usr/bin/env bash
# Enforces Apple multiplatform Swift/SwiftUI engineering standards across SSHMon:
# 1. Xcode 16+ Buildable Folders (PBXFileSystemSynchronizedRootGroup, objectVersion >= 70)
# 2. Modular Local Swift Packages under Packages/SSHMonKit & Packages/SwiftTerm
# 3. Native Assets.xcassets & valid Localizable.xcstrings (macOS + iOS) with macOS missing-'en' baseline ceiling
# 4. File size ceiling: every Swift source file in App/{macOS,iOS,Shared,Widgets,Helpers}
#    and Packages/SSHMonKit/Sources <= 500 lines; every macOS SwiftUI View file <= 350 lines;
#    actionable warnings for pre-existing App/iOS SwiftUI views & CommandPalette files > 350 lines
# 5. Pure @Observable state management across App/ and Packages/SSHMonKit/Sources/
#    (zero legacy ObservableObject / @Published / @StateObject / @ObservedObject; excludes Packages/SwiftTerm/)
# 6. Hard-fail scan for tracked exposed 139.224.*.* addresses / Go byte tuples (RFC 5737 hygiene)
# 7. Dual-track macOS distribution invariants (Direct Developer ID default + MAS opt-in),
#    zero Apple Watch targets/configs, & plist integrity

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SSHMON_ROOT="$ROOT"
# shellcheck source=lib/dual-track.sh
source "$ROOT/scripts/lib/dual-track.sh"

cli_track=""
verify_app="${SSHMON_VERIFY_APP:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --track)
            [[ $# -ge 2 ]] || { echo "error: --track requires 'direct' or 'mas'." >&2; exit 1; }
            cli_track="$2"
            shift 2
            ;;
        --track=*)
            cli_track="${1#*=}"
            shift
            ;;
        --app)
            [[ $# -ge 2 ]] || { echo "error: --app requires a .app bundle path." >&2; exit 1; }
            verify_app="$2"
            shift 2
            ;;
        --app=*)
            verify_app="${1#*=}"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/check-apple-standards.sh [--track direct|mas] [--app <path/to/SSH Mon.app>]

Validates repository-wide Apple engineering standards and dual-track distribution invariants
(default track: direct / SSHMON_MAS_BUILD=NO).
Pass --app (or SSHMON_VERIFY_APP) to also verify a built macOS .app bundle against the selected track.
EOF
            exit 0
            ;;
        *)
            echo "error: Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

sshmon_resolve_track "$cli_track" "local"

failures=0
warnings=0
# Baseline ceiling for pre-existing untranslated macOS 'en' String Catalog entries
# (HEAD 71173fb had 61/2147; working-tree extraction baseline is 187/2273; lower toward 0 as translations land).
MACOS_MISSING_EN_BASELINE=0

echo "==> [1/7] Checking Xcode 16+ Buildable Folders project structure..."
if ! grep -qE "objectVersion = 7[0-9];" SSHMon.xcodeproj/project.pbxproj; then
    echo "FAIL: SSHMon.xcodeproj is not using Xcode 16+ objectVersion >= 70"
    failures=$((failures + 1))
fi
if ! grep -q "PBXFileSystemSynchronizedRootGroup" SSHMon.xcodeproj/project.pbxproj; then
    echo "FAIL: SSHMon.xcodeproj is missing PBXFileSystemSynchronizedRootGroup"
    failures=$((failures + 1))
fi
if [[ -f "Package.swift" || -f "scripts/generate-xcode-project.py" || -d ".swiftpm" ]]; then
    echo "FAIL: Legacy root Package.swift, .swiftpm/, or generate-xcode-project.py still exists"
    failures=$((failures + 1))
fi

echo "==> [2/7] Checking Assets.xcassets & String Catalog resources..."
for required_path in \
    "App/macOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "App/macOS/Resources/Localizable.xcstrings" \
    "App/iOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "App/iOS/Resources/Localizable.xcstrings" \
    "Packages/SSHMonKit/Package.swift" \
    "Packages/SwiftTerm/Package.swift" \
    "scripts/test-all.sh"; do
    if [[ ! -f "$required_path" ]]; then
        echo "FAIL: Missing required resource/package file: $required_path"
        failures=$((failures + 1))
    fi
done

l10n_summary="unavailable"
l10n_status=0
l10n_output="$(python3 -B - "$ROOT" "$MACOS_MISSING_EN_BASELINE" <<'PYEOF'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
macos_baseline = int(sys.argv[2])
catalogs = [
    ("macOS", root / "App/macOS/Resources/Localizable.xcstrings", macos_baseline),
    ("iOS", root / "App/iOS/Resources/Localizable.xcstrings", None),
]

errors: list[str] = []
summary_parts: list[str] = []

for label, path, baseline in catalogs:
    rel = path.relative_to(root)
    if not path.exists():
        summary_parts.append(f"{label}: missing")
        continue
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f"Invalid JSON in {rel}: {exc}")
        summary_parts.append(f"{label}: invalid JSON")
        continue
    if not isinstance(data, dict) or not isinstance(data.get("strings"), dict) or not isinstance(data.get("sourceLanguage"), str):
        errors.append(f"Malformed String Catalog schema in {rel} (expected object with 'sourceLanguage' string and 'strings' object)")
        summary_parts.append(f"{label}: malformed")
        continue

    source_lang = data["sourceLanguage"]
    strings = data["strings"]
    total = len(strings)
    missing_en = 0
    if source_lang != "en":
        for entry in strings.values():
            if not isinstance(entry, dict):
                continue
            if entry.get("shouldTranslate") is False:
                continue
            locs = entry.get("localizations")
            en = locs.get("en") if isinstance(locs, dict) else None
            has_en = False
            if isinstance(en, dict):
                unit = en.get("stringUnit")
                if isinstance(unit, dict) and unit.get("value") is not None:
                    has_en = True
                elif en.get("variations") is not None or en.get("substitutions") is not None:
                    has_en = True
            if not has_en:
                missing_en += 1

    if baseline is not None:
        summary_parts.append(f"{label} {missing_en}/{total} (ceiling <= {baseline})")
        if missing_en > baseline:
            errors.append(
                f"{rel} has {missing_en}/{total} entries missing 'en' localization "
                f"(exceeds baseline ceiling of {baseline})"
            )
        elif missing_en > 0:
            print(
                f"WARN: {rel} has {missing_en}/{total} entries missing 'en' localization "
                f"(within baseline ceiling <= {baseline}; lower MACOS_MISSING_EN_BASELINE as translations land)"
            )
        else:
            print(f"    OK: {rel} valid JSON ({total} keys, 0 missing 'en')")
    else:
        summary_parts.append(f"{label} {missing_en}/{total}")
        if missing_en > 0:
            print(f"WARN: {rel} has {missing_en}/{total} entries missing 'en' localization")
        else:
            print(f"    OK: {rel} valid JSON ({total} keys, 0 missing 'en')")

print("SUMMARY:" + ", ".join(summary_parts))
if errors:
    for err in errors:
        print(f"FAIL: {err}")
    sys.exit(1)
PYEOF
)" || l10n_status=$?

while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$line" == SUMMARY:* ]]; then
        l10n_summary="${line#SUMMARY:}"
    else
        echo "$line"
        if [[ "$line" == WARN:* ]]; then
            warnings=$((warnings + 1))
        fi
    fi
done <<< "$l10n_output"
if (( l10n_status != 0 )); then
    failures=$((failures + 1))
fi

echo "==> [3/7] Checking Swift source file line limits across all targets (hard ceiling <= 500 lines)..."
while IFS= read -r -d '' file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if (( lines > 500 )); then
        echo "FAIL: $file has $lines lines (exceeds 500-line ceiling)"
        failures=$((failures + 1))
    fi
done < <(find \
    App/macOS \
    App/iOS \
    App/Shared \
    App/Widgets \
    App/Helpers \
    Packages/SSHMonKit/Sources \
    -name '*.swift' -print0)

echo "==> [4/7] Checking SwiftUI View & CommandPalette file line limits (target <= 350 lines)..."
while IFS= read -r -d '' file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if (( lines > 350 )); then
        echo "FAIL: View file $file has $lines lines (exceeds 350-line View limit)"
        failures=$((failures + 1))
    fi
done < <(find \
    App/macOS/Fleet/Workspace \
    App/macOS/SharedUI \
    App/macOS/Settings \
    App/macOS/MonitorPanels/Dock \
    App/macOS/MonitorPanels/HostPanel \
    App/macOS/Terminal/Views \
    App/macOS/SFTP/Views \
    App/macOS/Mesh/Views \
    -name '*.swift' -print0)

# Advisory <= 350-line checks for pre-existing App/iOS SwiftUI views (files importing SwiftUI)
# and App/macOS/Terminal/CommandPalette/ (all still hard-capped at 500 lines by step [3/7]).
ios_view_over=0
ios_view_list="$(
    while IFS= read -r -d '' file; do
        if grep -qE '^[[:space:]]*import[[:space:]]+SwiftUI([[:space:]]|$)' "$file"; then
            lines=$(wc -l < "$file" | tr -d ' ')
            if (( lines > 350 )); then
                printf '%d %s\n' "$lines" "$file"
            fi
        fi
    done < <(find App/iOS -name '*.swift' -print0) | sort -nr
)"
if [[ -n "$ios_view_list" ]]; then
    while read -r lines file; do
        [[ -z "$file" ]] && continue
        over=$((lines - 350))
        echo "WARN: iOS SwiftUI view $file has $lines lines (+${over} over 350-line target; split when refactoring)"
        ios_view_over=$((ios_view_over + 1))
        warnings=$((warnings + 1))
    done <<< "$ios_view_list"
    echo "    Summary: $ios_view_over App/iOS SwiftUI view file(s) currently exceed 350 lines (advisory warning)"
else
    echo "    OK: All App/iOS SwiftUI view files are <= 350 lines"
fi

palette_over=0
if [[ -d "App/macOS/Terminal/CommandPalette" ]]; then
    palette_list="$(
        while IFS= read -r -d '' file; do
            lines=$(wc -l < "$file" | tr -d ' ')
            if (( lines > 350 )); then
                printf '%d %s\n' "$lines" "$file"
            fi
        done < <(find App/macOS/Terminal/CommandPalette -name '*.swift' -print0) | sort -nr
    )"
    if [[ -n "$palette_list" ]]; then
        while read -r lines file; do
            [[ -z "$file" ]] && continue
            over=$((lines - 350))
            echo "WARN: CommandPalette file $file has $lines lines (+${over} over 350-line target; split when refactoring)"
            palette_over=$((palette_over + 1))
            warnings=$((warnings + 1))
        done <<< "$palette_list"
        echo "    Summary: $palette_over CommandPalette file(s) currently exceed 350 lines (advisory warning)"
    else
        echo "    OK: All App/macOS/Terminal/CommandPalette files are <= 350 lines"
    fi
fi

echo "==> [5/7] Checking pure @Observable adoption across App/ and Packages/SSHMonKit/Sources/..."
if grep -rnE --include='*.swift' '(^|[^[:alnum:]_])(ObservableObject|@ObservedObject|@StateObject|@Published)([^[:alnum:]_]|$)' App/ Packages/SSHMonKit/Sources/; then
    echo "FAIL: Legacy Combine ObservableObject/@Published/@StateObject/@ObservedObject found in App/ or Packages/SSHMonKit/Sources/ (Packages/SwiftTerm/ excluded)"
    failures=$((failures + 1))
fi

echo "==> [6/7] Checking tracked files for exposed non-documentation 139.224.*.* addresses or Go IPv4 tuples..."
exposed_ip_files=0
exposed_ip_hits=0
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ip_matches="$(git grep -cE '139\.224\.[0-9]+\.[0-9]+|139, *224, *[0-9]+, *[0-9]+' -- . ':(exclude)scripts/check-apple-standards.sh' 2>/dev/null || true)"
    if [[ -n "$ip_matches" ]]; then
        while IFS=: read -r match_file match_count; do
            [[ -z "$match_file" ]] && continue
            exposed_ip_files=$((exposed_ip_files + 1))
            exposed_ip_hits=$((exposed_ip_hits + match_count))
        done <<< "$ip_matches"
        echo "FAIL: Found $exposed_ip_hits tracked occurrence(s) of exposed 139.224.*.* across $exposed_ip_files file(s) (replace with RFC 5737 test IPs, e.g. 203.0.113.10 / 198.51.100.10):"
        while IFS=: read -r match_file match_count; do
            [[ -z "$match_file" ]] && continue
            echo "      - $match_file ($match_count match(es))"
        done <<< "$ip_matches"
        failures=$((failures + 1))
    else
        echo "    OK: 0 tracked occurrences of exposed 139.224.*.* or (139, 224, ...) tuples found"
    fi
else
    echo "WARN: Not inside a git worktree; skipping tracked 139.224.*.* scan"
    warnings=$((warnings + 1))
fi

echo "==> [7/7] Checking dual-track macOS distribution & signing invariants (${SSHMON_TRACK_LABEL})..."
for plist_file in Config/*.plist Config/*.entitlements; do
    if ! /usr/bin/plutil -lint -s "$plist_file"; then
        echo "FAIL: Invalid plist/entitlements XML: $plist_file"
        failures=$((failures + 1))
    fi
done

for required_script in \
    "scripts/sync-signing-config.py" \
    "scripts/lib/dual-track.sh" \
    "scripts/build-xcode.sh" \
    "scripts/build-app.sh" \
    "scripts/build-universal.sh" \
    "scripts/xcode/go-env.sh" \
    "scripts/xcode/build-mac-core.sh" \
    "scripts/xcode/build-netd.sh"; do
    if [[ ! -f "$required_script" ]]; then
        echo "FAIL: Missing dual-track script: $required_script"
        failures=$((failures + 1))
    fi
done

if ! python3 -B - "$ROOT" <<'PYEOF'
import importlib.util
import pathlib
import plistlib
import re
import sys

root = pathlib.Path(sys.argv[1])
errors: list[str] = []

base_text = (root / "Config" / "Base.xcconfig").read_text(encoding="utf-8")
for expected in (
    r"^SSHMON_MAS_BUILD\s*=\s*NO$",
    r"^SSHMON_MAS_SWIFT_FLAGS_YES\s*=\s*SSHMON_MAS$",
    r"^SSHMON_MAS_SWIFT_FLAGS_NO\s*=\s*$",
    r"^SSHMON_APP_ENTITLEMENTS_NO\s*=\s*Config/macOS\.entitlements$",
    r"^SSHMON_APP_ENTITLEMENTS_YES\s*=\s*Config/macOS-MAS\.entitlements$",
    r"^SSHMON_APP_ENTITLEMENTS\s*=\s*\$\(SSHMON_APP_ENTITLEMENTS_\$\(SSHMON_MAS_BUILD\)\)$",
    r'^#include\?\s*"\.\./\.build/XcodeConfig/Signing\.xcconfig"$',
):
    if not re.search(expected, base_text, re.MULTILINE):
        errors.append(f"Config/Base.xcconfig missing required dual-track setting matching {expected}")

for forbidden in ("WATCHOS_DEPLOYMENT_TARGET", "SSHMON_WATCH_", "SSHMON_EMBED_WATCH"):
    if forbidden in base_text:
        errors.append(f"Config/Base.xcconfig must not contain retired Watch setting: {forbidden}")

direct_ent = plistlib.loads((root / "Config" / "macOS.entitlements").read_bytes())
mas_ent_path = root / "Config" / "macOS-MAS.entitlements"
if not mas_ent_path.exists():
    errors.append("Missing optional MAS baseline entitlements file: Config/macOS-MAS.entitlements")
    mas_ent = {}
else:
    mas_ent = plistlib.loads(mas_ent_path.read_bytes())
widget_ent = plistlib.loads((root / "Config" / "macOSWidget.entitlements").read_bytes())

if direct_ent.get("com.apple.security.app-sandbox") is not None or direct_ent != {}:
    errors.append("Config/macOS.entitlements must be a clean non-sandboxed Direct baseline (<dict/>)")
if mas_ent.get("com.apple.security.app-sandbox") is not True:
    errors.append("Config/macOS-MAS.entitlements must enable com.apple.security.app-sandbox = true (MAS opt-in baseline)")
if widget_ent.get("com.apple.security.app-sandbox") is not True:
    errors.append("Config/macOSWidget.entitlements must enable com.apple.security.app-sandbox = true")

for stale_watch_cfg in sorted((root / "Config").glob("watchOS*")):
    errors.append(f"Retired watchOS config file still exists: {stale_watch_cfg.relative_to(root)}")

spec = importlib.util.spec_from_file_location("sync_signing_config", root / "scripts" / "sync-signing-config.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
if mod.MACOS_MAS_ENTITLEMENTS != mas_ent:
    errors.append(
        "Config drift: scripts/sync-signing-config.py MACOS_MAS_ENTITLEMENTS does not match Config/macOS-MAS.entitlements"
    )

pbxproj = (root / "SSHMon.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
for token in (
    'ENABLE_APP_SANDBOX = "$(SSHMON_MAS_BUILD)";',
    'CODE_SIGN_ENTITLEMENTS = "$(SSHMON_APP_ENTITLEMENTS)";',
    '$(SSHMON_MAS_SWIFT_FLAGS_$(SSHMON_MAS_BUILD))',
    'scripts/xcode/build-mac-core.sh',
    'scripts/xcode/build-netd.sh',
    'libSSHMonCoreMac.a',
):
    if token not in pbxproj:
        errors.append(f"SSHMon.xcodeproj/project.pbxproj missing dual-track wiring: {token}")

for retired_watch_token in (
    "SSHMonWatch",
    "SSHMonWatchWidget",
    "embed-watch.sh",
    "App/watchOS",
    "App/Shared/watchOS",
    "App/Widgets/watchOS",
    "Config/watchOS",
    "WATCHOS_DEPLOYMENT_TARGET",
):
    if retired_watch_token in pbxproj:
        errors.append(f"SSHMon.xcodeproj/project.pbxproj still contains retired Watch reference: {retired_watch_token}")

watch_scheme = root / "SSHMon.xcodeproj" / "xcshareddata" / "xcschemes" / "SSHMonWatch.xcscheme"
if watch_scheme.exists():
    errors.append("Retired scheme still exists: SSHMon.xcodeproj/xcshareddata/xcschemes/SSHMonWatch.xcscheme")

if errors:
    for err in errors:
        print(f"FAIL: {err}")
    sys.exit(1)
PYEOF
then
    failures=$((failures + 1))
fi

if [[ -n "$verify_app" ]]; then
    echo "    Verifying built app bundle ($verify_app) for track=$SSHMON_TRACK..."
    if ! sshmon_verify_bundle_track "$verify_app" "$SSHMON_TRACK"; then
        echo "FAIL: Bundle verification failed for $verify_app (track=$SSHMON_TRACK)"
        failures=$((failures + 1))
    fi
fi

if (( failures > 0 )); then
    echo "Apple standards check FAILED with $failures issue(s) and $warnings warning(s)."
    exit 1
fi

largest_swift_file() {
    find "$@" -name '*.swift' -exec wc -l {} + | awk '
        {
            count = $1 + 0
            path = $0
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", path)
            if (path == "total") next
            if (!seen || count > max_lines || (count == max_lines && path < max_path)) {
                max_lines = count
                max_path = path
                seen = 1
            }
        }
        END {
            if (seen) {
                printf "%d (%s)\n", max_lines, max_path
            }
        }
    '
}

max_app=$(largest_swift_file App/macOS App/iOS App/Shared App/Widgets App/Helpers)
max_pkg=$(largest_swift_file Packages/SSHMonKit/Sources)
if (( warnings > 0 )); then
    echo "PASS: All Apple development standard checks passed (with $warnings advisory warning(s))!"
else
    echo "PASS: All Apple development standard checks passed!"
fi
echo "  - Dual-track check: ${SSHMON_TRACK_LABEL}"
echo "  - Missing 'en' l10n: $l10n_summary"
echo "  - Advisory >350-line warnings: iOS SwiftUI views=$ios_view_over, CommandPalette=$palette_over"
echo "  - Tracked 139.224.*.* / tuple check: $exposed_ip_hits match(es) across $exposed_ip_files file(s) (hard-fail)"
echo "  - Largest App Swift file: $max_app"
echo "  - Largest SSHMonKit file: $max_pkg"

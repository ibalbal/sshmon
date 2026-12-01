#!/usr/bin/env bash
# Enforces Apple multiplatform Swift/SwiftUI engineering standards across SSHMon:
# 1. Xcode 16+ Buildable Folders (PBXFileSystemSynchronizedRootGroup, objectVersion >= 70)
# 2. Modular Local Swift Packages under Packages/SSHMonKit & Packages/SwiftTerm
# 3. File size ceiling: every Swift source file in App/{macOS,iOS,Shared,Widgets,Helpers}
#    and Packages/SSHMonKit/Sources <= 500 lines; every macOS SwiftUI View file <= 350 lines
# 4. Pure @Observable state management across App/macOS (zero legacy ObservableObject / @Published)
# 5. Native Assets.xcassets (macOS, iOS) & Localizable.xcstrings resources present
# 6. Dual-track macOS distribution invariants (Direct Developer ID default + MAS opt-in),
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

echo "==> [1/6] Checking Xcode 16+ Buildable Folders project structure..."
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

echo "==> [2/6] Checking Assets.xcassets & String Catalog resources..."
for required_path in \
    "App/macOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "App/macOS/Resources/Localizable.xcstrings" \
    "App/iOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "Packages/SSHMonKit/Package.swift" \
    "Packages/SwiftTerm/Package.swift" \
    "scripts/test-all.sh"; do
    if [[ ! -f "$required_path" ]]; then
        echo "FAIL: Missing required resource/package file: $required_path"
        failures=$((failures + 1))
    fi
done

echo "==> [3/6] Checking Swift source file line limits across all targets (hard ceiling <= 500 lines)..."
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

echo "==> [4/6] Checking macOS SwiftUI View file line limits (<= 350 lines)..."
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

echo "==> [5/6] Checking pure @Observable adoption across App/macOS..."
if grep -rnE 'ObservableObject|@ObservedObject|@StateObject|@Published' App/macOS/; then
    echo "FAIL: Legacy Combine ObservableObject/@Published/@ObservedObject found in App/macOS/"
    failures=$((failures + 1))
fi

echo "==> [6/6] Checking dual-track macOS distribution & signing invariants (${SSHMON_TRACK_LABEL})..."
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
    echo "Apple standards check FAILED with $failures issue(s)."
    exit 1
fi

max_app=$(find App/macOS App/iOS App/Shared App/Widgets App/Helpers -name '*.swift' -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk '{print $1 " (" $2 ")"}')
max_pkg=$(find Packages/SSHMonKit/Sources -name '*.swift' -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk '{print $1 " (" $2 ")"}')
echo "PASS: All Apple development standard checks passed!"
echo "  - Dual-track check: ${SSHMON_TRACK_LABEL}"
echo "  - Largest App Swift file: $max_app"
echo "  - Largest SSHMonKit file: $max_pkg"

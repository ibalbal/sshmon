#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# -ne 3 ]]; then
    echo "Usage: $0 SIMULATOR_UDID MAC_DEBUG_PRODUCTS IOS_SIMULATOR_DEBUG_PRODUCTS" >&2
    exit 2
fi

device="$1"
mac_products="$(cd "$2" && pwd)"
ios_products="$(cd "$3" && pwd)"
arch="$(uname -m)"
output="${AIRTTY_ROUTE_PROTOTYPES:-$PWD/docs/refactor/design/route-badge}"
work="$PWD/.build/p1-06s2-route-badges"
mkdir -p "$work"
scratch="$(mktemp -d "$work/export.XXXXXXXX")"
bundle="com.airtty.route-badge-snapshots.${scratch##*.}"
installed=false
cleanup() {
    if "$installed"; then
        xcrun simctl uninstall "$device" "$bundle"
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT

compile() {
    local platform="$1" sdk="$2" target="$3" products="$4" executable="$5"
    xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -swift-version 6 -strict-concurrency=complete -disable-sandbox -module-cache-path "$scratch/modules-$sdk" \
        -target "$target" -I "$products" -I "$PWD/Config/CBridge" \
        App/Shared/ConnectionPrompts/AirTTYConnectionPromptTypography.swift \
        App/Shared/Route/*.swift \
        App/Shared/InProcess/Prototypes/AirTTYRouteBadgePrototype.swift \
        "App/$platform/Prototypes/AirTTYRouteBadgePreviews.swift" \
        App/Tests/Prototypes/AirTTYRouteBadgeSnapshotHost.swift \
        "$products/SSHMonCore.o" "$products/SSHMonShared.o" -o "$executable"
}

compile macOS macosx "$arch-apple-macosx15.0" "$mac_products" "$scratch/render-mac"
cp -R "$mac_products/SSHMonKit_SSHMonCore.bundle" "$scratch/"
"$scratch/render-mac" "$scratch/mac-png"

app="$scratch/RouteBadgeSnapshots.app"
mkdir -p "$app"
compile iOS iphonesimulator "$arch-apple-ios17.0-simulator" "$ios_products" "$app/RouteBadgeSnapshots"
cp -R "$ios_products/SSHMonKit_SSHMonCore.bundle" "$app/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>RouteBadgeSnapshots</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
xcrun simctl install "$device" "$app"
installed=true
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
iphone="$container/Documents/route-badge"
xcrun simctl launch --console "$device" "$bundle"
test -f "$iphone/complete"

python3 - "$scratch/mac-png" "$iphone" "$output" <<'PYTHON'
from pathlib import Path
import shutil
import sys

mac, phone, output = map(Path, sys.argv[1:])
variants = ["light-default", "dark-default", "light-large", "dark-large"]
checked = []
for prefix, source, placements in (
    ("macos", mac, ["session", "sidebar", "fleet", "mesh"]),
    ("iphone", phone, ["session", "fleet"]),
):
    expected = {f"{prefix}-{scene}.png" for scene in placements}
    expected.update(f"{prefix}-{scene}-{variant}.png" for scene in ("states", "details") for variant in variants)
    if prefix == "iphone":
        expected.update(f"iphone-states-scroll-{theme}-large.png" for theme in ("light", "dark"))
    actual = {path.name for path in source.glob("*.png")}
    if expected != actual:
        raise SystemExit(f"{prefix} snapshot set differs: missing {expected - actual}, extra {actual - expected}")
    checked.extend(source / name for name in sorted(actual))

output.mkdir(parents=True, exist_ok=True)
for path in checked:
    shutil.copyfile(path, output / path.name)
print(f"Snapshot test passed: {len(checked)} platform renders verified and exported.")
PYTHON

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# -ne 4 ]]; then
    echo "Usage: $0 IPHONE_SIM_UDID IPAD_SIM_UDID MAC_DEBUG_PRODUCTS IOS_SIMULATOR_DEBUG_PRODUCTS" >&2
    exit 2
fi

iphone_device="$1"
ipad_device="$2"
mac_products="$(cd "$3" && pwd)"
ios_products="$(cd "$4" && pwd)"
arch="$(uname -m)"
output="${AIRTTY_SESSION_MGMT_PROTOTYPES:-$PWD/docs/refactor/design/terminal-session-management}"
work="$PWD/.build/p2-ux-session-management"
mkdir -p "$work"
scratch="$(mktemp -d "$work/export.XXXXXXXX")"
bundle="com.airtty.session-mgmt-snapshots.${scratch##*.}"
installed_iphone=false
installed_ipad=false

cleanup() {
    if "$installed_iphone"; then
        xcrun simctl uninstall "$iphone_device" "$bundle" || true
    fi
    if "$installed_ipad"; then
        xcrun simctl uninstall "$ipad_device" "$bundle" || true
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT

compile() {
    local platform="$1" sdk="$2" target="$3" products="$4" executable="$5"
    xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -swift-version 6 -strict-concurrency=complete -disable-sandbox \
        -module-cache-path "$scratch/modules-$sdk" \
        -target "$target" -I "$products" -I "$PWD/Config/CBridge" \
        App/Shared/ConnectionPrompts/AirTTYConnectionPromptTypography.swift \
        App/Shared/Route/*.swift \
        App/Shared/InProcess/Prototypes/TerminalSessionManagement*.swift \
        "App/$platform/Prototypes/TerminalSessionManagementPreviews.swift" \
        App/Tests/Prototypes/TerminalSessionManagementSnapshotHost.swift \
        "$products/SSHMonCore.o" "$products/SSHMonShared.o" "$products/SwiftTerm.o" -o "$executable"
}

echo "==> Compiling macOS snapshot host..."
compile macOS macosx "$arch-apple-macosx15.0" "$mac_products" "$scratch/render-mac"
cp -R "$mac_products/SSHMonKit_SSHMonCore.bundle" "$scratch/"
if [[ -d "$mac_products/SwiftTerm_SwiftTerm.bundle" ]]; then
    cp -R "$mac_products/SwiftTerm_SwiftTerm.bundle" "$scratch/"
fi
echo "==> Running contract verification..."
"$scratch/render-mac" --verify
echo "==> Exporting macOS snapshots..."
"$scratch/render-mac" "$scratch/mac-png"

app="$scratch/SessionManagementSnapshots.app"
mkdir -p "$app"
echo "==> Compiling iOS/iPadOS universal snapshot host..."
compile iOS iphonesimulator "$arch-apple-ios17.0-simulator" "$ios_products" "$app/SessionManagementSnapshots"
cp -R "$ios_products/SSHMonKit_SSHMonCore.bundle" "$app/"
if [[ -d "$ios_products/SwiftTerm_SwiftTerm.bundle" ]]; then
    cp -R "$ios_products/SwiftTerm_SwiftTerm.bundle" "$app/"
fi
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>SessionManagementSnapshots</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
<key>UISupportedInterfaceOrientations~ipad</key><array><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
<key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$app"

echo "==> Running iPhone snapshots on $iphone_device..."
xcrun simctl install "$iphone_device" "$app"
installed_iphone=true
iphone_container="$(xcrun simctl get_app_container "$iphone_device" "$bundle" data)"
iphone_dir="$iphone_container/Documents/terminal-session-management-iphone"
rm -rf "$iphone_dir"
xcrun simctl launch --console "$iphone_device" "$bundle"
test -f "$iphone_dir/complete"

echo "==> Running iPad snapshots on $ipad_device..."
xcrun simctl install "$ipad_device" "$app"
installed_ipad=true
ipad_container="$(xcrun simctl get_app_container "$ipad_device" "$bundle" data)"
ipad_dir="$ipad_container/Documents/terminal-session-management-ipad"
rm -rf "$ipad_dir"
xcrun simctl launch --console "$ipad_device" "$bundle"
test -f "$ipad_dir/complete"

python3 - "$scratch/mac-png" "$iphone_dir" "$ipad_dir" "$output" <<'PYTHON'
from pathlib import Path
import shutil
import sys

mac, phone, pad, output = map(Path, sys.argv[1:])
variants = ["light-default", "dark-default", "light-large", "dark-large"]
expected_sets = [
    ("macos", mac, [
        "macos-launch-restore", "macos-this-mac-sessions", "macos-remote-node-sessions",
        "macos-confirm-and-retry", "macos-empty", "macos-loading", "macos-offline",
    ]),
    ("iphone", phone, [
        "iphone-terminal-tab", "iphone-history-readonly", "iphone-confirm-and-retry",
        "iphone-empty", "iphone-loading", "iphone-offline",
    ]),
    ("ipad", pad, [
        "ipad-launch-restore", "ipad-multipane-workspace", "ipad-split-controls",
        "ipad-narrow-multitasking", "ipad-empty", "ipad-loading", "ipad-offline",
    ]),
]

checked = []
expected_all = set()
for platform, source, stems in expected_sets:
    expected = {f"{stem}-{variant}.png" for stem in stems for variant in variants}
    expected_all |= expected
    actual = {path.name for path in source.glob("*.png")}
    if expected != actual:
        raise SystemExit(
            f"{platform} snapshot mismatch: missing={sorted(expected - actual)} extra={sorted(actual - expected)}"
        )
    checked.extend(source / name for name in sorted(actual))

output.mkdir(parents=True, exist_ok=True)
for stale in sorted(output.glob("*.png")):
    if stale.name not in expected_all:
        stale.unlink()
for path in checked:
    shutil.copyfile(path, output / path.name)
print(f"Snapshot export passed: {len(checked)} PNG renders verified and exported to {output}.")
PYTHON

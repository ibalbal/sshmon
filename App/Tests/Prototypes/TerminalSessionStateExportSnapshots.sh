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
output="${AIRTTY_SESSION_STATE_PROTOTYPES:-$PWD/docs/refactor/design/terminal-session-state}"
work="$PWD/.build/p2-ux-session-state"
mkdir -p "$work"
scratch="$(mktemp -d "$work/export.XXXXXXXX")"
bundle="com.airtty.session-state-snapshots.${scratch##*.}"
installed_iphone=false
installed_ipad=false

cleanup() {
    if "$installed_iphone"; then
        xcrun simctl uninstall "$iphone_device" "$bundle" >/dev/null 2>&1 || true
    fi
    if "$installed_ipad"; then
        xcrun simctl uninstall "$ipad_device" "$bundle" >/dev/null 2>&1 || true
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
        App/Shared/InProcess/Prototypes/TerminalSessionState*.swift \
        "App/$platform/Prototypes/TerminalSessionStatePreviews.swift" \
        App/Tests/Prototypes/TerminalSessionStateSnapshotHost.swift \
        "$products/SSHMonCore.o" "$products/SSHMonShared.o" "$products/SwiftTerm.o" -o "$executable"
}

echo "==> Compiling macOS snapshot host..."
compile macOS macosx "$arch-apple-macosx15.0" "$mac_products" "$scratch/render-mac"
cp -R "$mac_products/SSHMonKit_SSHMonCore.bundle" "$scratch/"
echo "==> Exporting macOS snapshots..."
"$scratch/render-mac" "$scratch/mac-png"

echo "==> Compiling universal iOS/iPadOS simulator snapshot host..."
app="$scratch/TerminalSessionStateSnapshots.app"
mkdir -p "$app"
compile iOS iphonesimulator "$arch-apple-ios17.0-simulator" "$ios_products" "$app/TerminalSessionStateSnapshots"
cp -R "$ios_products/SSHMonKit_SSHMonCore.bundle" "$app/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>TerminalSessionStateSnapshots</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$app"

run_sim() {
    local label="$1" device="$2" out_var="$3"
    echo "==> Installing & exporting $label snapshots on $device..."
    xcrun simctl install "$device" "$app"
    if [[ "$label" == "iphone" ]]; then installed_iphone=true; else installed_ipad=true; fi
    local container
    container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
    local docs="$container/Documents/terminal-session-state"
    rm -rf "$docs"
    xcrun simctl launch --console "$device" "$bundle"
    test -f "$docs/complete"
    mkdir -p "$scratch/$out_var"
    cp "$docs"/*.png "$scratch/$out_var/"
}

run_sim iphone "$iphone_device" iphone-png
run_sim ipad "$ipad_device" ipad-png

python3 - "$scratch/mac-png" "$scratch/iphone-png" "$scratch/ipad-png" "$output" <<'PYTHON'
from pathlib import Path
import shutil
import sys

mac, iphone, ipad, output = map(Path, sys.argv[1:])
scenes = ["states", "terminal", "lifecycle", "details"]
variants = ["light-default", "dark-default", "light-large", "dark-large"]
checked = []

for prefix, source in (("macos", mac), ("iphone", iphone), ("ipad", ipad)):
    required = {f"{prefix}-{s}-{v}.png" for s in scenes for v in variants}
    actual = {p.name for p in source.glob("*.png")}
    missing = required - actual
    if missing:
        raise SystemExit(f"{prefix} missing required snapshots: {sorted(missing)}")
    for name in sorted(actual):
        checked.append(source / name)

output.mkdir(parents=True, exist_ok=True)
for old in output.glob("*.png"):
    old.unlink()
for path in checked:
    shutil.copyfile(path, output / path.name)

print(f"Snapshot export passed: {len(checked)} PNG renders verified across macOS, iPhone, and iPad.")
PYTHON

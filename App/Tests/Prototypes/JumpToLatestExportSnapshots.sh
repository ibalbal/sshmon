#!/usr/bin/env bash
# P2-07 prototype: export the iPhone stills to docs/refactor/design/jump-to-latest/.
# The prototype depends only on SwiftUI, so the host compiles straight from source.
# macOS stills come from the App test: -only-testing:SSHMonAppTests/JumpToLatestPrototypeTests
# with TEST_RUNNER_AIRTTY_JUMP_TO_LATEST_PROTOTYPES set to the same directory.
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 IPHONE_SIM_UDID   (an already booted iPhone simulator)" >&2
    exit 2
fi

device="$1"
arch="$(uname -m)"
output="${AIRTTY_JUMP_TO_LATEST_PROTOTYPES:-$PWD/docs/refactor/design/jump-to-latest}"
work="$PWD/.build/p2-07-jump-to-latest"
mkdir -p "$work"
scratch="$(mktemp -d "$work/export.XXXXXXXX")"
bundle="com.airtty.jump-to-latest-snapshots.${scratch##*.}"
installed=false

cleanup() {
    if "$installed"; then
        xcrun simctl uninstall "$device" "$bundle" >/dev/null 2>&1 || true
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT

app="$scratch/JumpToLatestSnapshots.app"
mkdir -p "$app"
echo "==> Compiling iPhone simulator snapshot host..."
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -swift-version 6 -strict-concurrency=complete \
    -module-cache-path "$scratch/modules" \
    -target "$arch-apple-ios17.0-simulator" \
    App/Shared/ConnectionPrompts/AirTTYConnectionPromptTypography.swift \
    App/Shared/InProcess/Prototypes/JumpToLatest*.swift \
    App/Tests/Prototypes/JumpToLatestSnapshotHost.swift \
    -o "$app/JumpToLatestSnapshots"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>JumpToLatestSnapshots</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$app"

echo "==> Installing & exporting on $device..."
xcrun simctl install "$device" "$app"
installed=true
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
docs="$container/Documents/jump-to-latest"
rm -rf "$docs"
xcrun simctl launch --console "$device" "$bundle"
test -f "$docs/complete"

python3 - "$docs" "$output" <<'PYTHON'
from pathlib import Path
import shutil
import sys

source, output = map(Path, sys.argv[1:])
scenes = ["reading", "newOutput", "pressed", "alternateScreen", "settings"]
variants = ["light-default", "dark-default", "light-large", "dark-large"]
required = {f"iphone-{s}-{v}.png" for s in scenes for v in variants}
actual = {p.name for p in source.glob("*.png")}
missing = required - actual
if missing:
    raise SystemExit(f"iphone missing required snapshots: {sorted(missing)}")
output.mkdir(parents=True, exist_ok=True)
for old in output.glob("iphone-*.png"):
    old.unlink()
for name in sorted(actual):
    shutil.copyfile(source / name, output / name)
print(f"iPhone snapshot export passed: {len(actual)} PNG renders.")
PYTHON

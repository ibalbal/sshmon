#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# -lt 1 || $# -gt 3 ]]; then
  echo "Usage: $0 SIMULATOR_UDID [OUTPUT_DIR] [english|chinese]" >&2
  exit 2
fi

device="$1"
output="${2:-docs/refactor/design/conn-prompts}"
language="${3:-english}"
if [[ "$language" != english && "$language" != chinese ]]; then
  echo "Snapshot language must be english or chinese." >&2
  exit 2
fi
arch="$(uname -m)"
work="$PWD/.build/p1-05e2"
mac="${AIRTTY_PROMPT_MAC_PRODUCTS:-$work/mac-direct/Build/Products/Debug}"
ios="${AIRTTY_PROMPT_IOS_PRODUCTS:-$work/workbench-shots/derived/Build/Products/Debug-iphonesimulator}"
scratch="$(mktemp -d "$work/prompt-export.XXXXXXXX")"
bundle="com.airtty.connection-prompt-snapshots"
sources=(
  App/Shared/ConnectionPrompts/AirTTYAuthenticationPromptView*.swift
  App/Shared/ConnectionPrompts/AirTTYConnectionPromptText.swift
  App/Shared/ConnectionPrompts/AirTTYConnectionPromptTypography.swift
  App/Shared/ConnectionPrompts/AirTTYConnectionStatusView.swift
  App/Shared/ConnectionPrompts/AirTTYFingerprintColumns.swift
  App/Shared/InProcess/Prototypes/*.swift
  App/Tests/Prototypes/AirTTYConnectionPromptSnapshotHost.swift
)

trap 'rm -rf "$scratch"' EXIT

compile() {
  local sdk="$1" target="$2" products="$3" executable="$4"
  xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -swift-version 6 -strict-concurrency=complete -disable-sandbox \
    -module-cache-path "$scratch/modules-$sdk" -target "$target" -I "$products" -I "$PWD/Config/CBridge" \
    "${sources[@]}" "$products/SSHMonCore.o" "$products/SSHMonShared.o" -o "$executable"
}

compile macosx "$arch-apple-macosx15.0" "$mac" "$scratch/render-mac"
cp -R "$mac/SSHMonKit_SSHMonCore.bundle" "$scratch/"
"$scratch/render-mac" "$scratch/png" "$language"

app="$scratch/PromptSnapshots.app"
mkdir -p "$app"
compile iphonesimulator "$arch-apple-ios17.0-simulator" "$ios" "$app/PromptSnapshots"
cp -R "$ios/SSHMonKit_SSHMonCore.bundle" "$app/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>PromptSnapshots</string>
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
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
iphone="$container/Documents/connection-prompts"
rm -rf "$iphone"
SIMCTL_CHILD_AIRTTY_LANGUAGE="$language" xcrun simctl launch --console --terminate-running-process "$device" "$bundle"
if [[ ! -f "$iphone/complete" ]]; then
  echo "iPhone snapshot host did not finish" >&2
  exit 1
fi

python3 - "$scratch/png" "$iphone" "$output" <<'PYTHON'
from collections import Counter
from pathlib import Path
import shutil
import sys

mac, phone, output = map(Path, sys.argv[1:])
for platform, source in (("macos", mac), ("iphone", phone)):
    files = sorted(source.rglob("*.png"))
    counts = Counter(path.relative_to(source).parent for path in files)
    if not counts or set(counts.values()) != {4}:
        raise SystemExit(f"Incomplete {platform} snapshot matrix: {counts}")
    if platform == "macos":
        scenes = counts.keys()
    elif scenes != counts.keys():
        raise SystemExit("Platform scene lists differ")
    for path in files:
        target = output / path.relative_to(source)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
    print(f"{platform}: {len(files)} PNGs across {len(counts)} scenes")
PYTHON

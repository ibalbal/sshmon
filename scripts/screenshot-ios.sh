#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR="${1:-$PWD/build/ios-screenshots}"
SKIP_BUILD="${SKIP_BUILD:-0}"
mkdir -p "$OUT_DIR"

if [[ "$SKIP_BUILD" != "1" ]]; then
  bash scripts/build-ios.sh
fi

APP_PATH="$PWD/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$APP_PATH/Info.plist")"
echo "Using bundle ID: $BUNDLE_ID"

UDID="${SIM_UDID:-$(python3 - <<'PY'
import json, re, subprocess, sys
out = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"])
data = json.loads(out)
def runtime_ver(rt):
    m = re.search(r"iOS-(\d+)-(\d+)", rt)
    return (int(m.group(1)), int(m.group(2))) if m else (0, 0)
preferred = []
fallback = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    ver = runtime_ver(runtime)
    for d in devices:
        if not d.get("isAvailable"):
            continue
        name = d.get("name", "")
        if "Pro" in name and "Max" not in name and "iPhone" in name:
            preferred.append((ver, d.get("state") == "Booted", d["udid"], name))
        elif "iPhone" in name and "Duo" not in name:
            fallback.append((ver, d.get("state") == "Booted", d["udid"], name))
preferred.sort(reverse=True)
fallback.sort(reverse=True)
choices = preferred or fallback
if not choices:
    sys.exit(1)
print(choices[0][2])
PY
)}"

if [[ -z "$UDID" ]]; then
  echo "ERROR: No available iPhone simulator found." >&2
  exit 1
fi

echo "Using simulator UDID: $UDID"
xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID" -b

xcrun simctl status_bar "$UDID" override \
  --time "12:03" \
  --batteryState charged \
  --batteryLevel 100 \
  --wifiBars 3 \
  --cellularBars 4 >/dev/null 2>&1 || true

# Dismiss first-run QuickPath slide-to-type keyboard overlay on fresh simulators
xcrun simctl spawn "$UDID" defaults write com.apple.Preferences KeyboardDidShowContinuousPathIntroduction -bool YES >/dev/null 2>&1 || true
xcrun simctl spawn "$UDID" defaults write com.apple.keyboard DidShowContinuousPathIntroduction -bool YES >/dev/null 2>&1 || true

xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP_PATH"

screens=(fleet detail terminal alerts settings)
appearances=(dark light)

for appearance in "${appearances[@]}"; do
  xcrun simctl ui "$UDID" appearance "$appearance" >/dev/null 2>&1 || true
  for screen in "${screens[@]}"; do
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
    xcrun simctl launch "$UDID" "$BUNDLE_ID" --demo "--screen=$screen" "--appearance=$appearance" >/dev/null
    sleep 3.0
    out_file="$OUT_DIR/${screen}-${appearance}.png"
    xcrun simctl io "$UDID" screenshot "$out_file" >/dev/null
    echo "Captured: $out_file"
  done
done

# Extra AX3 accessibility capture for T11 verification
xcrun simctl ui "$UDID" appearance dark >/dev/null 2>&1 || true
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl launch "$UDID" "$BUNDLE_ID" --demo --screen=fleet --appearance=dark --dynamic-type=ax3 >/dev/null
sleep 2.2
xcrun simctl io "$UDID" screenshot "$OUT_DIR/fleet-dark-ax3.png" >/dev/null
echo "Captured: $OUT_DIR/fleet-dark-ax3.png"

xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
echo "Done. Screenshots saved to $OUT_DIR"

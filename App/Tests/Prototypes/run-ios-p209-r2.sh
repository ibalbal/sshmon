#!/bin/bash
# P2-09-R2 §6.2: real iOS simulator process restarts against the test app's own keychain + configuration files.
# Usage: run-ios-p209-r2.sh SIMULATOR_UDID EVIDENCE_DIRECTORY
# Prerequisite: ./scripts/build-ios.sh (SSHMonCore.o / SSHMonShared.o for the simulator in .build/IOSDerivedData).
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# != 2 ]]; then
  printf 'Usage: %s SIMULATOR_UDID EVIDENCE_DIRECTORY\n' "$0" >&2
  exit 2
fi

device="$1"
output="$2"
products="${AIRTTY_R2_PRODUCTS:-$PWD/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator}"
work="$PWD/.build/p2-09-r2-ios"
arch="$(uname -m)"
bundle="com.airtty.p209r2-transaction-test"
mkdir -p "$work" "$output"
scratch="$(mktemp -d "$work/run.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/AirTTYP209R2.app"
mkdir -p "$app"
if [[ ! -f "$products/SSHMonCore.o" || ! -f "$products/SSHMonShared.o" ]]; then
  printf 'Build SSHMonIOS for an iPhone simulator with ./scripts/build-ios.sh first.\n' >&2
  exit 1
fi
cat > "$scratch/Keychain.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>AIRTTYR2T0.$bundle</string>
<key>keychain-access-groups</key><array><string>AIRTTYR2T0.$bundle</string></array>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -swift-version 6 -strict-concurrency=complete -disable-sandbox -parse-as-library \
  -module-cache-path "$scratch/modules" -target "$arch-apple-ios17.0-simulator" \
  -I "$products" \
  App/iOS/MobileBridgeTypes.swift \
  App/iOS/Stores/FleetStore+Targets.swift \
  App/iOS/Stores/FleetConfigurationStore.swift \
  App/iOS/Settings/FleetCredentialEditor.swift \
  App/Tests/Prototypes/AirTTYP209R2FleetScenarios.swift \
  App/iOS/MobileKeychainStore.swift \
  App/iOS/MobileKeychainStore+Revisions.swift \
  App/iOS/Stores/FleetConfigurationManifest.swift \
  App/iOS/Stores/FleetCredentialVault.swift \
  App/iOS/Stores/FleetCredentialVault+Types.swift \
  App/iOS/Stores/FleetCredentialVault+Material.swift \
  App/iOS/Stores/FleetCredentialSources.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/P209R2KeyFixtures.swift \
  App/Tests/Prototypes/AirTTYP209R2TransactionSimulator.swift \
  App/Tests/Prototypes/AirTTYP209R2RestartScenarios.swift \
  App/Tests/Prototypes/AirTTYP209R2InProcessScenarios.swift \
  App/Tests/Prototypes/AirTTYP209R2ManifestLoadScenarios.swift \
  App/Tests/Prototypes/AirTTYP209R2EditScenarios.swift \
  "$products/SSHMonCore.o" "$products/SSHMonShared.o" \
  -lresolv -lsqlite3 -framework Security \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$scratch/Keychain.entitlements" \
  -o "$app/AirTTYP209R2"
cp -R "$products/SSHMonKit_SSHMonCore.bundle" "$app/" 2>/dev/null || true
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>AirTTYP209R2</string>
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
python3 - "$device" "$bundle" "$output" <<'PY'
import os, select, subprocess, sys, time, uuid
device, bundle, output = sys.argv[1:]
run = uuid.uuid4().hex[:12]
restart = ["testR2RestartAfterWritingNewPassword", "testR2RestartAfterWritingNewPrivateKey", "testR2RestartBeforeManifestCommit",
           "testR2RestartAfterManifestCommitBeforeGC"] + [
           "testR2CrashAtEveryPersistenceBoundaryNeverCrossesEndpoint." + s
           for s in ("fieldWritten", "materialsVerified", "beforeManifestCommit", "manifestCommitted", "beforeGC")]
log = open(os.path.join(output, "console.log"), "w")

def launch(phase, until):
    env = os.environ | {"SIMCTL_CHILD_AIRTTY_R2_PHASE": phase, "SIMCTL_CHILD_AIRTTY_R2_RUN": run}
    cmd = ("xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process", device, bundle)
    log.write(f"$ AIRTTY_R2_PHASE={phase} AIRTTY_R2_RUN={run} {' '.join(cmd)}\n")
    proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    pid = None
    text = bytearray()
    deadline = time.monotonic() + 120
    try:
        while not any(marker.encode() in text for marker in until):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"{phase}: no {until}")
            ready, _, _ = select.select([proc.stdout], [], [], remaining)
            if not ready:
                continue
            chunk = os.read(proc.stdout.fileno(), 16384)
            if not chunk:
                break
            text.extend(chunk)
    finally:
        subprocess.run(("xcrun", "simctl", "terminate", device, bundle), check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        proc.terminate()
        proc.wait(timeout=10)
    decoded = text.decode(errors="replace")
    log.write(decoded + "\n")
    log.flush()
    sys.stdout.write(decoded)
    sys.stdout.flush()
    return decoded

# AIRTTY_R2_PHASES (comma separated, default all): inprocess, manifest, edit, fleet, restart.
phases = set(os.environ.get("AIRTTY_R2_PHASES", "inprocess,manifest,edit,fleet,restart").split(","))
failed = False
for phase in ("inprocess", "manifest", "edit", "fleet"):
    if phase in phases:
        out = launch(phase, ["AIRTTY-R2 DONE " + phase])
        failed |= "AIRTTY-R2 FAIL" in out or ("AIRTTY-R2 DONE " + phase) not in out
for name in (restart if "restart" in phases else []):
    crash = launch("crash:" + name, ["AIRTTY-R2 CRASHPOINT " + name, "AIRTTY-R2 FAIL " + name])
    if "AIRTTY-R2 CRASHPOINT " + name not in crash:
        failed = True
        continue
    # A NEW process: the app was terminated by _exit at the boundary; relaunch reloads disk + keychain.
    verify = launch("verify:" + name, ["AIRTTY-R2 DONE verify:" + name])
    failed |= ("AIRTTY-R2 PASS " + name) not in verify
launch("cleanup", ["AIRTTY-R2 DONE cleanup"])
log.close()
sys.exit(1 if failed else 0)
PY

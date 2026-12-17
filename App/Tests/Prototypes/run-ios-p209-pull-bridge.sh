#!/bin/bash
# Usage: run-ios-p209-pull-bridge.sh <booted iPhone UDID> <connection-ssh fixture executable>
set -euo pipefail
cd "$(dirname "$0")/../../.."
device="${1:?booted simulator required}"
fixture="${2:?connection-ssh fixture required}"
build="${AIRTTY_PULL_DERIVED_DATA:-$PWD/.build/IOSDerivedData}/Build"
products="$build/Products/Debug-iphonesimulator"
bridge="${AIRTTY_PULL_BRIDGE:-$build/Intermediates.noindex/SSHMon.build/Debug-iphonesimulator/SSHMonIOS.build/DerivedSources/libSSHMonMobileCore.a}"
scratch="$(mktemp -d "$PWD/.build/p209-pull.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/AirTTYPull.app"
bundle="com.airtty.p209.pull-test"
mkdir "$app"
cat > "$scratch/Keychain.entitlements" <<PLIST
<plist version="1.0"><dict>
<key>application-identifier</key><string>AIRTTYP209.$bundle</string>
<key>keychain-access-groups</key><array><string>AIRTTYP209.$bundle</string></array>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -swift-version 6 -strict-concurrency=complete -disable-sandbox -parse-as-library \
  -module-cache-path "$PWD/.build/ios-module-cache" -target "$(uname -m)-apple-ios17.0-simulator" \
  -I "$products" -I "$PWD/Config/CBridge/SSHMonMobileCore" \
  App/Shared/InProcess/AirTTYInProcessRuntime.swift \
  App/iOS/{MobileBridgeTypes,MobileKeychainStore,MobileKeychainStore+Revisions}.swift \
  App/iOS/Stores/{FleetStore+Targets,FleetConfigurationStore,FleetConfigurationManifest}.swift \
  App/iOS/Stores/{FleetCredentialVault,FleetCredentialVault+Material,FleetCredentialSources}.swift \
  App/iOS/Settings/FleetCredentialEditor.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/P209R2KeyFixtures.swift \
  App/Tests/Prototypes/AirTTYP209PullBridge.swift \
  "$products/SSHMonCore.o" "$products/SSHMonShared.o" \
  -Xlinker -force_load -Xlinker "$bridge" -lresolv -lsqlite3 -framework Security \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$scratch/Keychain.entitlements" \
  -o "$app/AirTTYPull"
cp -R "$products/SSHMonKit_SSHMonCore.bundle" "$app/"
cat > "$app/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>AirTTYPull</string>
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
python3 - "$device" "$bundle" "$fixture" "$scratch" <<'PY'
import contextlib, json, os, select, subprocess, sys, time, uuid
from pathlib import Path

device, bundle, executable, scratch = sys.argv[1:]
ready = Path(scratch) / "ready.json"
trace = Path(scratch) / "fixture-home" / "auth.trace"
simctl = ("xcrun", "simctl")
with contextlib.closing(select.kqueue()) as queue:
    fd = os.open(scratch, os.O_RDONLY)
    queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                   flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=select.KQ_NOTE_WRITE)], 0)
    fixture = subprocess.Popen([executable, ready], env=os.environ | {"AIRTTY_R2_FIXTURE_AUTH_TRACE": "1"})
    try:
        deadline = time.monotonic() + 15
        while not ready.is_file():
            if not queue.control(None, 1, max(0, deadline - time.monotonic())):
                raise TimeoutError("fixture not ready")
        endpoint = json.loads(ready.read_bytes())
        env = os.environ | {"SIMCTL_CHILD_PULL_PORT": str(endpoint["port"]),
                            "SIMCTL_CHILD_PULL_HOST_KEY": endpoint["publicKey"],
                            "SIMCTL_CHILD_PULL_RUN": str(uuid.uuid4())}
        for n, phase in enumerate(("save", "restart", "override"), 1):
            result = subprocess.run((*simctl, "launch", "--console-pty", "--terminate-running-process", device, bundle),
                                    env=env | {"SIMCTL_CHILD_PULL_PHASE": phase}, timeout=40,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            if f"PULL PASS {phase}" not in result.stdout:
                raise RuntimeError(f"{phase}: {result.stdout[-1000:]}")
            if trace.read_bytes().count(b"A") != n:
                raise RuntimeError(f"{phase}: expected one fresh SSH authentication")
            print(f"PASS {phase} (new cbridge process, SSH authenticated, SFTP verified)")
    finally:
        fixture.terminate()
        fixture.wait(timeout=5)
        os.close(fd)
        subprocess.run((*simctl, "uninstall", device, bundle), check=False)
PY

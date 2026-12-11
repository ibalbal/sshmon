#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

if [[ $# != 3 ]]; then
  printf 'Usage: %s SIMULATOR_UDID SSH_FIXTURE EVIDENCE_DIRECTORY\n' "$0" >&2
  exit 2
fi

device="$1"
fixture="$2"
output="$3"
work="$PWD/.build/p1-05e2"
build="${AIRTTY_C1_DERIVED_DATA:-$work/workbench-shots/derived}/Build"
products="$build/Products/Debug-iphonesimulator"
bridge="$build/Intermediates.noindex/SSHMon.build/Debug-iphonesimulator/SSHMonIOS.build/DerivedSources/libSSHMonMobileCore.a"
arch="$(uname -m)"
scratch="$(mktemp -d "$work/airtty-c1.XXXXXXXX")"
bundle="com.airtty.concurrent-auth-test"
trap 'rm -rf "$scratch"' EXIT

app="$scratch/AirTTYConcurrentAuth.app"
mkdir -p "$app" "$output"
if [[ ! -f "$bridge" || ! -f "$products/SSHMonCore.o" ]]; then
  printf 'Build SSHMonIOS for an iPhone simulator with ./scripts/build-ios.sh first.\n' >&2
  exit 1
fi
cat > "$scratch/Keychain.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>AIRTTYC1T0.$bundle</string>
<key>keychain-access-groups</key><array><string>AIRTTYC1T0.$bundle</string></array>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -swift-version 6 -strict-concurrency=complete -disable-sandbox \
  -module-cache-path "$scratch/modules" -target "$arch-apple-ios17.0-simulator" \
  -I "$products" -I "$PWD/Config/CBridge/SSHMonMobileCore" \
  Packages/SSHMonKit/Sources/SSHMonTestSupport/AirTTYTestWait.swift \
  App/iOS/MobileKeychainStore.swift \
  App/Shared/InProcess/AirTTYCredentials.swift \
  App/Shared/InProcess/AirTTYInProcessRuntime.swift \
  App/Shared/InProcess/AirTTYConnectionPresentation.swift \
  App/Shared/ConnectionPrompts/*.swift \
  App/Tests/SSHMonAppTests/AirTTYConcurrentAuthenticationScenario.swift \
  App/Tests/Prototypes/AirTTYConcurrentAuthenticationSimulator.swift \
  "$products/SSHMonCore.o" "$products/SSHMonShared.o" \
  -Xlinker -force_load -Xlinker "$bridge" -lresolv -lsqlite3 -framework Security \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$scratch/Keychain.entitlements" \
  -o "$app/AirTTYConcurrentAuth"
cp -R "$products/SSHMonKit_SSHMonCore.bundle" "$app/"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>AirTTYConcurrentAuth</string>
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
python3 - "$device" "$fixture" "$scratch" "$output" "$bundle" <<'PY'
import contextlib
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time
import uuid

device, executable, scratch, output, bundle = sys.argv[1:]
scratch, output = Path(scratch), Path(output)
ready = scratch / "ssh.json"
simctl = ("xcrun", "simctl")

with contextlib.closing(select.kqueue()) as queue:
    directory = os.open(scratch, os.O_RDONLY)
    try:
        queue.control([select.kevent(directory, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=select.KQ_NOTE_WRITE)], 0)
        fixture = subprocess.Popen([executable, ready])
        try:
            deadline = time.monotonic() + 15
            while not ready.is_file():
                remaining = max(0, deadline - time.monotonic())
                if not queue.control(None, 1, remaining):
                    raise TimeoutError("SSH loopback fixture did not publish its ready file")
            port = json.loads(ready.read_bytes())["port"]
            run = str(uuid.uuid4()).upper()
            environment = os.environ | {"SIMCTL_CHILD_AIRTTY_C1_PORT": str(port), "SIMCTL_CHILD_AIRTTY_C1_RUN": run}
            launcher = subprocess.Popen(
                (*simctl, "launch", "--console-pty", "--terminate-running-process", device, bundle),
                env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + 100
                console = bytearray()
                while True:
                    remaining = max(0, deadline - time.monotonic())
                    readable, _, _ = select.select([launcher.stdout], [], [], remaining)
                    if not readable:
                        raise TimeoutError("iPhone simulation did not complete the authentication fixture")
                    chunk = os.read(launcher.stdout.fileno(), 16384)
                    if not chunk:
                        raise RuntimeError("Simulator console closed before the scenario completed")
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                    console.extend(chunk)
                    if b"AIRTTY-C1 FAIL " in console:
                        raise RuntimeError("iPhone Simulator reported an authentication failure")
                    if b"AIRTTY-C1 PASS " in console and console.endswith(b"\n"):
                        break
                container = Path(subprocess.check_output((*simctl, "get_app_container", device, bundle, "data"), text=True).strip())
                evidence = container / "Documents" / "concurrent-auth" / run
                for name in ("hostKeyUnknown.png", "password.png"):
                    shutil.copyfile(evidence / name, output / name)
            finally:
                subprocess.run((*simctl, "terminate", device, bundle), check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                launcher.terminate()
                launcher.wait(timeout=5)
        finally:
            fixture.terminate()
            fixture.wait(timeout=5)
    finally:
        os.close(directory)
PY

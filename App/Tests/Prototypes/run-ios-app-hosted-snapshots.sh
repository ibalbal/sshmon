#!/bin/bash
# Capture typed fixtures using the real built iOS App as the XCTest host.
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: $0 <simulator-UDID> <existing Debug-iphonesimulator products path>" >&2
    exit 64
fi

repo="$(cd "$(dirname "$0")/../../.." && pwd)"
device="$1"
products="$(cd "$2" && pwd)"
work="$repo/.build/p1-05e2"
derived="$work/localization/spm-ios"
module_cache="$work/clang"
[[ -d "$derived" && -d "$module_cache" && -d "$products/SSHMonIOS.app" ]]
test_name=AirTTYIPhoneAppHostedSnapshots
bundle_id=com.airtty.p105e.hosted-fixture
app="$work/AirTTYHostedFixture.app"
plugin="$app/PlugIns/$test_name.xctest"
configuration="$work/$test_name.xctestrun"
result="$work/$test_name.xcresult"
attachments="$work/$test_name-attachments"
sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
platform="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)"

if [[ -e "$result" || -e "$attachments" ]]; then
    echo "Move the previous result or attachment directory before rerunning." >&2
    exit 73
fi

# Re-sign only the isolated simulator test copy and omit its unrelated Widget.
if [[ -d "$app" ]]; then rm -r "$app"; fi
cp -cR "$products/SSHMonIOS.app" "$app"
if [[ -d "$app/PlugIns" ]]; then rm -r "$app/PlugIns"; fi
mkdir -p "$plugin"
plutil -replace CFBundleIdentifier -string "$bundle_id" "$app/Info.plist"

xcrun swiftc -target arm64-apple-ios17.0-simulator -sdk "$sdk" \
    -F "$platform/Developer/Library/Frameworks" -I "$platform/Developer/usr/lib" \
    -I "$products" -I "$repo/Config/CBridge" -module-cache-path "$module_cache" \
    -module-name "$test_name" -swift-version 6 -emit-object \
    -o "$work/$test_name.o" "$repo/App/Tests/Prototypes/AirTTYIPhoneAppHostedSnapshots.swift"
xcrun clang -target arm64-apple-ios17.0-simulator -isysroot "$sdk" \
    -F "$platform/Developer/Library/Frameworks" -L "$platform/Developer/usr/lib" \
    -bundle -bundle_loader "$app/SSHMonIOS" -framework SwiftUI -framework UIKit -framework XCTest \
    "$work/$test_name.o" -o "$plugin/$test_name"

python3 - "$app" "$plugin" "$configuration" "$bundle_id" "$test_name" <<'PY'
import plistlib
import sys
from pathlib import Path

app, plugin, configuration = map(Path, sys.argv[1:4])
identity, test_name = sys.argv[4:6]
(plugin / "Info.plist").write_bytes(plistlib.dumps({
    "CFBundleIdentifier": identity + ".tests",
    "CFBundleExecutable": test_name,
    "CFBundlePackageType": "BNDL",
    "CFBundleVersion": "1",
    "CFBundleShortVersionString": "1.0",
    "CFBundleName": test_name,
    "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
    "MinimumOSVersion": "17.0",
}))
test_target = {
    "BlueprintName": test_name,
    "ProductModuleName": test_name,
    "TestBundlePath": f"__TESTHOST__/PlugIns/{test_name}.xctest",
    "TestHostBundleIdentifier": identity,
    "TestHostPath": f"__TESTROOT__/{app.name}",
    "DependentProductPaths": [f"__TESTROOT__/{app.name}", f"__TESTROOT__/{app.name}/PlugIns/{test_name}.xctest"],
    "IsAppHostedTestBundle": True,
    "CommandLineArguments": [
        "--screen=fleet", "--appearance=light", "--dynamic-type=large",
        "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
    ],
    "TestingEnvironmentVariables": {
        "DYLD_INSERT_LIBRARIES": "__PLATFORMS__/iPhoneSimulator.platform/Developer/usr/lib/libXCTestBundleInject.dylib",
        "DYLD_FRAMEWORK_PATH": "__PLATFORMS__/iPhoneSimulator.platform/Developer/Library/Frameworks",
        "DYLD_LIBRARY_PATH": "__PLATFORMS__/iPhoneSimulator.platform/Developer/usr/lib",
    },
    "UserAttachmentLifetime": "keepAlways",
}
configuration.write_bytes(plistlib.dumps({
    "__xctestrun_metadata__": {"FormatVersion": 2},
    "TestPlan": {"Name": "Typed iPhone fixtures", "IsDefault": True},
    "TestConfigurations": [{"Name": "Light Default", "IsEnabled": True, "TestTargets": [test_target]}],
}))
PY

codesign --force --sign - "$plugin"
codesign --force --sign - "$app"
xcodebuild test-without-building -xctestrun "$configuration" -derivedDataPath "$derived" \
    -destination "platform=iOS Simulator,id=$device" -resultBundlePath "$result" -parallel-testing-enabled NO
xcrun xcresulttool export attachments --path "$result" --output-path "$attachments"
rm -r "$result"

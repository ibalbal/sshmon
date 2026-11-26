#!/usr/bin/env bash
# Enforces Apple multiplatform Swift/SwiftUI engineering standards across SSHMon:
# 1. Xcode 16+ Buildable Folders (PBXFileSystemSynchronizedRootGroup, objectVersion = 77)
# 2. Modular Local Swift Packages under Packages/SSHMonKit & Packages/SwiftTerm
# 3. File size ceiling: every Swift source file in App/{macOS,iOS,watchOS,Shared,Widgets,Helpers}
#    and Packages/SSHMonKit/Sources <= 500 lines; every macOS SwiftUI View file <= 350 lines
# 4. Pure @Observable state management across App/macOS and App/watchOS (zero legacy ObservableObject / @Published)
# 5. Native Assets.xcassets (macOS, iOS, watchOS) & Localizable.xcstrings resources present

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

failures=0

echo "==> [1/5] Checking Xcode 16+ Buildable Folders project structure..."
if ! grep -qE "objectVersion = 7[0-9];" SSHMon.xcodeproj/project.pbxproj; then
    echo "FAIL: SSHMon.xcodeproj is not using Xcode 16+ objectVersion >= 70"
    failures=$((failures + 1))
fi
if ! grep -q "PBXFileSystemSynchronizedRootGroup" SSHMon.xcodeproj/project.pbxproj; then
    echo "FAIL: SSHMon.xcodeproj is missing PBXFileSystemSynchronizedRootGroup"
    failures=$((failures + 1))
fi
if [[ -f "Package.swift" || -f "scripts/generate-xcode-project.py" || -d ".swiftpm" ]]; then
    echo "FAIL: Legacy root Package.swift, .swiftpm/, or generate-xcode-project.py still exists"
    failures=$((failures + 1))
fi

echo "==> [2/5] Checking Assets.xcassets & String Catalog resources..."
for required_path in \
    "App/macOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "App/macOS/Resources/Localizable.xcstrings" \
    "App/iOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "App/watchOS/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json" \
    "Packages/SSHMonKit/Package.swift" \
    "Packages/SwiftTerm/Package.swift" \
    "scripts/test-all.sh"; do
    if [[ ! -f "$required_path" ]]; then
        echo "FAIL: Missing required resource/package file: $required_path"
        failures=$((failures + 1))
    fi
done

echo "==> [3/5] Checking Swift source file line limits across all targets (hard ceiling <= 500 lines)..."
while IFS= read -r -d '' file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if (( lines > 500 )); then
        echo "FAIL: $file has $lines lines (exceeds 500-line ceiling)"
        failures=$((failures + 1))
    fi
done < <(find \
    App/macOS \
    App/iOS \
    App/watchOS \
    App/Shared \
    App/Widgets \
    App/Helpers \
    Packages/SSHMonKit/Sources \
    -name '*.swift' -print0)

echo "==> [4/5] Checking macOS SwiftUI View file line limits (<= 350 lines)..."
while IFS= read -r -d '' file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if (( lines > 350 )); then
        echo "FAIL: View file $file has $lines lines (exceeds 350-line View limit)"
        failures=$((failures + 1))
    fi
done < <(find \
    App/macOS/Fleet/Workspace \
    App/macOS/SharedUI \
    App/macOS/Settings \
    App/macOS/MonitorPanels/Dock \
    App/macOS/MonitorPanels/HostPanel \
    App/macOS/Terminal/Views \
    App/macOS/SFTP/Views \
    App/macOS/Mesh/Views \
    -name '*.swift' -print0)

echo "==> [5/5] Checking pure @Observable adoption across App/macOS and App/watchOS..."
if grep -rnE 'ObservableObject|@ObservedObject|@StateObject|@Published' App/macOS/ App/watchOS/; then
    echo "FAIL: Legacy Combine ObservableObject/@Published/@ObservedObject found in App/macOS/ or App/watchOS/"
    failures=$((failures + 1))
fi

if (( failures > 0 )); then
    echo "Apple standards check FAILED with $failures issue(s)."
    exit 1
fi

max_app=$(find App/macOS App/iOS App/watchOS App/Shared App/Widgets App/Helpers -name '*.swift' -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk '{print $1 " (" $2 ")"}')
max_pkg=$(find Packages/SSHMonKit/Sources -name '*.swift' -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk '{print $1 " (" $2 ")"}')
echo "PASS: All Apple development standard checks passed!"
echo "  - Largest App Swift file: $max_app"
echo "  - Largest SSHMonKit file: $max_pkg"

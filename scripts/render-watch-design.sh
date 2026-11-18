#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
preview_dir="$PWD/.build/watch-preview"
mkdir -p "$preview_dir" "$PWD/.build/module-cache"
xcrun swiftc -parse-as-library -emit-library -emit-module -module-name ServerMonitorShared \
  -module-cache-path "$PWD/.build/module-cache" Sources/ServerMonitorShared/*.swift \
  -o "$preview_dir/libServerMonitorShared.dylib" -emit-module-path "$preview_dir/ServerMonitorShared.swiftmodule"
xcrun swiftc -parse-as-library -module-cache-path "$PWD/.build/module-cache" \
  -I "$preview_dir" -L "$preview_dir" -lServerMonitorShared \
  -Xlinker -rpath -Xlinker "$preview_dir" \
  Watch/Shared/WatchDesign.swift scripts/render-watch-design.swift -o "$preview_dir/render"
"$preview_dir/render" "${1:-$PWD/build/watch-design-preview}"

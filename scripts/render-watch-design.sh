#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
preview_dir="$PWD/.build/watch-preview"
mkdir -p "$preview_dir" "$PWD/.build/module-cache"
xcrun swiftc -parse-as-library -emit-library -emit-module -module-name SSHMonShared \
  -module-cache-path "$PWD/.build/module-cache" Packages/SSHMonKit/Sources/SSHMonShared/*.swift \
  -o "$preview_dir/libSSHMonShared.dylib" -emit-module-path "$preview_dir/SSHMonShared.swiftmodule"
xcrun swiftc -parse-as-library -module-cache-path "$PWD/.build/module-cache" \
  -I "$preview_dir" -L "$preview_dir" -lSSHMonShared \
  -Xlinker -rpath -Xlinker "$preview_dir" \
  App/Shared/watchOS/WatchDesign.swift App/Shared/watchOS/WatchMotion.swift App/Shared/watchOS/WatchRings.swift \
  scripts/render-watch-design.swift -o "$preview_dir/render"
"$preview_dir/render" "${1:-$PWD/build/watch-design-preview}"

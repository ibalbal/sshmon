#!/bin/bash
set -euo pipefail
TASK_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(cd "$TASK_DIR/../.." && pwd)"
cd "$TASK_DIR"
export CLANG_MODULE_CACHE_PATH="$PROJECT_ROOT/.build/apple-vpn-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift build --disable-sandbox --scratch-path "$PROJECT_ROOT/.build/apple-vpn-spm" --cache-path "$PROJECT_ROOT/.build/cache"
PROBE_APP="$PROJECT_ROOT/build/SSHMon Apple VPN Preflight.app"
mkdir -p "$PROBE_APP/Contents/MacOS"
cp "$PROJECT_ROOT/.build/apple-vpn-spm/debug/AppleVPNProbe" "$PROBE_APP/Contents/MacOS/AppleVPNProbe"
python3 - "$PROBE_APP" <<'PY'
import plistlib,sys
from pathlib import Path
p=Path(sys.argv[1])/'Contents/Info.plist'
p.write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.sshmon.AppleVPNProbe.preflight','CFBundleExecutable':'AppleVPNProbe','CFBundleName':'SSHMon Apple VPN Preflight','CFBundlePackageType':'APPL','CFBundleShortVersionString':'0.1.0','CFBundleVersion':'1','LSMinimumSystemVersion':'15.0','NSPrincipalClass':'NSApplication','NSLocalNetworkUsageDescription':'验证 Apple 原生 VPN API 的权限和配置读取能力。'}))
PY
# No restricted entitlements are forged for this ad-hoc preflight app.
# Real connection testing requires the developer-signed Xcode target instead.
codesign --force --sign - "$PROBE_APP"
echo "$PROBE_APP"

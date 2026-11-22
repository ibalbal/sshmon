#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:$HOME/go/bin:$PATH"
for sdk_bin in "$HOME"/sdk/go*/bin "$HOME"/go/sdk/go*/bin /opt/homebrew/opt/go/libexec/bin; do
  if [[ -d "$sdk_bin" ]]; then export PATH="$sdk_bin:$PATH"; fi
done

if ! command -v go >/dev/null 2>&1; then
  echo "error: Go toolchain not found in PATH." >&2
  exit 1
fi

export GOCACHE="${GOCACHE:-/tmp/sm-gocache-ios}"

# Locate shared offline module cache (works in both main repo and git worktrees)
COMMON_GIT_DIR="$(git rev-parse --git-common-dir 2>/dev/null || echo "")"
MAIN_REPO_ROOT=""
if [[ -n "$COMMON_GIT_DIR" ]]; then
  MAIN_REPO_ROOT="$(cd "$COMMON_GIT_DIR/.." 2>/dev/null && pwd || echo "")"
fi

if [[ -d "$ROOT/.build/gopath/pkg/mod" ]]; then
  export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPATH="$ROOT/.build/gopath"
  export GOMODCACHE="$ROOT/.build/gopath/pkg/mod"
elif [[ -n "$MAIN_REPO_ROOT" && -d "$MAIN_REPO_ROOT/.build/gopath/pkg/mod" ]]; then
  export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPATH="$MAIN_REPO_ROOT/.build/gopath"
  export GOMODCACHE="$MAIN_REPO_ROOT/.build/gopath/pkg/mod"
else
  export GOPROXY="${GOPROXY:-https://proxy.golang.org|https://goproxy.cn|https://mirrors.aliyun.com/goproxy/|direct}"
fi

STAGE_DIR="$ROOT/.build/mobile-stage"
OUT_XCFW="$ROOT/.build/SSHMonMobileCore.xcframework"
rm -rf "$STAGE_DIR" "$OUT_XCFW"
mkdir -p "$STAGE_DIR/iphoneos" "$STAGE_DIR/iphonesimulator-arm64" "$STAGE_DIR/iphonesimulator-amd64" "$STAGE_DIR/iphonesimulator" "$STAGE_DIR/headers"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
CLANG_IOS="$(xcrun --sdk iphoneos --find clang)"
CLANG_SIM="$(xcrun --sdk iphonesimulator --find clang)"
MIN_IOS="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"

echo "[1/4] Building Go c-archive for iphoneos (arm64)..."
(
  cd "$ROOT/mesh"
  CGO_ENABLED=1 GOOS=ios GOARCH=arm64 SDKROOT="$IOS_SDK" \
    CC="$CLANG_IOS" \
    CGO_CFLAGS="-isysroot $IOS_SDK -miphoneos-version-min=$MIN_IOS -arch arm64 -fembed-bitcode=off" \
    CGO_LDFLAGS="-isysroot $IOS_SDK -miphoneos-version-min=$MIN_IOS -arch arm64" \
    go build -trimpath -buildmode=c-archive \
      -o "$STAGE_DIR/iphoneos/libSSHMonMobileCore.a" \
      ./mobile/cbridge
)

echo "[2/4] Building Go c-archive for iphonesimulator (arm64)..."
(
  cd "$ROOT/mesh"
  CGO_ENABLED=1 GOOS=ios GOARCH=arm64 SDKROOT="$SIM_SDK" \
    CC="$CLANG_SIM" \
    CGO_CFLAGS="-isysroot $SIM_SDK -mios-simulator-version-min=$MIN_IOS -arch arm64" \
    CGO_LDFLAGS="-isysroot $SIM_SDK -mios-simulator-version-min=$MIN_IOS -arch arm64" \
    go build -trimpath -buildmode=c-archive \
      -o "$STAGE_DIR/iphonesimulator-arm64/libSSHMonMobileCore.a" \
      ./mobile/cbridge
)

echo "[3/4] Building Go c-archive for iphonesimulator (x86_64)..."
(
  cd "$ROOT/mesh"
  CGO_ENABLED=1 GOOS=ios GOARCH=amd64 SDKROOT="$SIM_SDK" \
    CC="$CLANG_SIM" \
    CGO_CFLAGS="-isysroot $SIM_SDK -mios-simulator-version-min=$MIN_IOS -arch x86_64" \
    CGO_LDFLAGS="-isysroot $SIM_SDK -mios-simulator-version-min=$MIN_IOS -arch x86_64" \
    go build -trimpath -buildmode=c-archive \
      -o "$STAGE_DIR/iphonesimulator-amd64/libSSHMonMobileCore.a" \
      ./mobile/cbridge
)

lipo -create \
  "$STAGE_DIR/iphonesimulator-arm64/libSSHMonMobileCore.a" \
  "$STAGE_DIR/iphonesimulator-amd64/libSSHMonMobileCore.a" \
  -output "$STAGE_DIR/iphonesimulator/libSSHMonMobileCore.a"

cat > "$STAGE_DIR/headers/SSHMonMobileCore.h" <<'EOF'
#ifndef SSHMON_MOBILE_CORE_H
#define SSHMON_MOBILE_CORE_H

#include <stdint.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

char* SMMobile_Init(const char* stateDir);
char* SMMobile_MeshCall(const char* reqJSON);
int32_t SMMobile_RespondPrompt(const char* promptID, int32_t approved);

int64_t SMMobile_StartCollector(const char* reqJSON);
char* SMMobile_PollCollector(int64_t handle, int32_t timeoutMs);
void SMMobile_StopCollector(int64_t handle);

int64_t SMMobile_OpenTerminal(const char* reqJSON);
int32_t SMMobile_ReadTerminal(int64_t handle, int32_t timeoutMs, uint8_t** outBytes, int32_t* outLen, char** outMetaJSON);
int32_t SMMobile_WriteTerminal(int64_t handle, const uint8_t* data, int32_t length);
int32_t SMMobile_ResizeTerminal(int64_t handle, int32_t cols, int32_t rows);
void SMMobile_CloseTerminal(int64_t handle);

void SMMobile_FreeString(char* ptr);
void SMMobile_FreeBytes(void* ptr);

#ifdef __cplusplus
}
#endif

#endif /* SSHMON_MOBILE_CORE_H */
EOF

cat > "$STAGE_DIR/headers/module.modulemap" <<'EOF'
module SSHMonMobileCore {
    header "SSHMonMobileCore.h"
    export *
}
EOF

echo "[4/4] Packaging SSHMonMobileCore.xcframework..."
xcodebuild -create-xcframework \
  -library "$STAGE_DIR/iphoneos/libSSHMonMobileCore.a" \
  -headers "$STAGE_DIR/headers" \
  -library "$STAGE_DIR/iphonesimulator/libSSHMonMobileCore.a" \
  -headers "$STAGE_DIR/headers" \
  -output "$OUT_XCFW"

echo "Built XCFramework: $OUT_XCFW"

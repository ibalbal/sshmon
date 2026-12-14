#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${PROBE_BUILD_DIR:-/tmp/p2-04-r1-probe-build}"
APP_BUNDLE="${BUILD_DIR}/MetalLatencyProbe.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
BIN_PATH="${MACOS_DIR}/MetalLatencyProbe"

mkdir -p "${MACOS_DIR}" "${BUILD_DIR}/module-cache"
cp "${SCRIPT_DIR}/Sources/Info.plist" "${CONTENTS_DIR}/Info.plist"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
echo "[build] compiling MetalLatencyProbe (-O, macOS SDK: ${SDK_PATH})"

CLANG_MODULE_CACHE_PATH="${BUILD_DIR}/module-cache" \
swiftc \
    -O \
    -module-cache-path "${BUILD_DIR}/module-cache" \
    -sdk "${SDK_PATH}" \
    -target arm64-apple-macos15.0 \
    -framework AppKit \
    -framework Metal \
    -framework QuartzCore \
    -framework CoreGraphics \
    -framework OSLog \
    -o "${BIN_PATH}" \
    "${SCRIPT_DIR}/Sources/ProbeConfig.swift" \
    "${SCRIPT_DIR}/Sources/ProbeEnvironment.swift" \
    "${SCRIPT_DIR}/Sources/ProbeRenderer.swift" \
    "${SCRIPT_DIR}/Sources/ProbeRunner.swift" \
    "${SCRIPT_DIR}/Sources/ProbeColdWindowRunner.swift" \
    "${SCRIPT_DIR}/Sources/main.swift"

echo "[build] built ${APP_BUNDLE}"

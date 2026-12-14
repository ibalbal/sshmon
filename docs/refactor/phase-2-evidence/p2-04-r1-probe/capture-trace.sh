#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${PROBE_BUILD_DIR:-/tmp/p2-04-r1-probe-build}"
BIN="${BUILD_DIR}/MetalLatencyProbe.app/Contents/MacOS/MetalLatencyProbe"

OPT_LAYER="${OPT_LAYER:-backing}"
OPT_DRAWABLES="${OPT_DRAWABLES:-3}"
TRACE_OUT="${SCRIPT_DIR}/metal-system-trace-nextdrawable.trace"

if [[ ! -x "${BIN}" ]]; then
    "${SCRIPT_DIR}/build.sh"
fi

rm -rf "${TRACE_OUT}"

echo "[trace] recording Metal System Trace for optimal nextDrawable() (${OPT_LAYER}_d${OPT_DRAWABLES}) -> ${TRACE_OUT}"
xcrun xctrace record \
    --template "Metal System Trace" \
    --output "${TRACE_OUT}" \
    --time-limit 18s \
    --launch -- "${BIN}" --mode trace-direct --screen builtin --layer "${OPT_LAYER}" --drawables "${OPT_DRAWABLES}" --output-dir "${SCRIPT_DIR}"

echo "[trace] exporting table of contents -> ${SCRIPT_DIR}/trace-toc.xml"
xcrun xctrace export --input "${TRACE_OUT}" --toc --output "${SCRIPT_DIR}/trace-toc.xml"
echo "[trace] done"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${PROBE_BUILD_DIR:-/tmp/p2-04-r1-probe-build}"
BIN="${BUILD_DIR}/MetalLatencyProbe.app/Contents/MacOS/MetalLatencyProbe"

"${SCRIPT_DIR}/build.sh"

echo "=== 1/4: Historical CAMetalDisplayLink 8-Config A/B Matrix (backing/sublayer x d2/d3 x l1/l2) ==="
"${BIN}" --mode matrix --screen builtin --output-dir "${SCRIPT_DIR}"

echo "=== 2/4: On-Demand nextDrawable() + CADisplayLink 4-Config A/B Matrix (backing/sublayer x d2/d3) ==="
"${BIN}" --mode direct --screen builtin --output-dir "${SCRIPT_DIR}"

OPT_LAYER="${OPT_LAYER:-backing}"
OPT_DRAWABLES="${OPT_DRAWABLES:-3}"

echo "=== 3/4: Optimal nextDrawable() >= 1,000-Sample Acceptance Baseline (${OPT_LAYER}_d${OPT_DRAWABLES}) ==="
"${BIN}" --mode direct-optimal --screen builtin --layer "${OPT_LAYER}" --drawables "${OPT_DRAWABLES}" --output-dir "${SCRIPT_DIR}"

echo "=== 4/4: Optimal nextDrawable() Cold-Start New-Window Baseline (n=1,000, ${OPT_LAYER}_d${OPT_DRAWABLES}) ==="
"${BIN}" --mode direct-cold-window --screen builtin --layer "${OPT_LAYER}" --drawables "${OPT_DRAWABLES}" --samples 1000 --output-dir "${SCRIPT_DIR}"

python3 "${SCRIPT_DIR}/analyze.py" --dir "${SCRIPT_DIR}" --json-out "${SCRIPT_DIR}/analysis-summary.json"

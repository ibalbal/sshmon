# P2-04 Rework 1 · Standalone Minimal Metal Latency Probe (`B1` & `取缓冲方式改定`)

Completely standalone, reproducible macOS `.regular` Metal host app (zero AirTTY / SwiftTerm dependencies) measuring observed display presentation latency across:
1. Historical `CAMetalDisplayLink.Update.drawable` 8-config A/B matrix (`backing` vs `sublayer` × `maximumDrawableCount` 2/3 × `preferredFrameLatency` 1.0/2.0).
2. On-demand `CAMetalLayer.nextDrawable()` + per-window `NSView.displayLink` (`CADisplayLink`) cadence clock 4-config A/B matrix (`backing` vs `sublayer` × `maximumDrawableCount` 2/3, `allowsNextDrawableTimeout = true`).
3. Optimal `nextDrawable()` ≥ 1,000-sample acceptance baseline (`backing` + `maximumDrawableCount = 3`).
4. Real Instruments `Metal System Trace` capture + XML/text summary.

## Build & Reproduce

```sh
# Build standalone MetalLatencyProbe.app into /tmp/p2-04-r1-probe-build/
./docs/refactor/phase-2-evidence/p2-04-r1-probe/build.sh

# Run full suite (historical CAMetalDisplayLink matrix + nextDrawable matrix + >=1,000-sample optimal baseline)
./docs/refactor/phase-2-evidence/p2-04-r1-probe/run.sh

# Capture Instruments Metal System Trace on optimal nextDrawable() path
./docs/refactor/phase-2-evidence/p2-04-r1-probe/capture-trace.sh

# Re-analyze all raw CSVs
python3 ./docs/refactor/phase-2-evidence/p2-04-r1-probe/analyze.py \
  --dir ./docs/refactor/phase-2-evidence/p2-04-r1-probe \
  --json-out ./docs/refactor/phase-2-evidence/p2-04-r1-probe/analysis-summary.json
```

## Directory Contents

- `Sources/`: Full standalone Swift source (`main.swift`, `ProbeConfig.swift`, `ProbeEnvironment.swift`, `ProbeRenderer.swift`, `ProbeRunner.swift`, `Info.plist`).
- `raw-matrix-{frames,inputs}.csv`, `raw-matrix-environment.json`: Historical 8-config `CAMetalDisplayLink` A/B matrix (10,248 frames, 3,760 input events).
- `raw-nextdrawable-matrix-{frames,inputs}.csv`, `raw-nextdrawable-matrix-environment.json`: 4-config on-demand `nextDrawable()` + `CADisplayLink` A/B matrix (4,791 frames, 2,020 input events).
- `raw-nextdrawable-optimal-1000-{frames,inputs}.csv`, `raw-nextdrawable-optimal-1000-environment.json`: Optimal `backing` + `maximumDrawableCount = 3` acceptance baseline (3,927 frames, 2,145 events including 1,050 discrete + 1,050 continuous random-phase samples).
- `metal-system-trace-nextdrawable.trace`, `trace-toc.xml`, `trace-summary.txt`, `raw-trace-trace_direct_backing_d3-*.csv`: Instruments `Metal System Trace` recording and exported summary.
- `analysis-summary.json`: Machine-readable percentile summary across all datasets.
- `summary.md`: Full objective report, config recommendation, and Round 1 8T root-cause analysis.

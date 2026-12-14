# P2-04 Rework 1 · B1 Independent Minimal Metal Latency Baseline Report

> **Objective reporting discipline**: All numbers below are **observed host platform values** (`平台实测值`) measured in a standalone foreground `.regular` macOS Metal app with zero AirTTY / SwiftTerm code. This report makes **no claim of a universal "platform floor"** and **no claim of "zero extra kernel frames"**.

---

## 1. Host, Display, Window & Metal Configuration Verification

All compared datasets (`raw-matrix`, `raw-nextdrawable-matrix`, `raw-nextdrawable-optimal-1000`, `raw-trace-trace_direct_backing_d3`) were recorded on the **same display** under verified foreground conditions:

| Control Variable | Verified Runtime Value |
|---|---|
| Host / OS / SDK | Apple M2 Max (38-core GPU, unified memory, 53,084 MiB recommended working set), macOS 26.6 (`25G72`), Xcode/SDK 27.2 |
| Target Display | Built-in Liquid Retina XDR Display (`Built-in Retina Display`, `CGDisplayIsBuiltin == true`, `3456×2234`, `scale = 2.0`, `Color LCD`) |
| Display Refresh Cadence | Active mode **60 Hz** (`maximumFramesPerSecond = 60`, nominal `T = 16.6667 ms`, empirically measured steady-state `T = 16.6670 ms` from consecutive non-zero `presentedTime` intervals; display hardware also advertises 47.95 / 48 / 50 / 59.94 / 60 / 120 Hz modes) |
| App & Window State | Genuine `.app` bundle (`com.airtty.p204.metallatencyprobe`), `activationPolicy = .regular`, `windowLevel = 0 (.normal)`, `windowIsVisible = true`, `occlusionStateVisible = true`, `overlappingNormalWindows = []` (`isUnobstructed = true`), `screenIsLocked = false`, `screenIsAsleep = false`. Per-frame audit (`analyze.py`): **100% foreground active & key** on all primary datasets (`raw-nextdrawable-optimal-1000`: `3,940/3,940`, `raw-nextdrawable-matrix`: `4,791/4,791`, `raw-trace-trace_direct_backing_d3`: `190/190`); historical `raw-matrix` per-config active/key counts explicitly disclosed in §5. |
| Main RunLoop | Live normal `NSApp.run()` (non-blocking timers/callbacks; Instruments `potential-hangs (>100ms) = 0`) |
| Fixed Layer / Metal Settings | `pixelFormat = .bgra8Unorm_srgb`, `colorspace = kCGColorSpaceSRGB`, `isOpaque = true`, `backgroundColor` opaque (`alpha = 1.0`), `wantsExtendedDynamicRangeContent = false` (EDR off), `framebufferOnly = true`, `displaySyncEnabled = true`, `presentsWithTransaction = false`, `allowsNextDrawableTimeout = true` (on `nextDrawable()` path), `drawableSize = 1920×1200` (`960×600 pt @ 2x`) |
| Layer Attachment A/B | `backing`: `DirectMetalBackingView` (`makeBackingLayer()` returns `CAMetalLayer`, `view.layer === metalLayer`, chain `CAMetalLayer -> NSViewBackingLayer -> CALayer -> CALayer`) vs `sublayer`: `CALayer` host + `addSublayer(metalLayer)` (`view.layer !== metalLayer`, chain `CAMetalLayer -> CALayer -> NSViewBackingLayer -> CALayer -> CALayer`) |
| Per-Frame GPU Workload | Minimal real render pass: varying opaque sRGB clear color + 1 colored triangle via vertex/fragment shader (`gpu_dur P50 = 0.05 ms`, `P95 = 0.06 ms`) |

---

## 2. Optimal Configuration Recommendation (for `@sched` & `@bench`)

Under the updated contract (`P2-00-interface.md` §5.2.1「取缓冲方式改定」: render-thread-exclusive on-demand `CAMetalLayer.nextDrawable()` + per-window `NSView.displayLink` / `CADisplayLink` cadence clock):

```swift
TerminalMetalLayerConfiguration(
    useDirectBackingLayer: true,          // Direct CAMetalLayer backing view (makeBackingLayer / view.layer = metalLayer)
    maximumDrawableCount: 3,              // CRITICAL: 3 sustains full 60 fps & 0 idle-burst drops; 2 starves continuous to ~40 fps!
    allowsNextDrawableTimeout: true,      // Required by §5.2.1; nil triggers non-blocking recovery retry
    displaySyncEnabled: true,             // VSync-aligned presentation
    presentsWithTransaction: false,       // Avoids synchronous CoreAnimation transaction blocking
    framebufferOnly: true,                // Optimal scanout/bandwidth path
    isOpaque: true,                       // Opaque sRGB surface
    wantsExtendedDynamicRangeContent: false
)
```

### Why `backing` + `maximumDrawableCount = 3` (NOT `2`) is Strictly Optimal on `nextDrawable()`
1. **Why `maximumDrawableCount = 3` beats `2` decisively on `nextDrawable()` + `CADisplayLink`**:
   - On macOS windowed composited scanout, a `CADisplayLink`-paced frame spans **`2.00T` (`33.31 ms`)** from tick to hardware `presentedTime` (1T app/GPU/commit + 1T WindowServer compositor scanout).
   - With `maximumDrawableCount = 2` and non-blocking in-flight gating (`inFlight < maximumDrawableCount` recycled on completed + presented), frame `k-2`'s `presented` callback arrives right around vsync `k` (`~0.3 ms` after scanout), so tick `k` frequently sees `inFlight == 2` and skips a tick!
   - Empirically in `raw-nextdrawable-matrix`:
     - **`d2` continuous cadence degraded**: frame interval P95 doubled from **`16.67 ms (1.00T)` -> `33.33 ms (2.00T)`**, throughput dropped from **517 frames (60.0 fps) -> 349 frames (~40.5 fps)** in `direct_random_input_continuous`, and continuous random-input P95 degraded by **+13.0 ms (+0.78T)** (`62.04 ms / 3.72T` vs `49.07 ms / 2.94T`).
     - **`d2` idle-burst dropped frame 0 in 10/10 trials**: submitting frame 0 immediately + frame 1 on the next `CADisplayLink` tick exhausted both buffers before scanout -> **10/10 `presentedTime == 0`** (`P50 = 39.37 ms / 2.36T`, `P95 = 40.66 ms / 2.44T`), whereas **`backing_d3` had 0/10 drops (`P50 = 23.90 ms / 1.43T`, `P95 = 24.29 ms / 1.46T`)**.
     - **`d2` `nextDrawable()` acquire time spiked 16×–40×**: `P95 = 0.84 ms`, `max = 4.35–17.61 ms` vs `backing_d3` `P50 = 0.03–0.04 ms`, `P95 = 0.05–0.12 ms`.
2. **Why `backing` beats `sublayer` on `d3`**:
   - Tighter `nextDrawable()` acquire latency (`P50 = 0.04 ms, P95 = 0.05 ms` vs `sublayer_d3` `P50 = 0.11 ms, P95 = 0.15 ms`).
   - Cleaner idle wakeups in matrix comparison: `direct_idle_single` P95 `21.00 ms (1.26T)` vs `sublayer_d3` `26.21 ms (1.57T)` / P99 `23.65 ms` vs `33.84 ms`; `direct_idle_burst` `0/160` drops (`P95 = 24.29 ms / 1.46T`) vs `sublayer_d3` `1/160` drop (`P95 = 42.42 ms / 2.55T`).
   - Eliminates an unnecessary intermediate `CALayer` (`CAMetalLayer -> NSViewBackingLayer` instead of `CAMetalLayer -> CALayer -> NSViewBackingLayer`).
   - Note: Instruments `Metal System Trace` confirms that in **windowed** (non-fullscreen) mode, macOS WindowServer still composites the surface (`direct-to-display: No`, `MetalLatencyProbe: display rejected`) rather than direct-to-display scanout; backing layer nevertheless minimizes CoreAnimation layer overhead and improves acquire/idle tail latency.
3. **Important Swift 6.4.2 Compiler Footgun Observed During Probe Construction (Advisory for `@sched`)**:
   - Storing an optional closure directly inside `OSAllocatedUnfairLock<TickHandler?>` and reading it with `lock.withLock { $0 }` causes `swiftc 6.4.2 -O` to write a newly allocated generic reabstraction thunk **back into the lock storage** on every single `withLock` call, building an unbounded thunk linked list that overflows the 512 KB background thread stack on deallocation!
   - Fix: always wrap closures inside a concrete `struct State { var handler: TickHandler? }` inside `OSAllocatedUnfairLock<State>`.

---

## 3. Primary Acceptance Baseline: Optimal `nextDrawable()` (`backing` + `d3`, `≥ 1,000` Samples)

Source: `raw-nextdrawable-optimal-1000-{frames,inputs}.csv`, `raw-nextdrawable-optimal-1000-environment.json`  
Display: `Built-in Retina Display`, empirically measured **`T = 16.6670 ms` (`60.00 Hz`)**  
Per-frame foreground audit: **`3,940 / 3,940` frames (`100%`) `app_active = 1`, `key_window = 1`, `window_occluded = 0`, `screen_locked = 0`**  
Totals: **3,940 frames**, **0 `nil` drawables (`0 / 3,940`)**, **0 `presentedTime == 0` frames (`0 / 3,940`)**, **0 timeouts (`0 / 2,145`)**.

| Workload (`direct_opt_backing_d3`) | Samples (`n`) | Timeouts | `nil` Drawables | `presentedTime == 0` | Metric | P50 | P95 | P99 | Min / Max |
|---|---:|---:|---:|---:|---|---:|---:|---:|---:|
| **`direct_continuous`** (`CADisplayLink`-paced) | 360 (349 steady) | 0 | 0 | 0 | `cb -> presented` | **33.30 ms** (2.00T) | **43.30 ms** (2.60T) | **49.97 ms** (3.00T) | 33.26 / 49.97 ms |
| **`direct_continuous`** (cadence) | 348 intervals | — | — | — | `ΔpresentedTime` | **16.67 ms** (1.00T) | **16.67 ms** (1.00T) | **33.33 ms** (2.00T) | 16.67 / 33.33 ms |
| **`direct_continuous`** (acquire) | 349 steady | — | — | — | `nextDrawable()` | **0.09 ms** (0.01T) | **0.14 ms** (0.01T) | **0.16 ms** (0.01T) | 0.01 / 0.40 ms |
| **`direct_idle_single`** (≥ 580 ms idle, immediate) | 30 | 0 | 0 | 0 | `event -> presented` | **19.44 ms** (1.17T) | **22.19 ms** (1.33T) | **32.78 ms** (1.97T) | 19.12 / 36.23 ms |
| **`direct_idle_burst`** (≥ 580 ms idle, frame 0 immediate + 15 `CADisplayLink`) | 15 (240 frames) | 0 | 0 | 0 | `event -> 1st valid pres` | **24.28 ms** (1.46T) | **24.34 ms** (1.46T) | **24.35 ms** (1.46T) | 19.46 / 24.35 ms |
| **`direct_random_input`** (discrete immediate, uniform `[0, T)` phase) | **1,050** | **0** | **0** | **0** | `event -> presented` | **26.44 ms** (1.59T) | **35.35 ms** (2.12T) | **48.39 ms** (2.90T) | 14.09 / 60.69 ms |
| **`direct_random_input_continuous`** (`CADisplayLink`-paced continuous, uniform `[0, T)` phase) | **1,050** (2,260 frames) | **0** | **0** | **0** | `event -> presented` | **42.33 ms** (2.54T) | **52.91 ms** (3.17T) | **65.09 ms** (3.91T) | 33.36 / 78.97 ms |

### Kernel Acceptance Target Reference (`probe_optimal + 0.5T`, where `0.5T = 8.33 ms`)
- **Discrete random-phase interaction** (echo / single-step / appearance switch with immediate submit): Probe P95 = **`35.35 ms (2.12T)`** → Kernel hard ceiling (`+0.5T`) = **`43.68 ms (2.62T)`**.
- **Continuous `CADisplayLink`-paced interaction** (scroll / drag-select / continuous flood): Probe P95 = **`52.91 ms (3.17T)`** (quiet 4-config matrix P95 = `49.07 ms / 2.94T`) → Kernel hard ceiling (`+0.5T`) = **`61.24 ms (3.67T)`** (or `57.40 ms / 3.44T` against quiet matrix).
- **Idle ≥ 500 ms first discrete submit**: Probe P50 = **`19.44 ms (1.17T)`**, P95 = **`22.19 ms (1.33T)`** → Kernel hard ceiling (`+0.5T`) = **`30.52 ms (1.83T)`**.
- **Idle ≥ 500 ms burst submit**: Probe P50 = **`24.28 ms (1.46T)`**, P95 = **`24.34 ms (1.46T)`** → Kernel hard ceiling (`+0.5T`) = **`32.67 ms (1.96T)`**.

### 3.2 Cold-Start New-Window Baseline (`direct_cold_new_window`, `n = 1,000`, `P2-04-R1b`「基线按场景对齐」)

Source: `raw-nextdrawable-cold-window-{frames,inputs,trials}.csv`, `raw-nextdrawable-cold-window-environment.json`, `../p2-04-r1b-probe-cold.txt`  
Display: Active host display at capture (`PHL 241P8Q`, `id=2`, `1920×1080 @ 60.00 Hz`, `T = 16.6667 ms`, `scale = 1.0`, matching `StandaloneMacMetalHost` `640×384` `NSWindow` + direct backing `CAMetalLayer` `d3`, `allowsNextDrawableTimeout = true`, `framebufferOnly = true`, `isOpaque = true`, SDR `bgra8Unorm_srgb`, `presentsWithTransaction = false`, `displaySyncEnabled = true`, EDR off, process-wide `[.userInitiated, .idleDisplaySleepDisabled]`).  
Foreground & mapping audit (`analyze.py`):
- At `tWindowCreated` (immediately after `makeKeyAndOrderFront` + `flushAppKitEvents`): **`1,000 / 1,000` (`100%`) `app_active = 1`, `key_window = 1`, `screen_locked = 0`**, and **`0 / 1,000` `occlusionState.visible`** — directly proving macOS WindowServer has not yet mapped a freshly created `NSWindow` at `tWindowCreated`, which causes WindowServer to drop initial unmapped frames with `presentedTime == 0` (`1,858` total `cold_window_unmapped_drop` frames across `1,000` trials, avg `1.86` drops/trial; all drops are **counted in latency and never exempted**).
- At first valid non-zero presentation (right before teardown): **`1,000 / 1,000` (`100%`) `app_active = 1`, `key_window = 1`, `window_occluded = 0`, `screen_locked = 0`** (`overlappingNormalWindows = []`, `unobstructed = true`).
- Totals: **1,000 fresh windows (`2,858` frame submits)**, **0 `nil` drawables**, **0 watchdog triggers** (100 ms missing-`addPresentedHandler` watchdog armed on every submit), **0 timeouts (`0 / 1,000`)**.
- Retry-cadence A/B control (200-sample verification on the same display): `4 ms` bounded-backoff retry (`P50 = 49.48 ms / P95 = 87.98 ms`) beat `CADisplayLink` tick retry (`P50 = 52.77 ms / P95 = 100.10 ms`) by **`-12.1 ms` at P95**, so the stricter/faster `4 ms` retry is locked as the optimal `direct_cold_new_window` baseline.

| Metric (`direct_cold_backing_d3`, `n = 1,000`) | Timeouts | `nil` / Watchdog | Dropped (`presentedTime == 0`) | P50 | P95 | P99 | Min / Max | Kernel Gate (`+0.5T`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **`probe_cold_first_frame`** (`t0 -> first valid presentedTime`) | **0** | 0 / 0 | 1,858 (counted) | **49.48 ms** (2.97T) | **87.98 ms** (5.28T) | **102.81 ms** (6.17T) | 33.40 / 106.19 ms | **96.31 ms (5.78T)** |
| **`probe_cold_host_nswindow`** (`t0 -> windowCreated`) | 0 | — | — | **13.79 ms** (0.83T) | **19.74 ms** (1.18T) | **21.51 ms** (1.29T) | 8.04 / 23.94 ms | — |
| **`probe_cold_after_window_to_pres`** (`windowCreated -> presentedTime`) | **0** | 0 / 0 | 1,858 (counted) | **34.68 ms** (2.08T) | **70.39 ms** (4.22T) | **87.43 ms** (5.25T) | 21.61 / 88.24 ms | **78.72 ms (4.72T)** |
| **`probe_cold_commit_to_pres`** (`winningCommit -> presentedTime`) | 0 | — | — | **19.39 ms** (1.16T) | **46.96 ms** (2.82T) | **47.76 ms** (2.87T) | 11.78 / 57.02 ms | — |

---

## 4. Full 4-Config On-Demand `nextDrawable()` + `CADisplayLink` A/B Matrix

Source: `raw-nextdrawable-matrix-{frames,inputs}.csv` (4,791 frames, 2,020 events, `Built-in Retina Display`, `T = 16.6670 ms`, `active=true, key=true, unobstructed=true`).

| Config | `direct_continuous` `cb->pres` P50/P95/P99 (`Δpres` P95, zeros) | `direct_idle_single` (n=15) P50/P95/P99 (zeros) | `direct_idle_burst` (n=10) P50/P95/P99 (zeros) | `direct_random_input` (n=260) P50/P95/P99 (zeros) | `direct_random_input_continuous` (n=220) P50/P95/P99 (frames) | `nextDrawable()` acq P50/P95/max (cont) |
|---|---|---|---|---|---|---|
| `direct_backing_d2` | 33.29 / 33.32 / 33.32 ms (2.00T, **ΔP95=33.33ms**, 1 zero) | 19.37 / 35.89 / 36.05 ms (0) | 39.37 / 40.66 / 40.77 ms (**10 zeros**) | 26.70 / 33.78 / 37.86 ms (0) | 45.54 / **62.04 / 65.35 ms** (349f, ~40fps) | 0.11 / 0.84 / 4.35 ms |
| **`direct_backing_d3`** | **33.31 / 33.32 / 33.32 ms (2.00T, ΔP95=16.67ms, 0 zeros)** | **19.40 / 21.00 / 23.65 ms (0)** | **23.90 / 24.29 / 24.35 ms (0 zeros)** | **26.90 / 35.26 / 43.02 ms (0)** | **40.96 / 49.07 / 49.80 ms (517f, 60fps)** | **0.04 / 0.05 / 0.10 ms** |
| `direct_sublayer_d2` | 33.30 / 33.32 / 33.32 ms (2.00T, **ΔP95=33.33ms**, 1 zero) | 19.17 / 35.88 / 35.99 ms (0) | 39.88 / 53.65 / 55.98 ms (**10 zeros**) | 26.73 / 34.71 / 40.56 ms (0) | 43.95 / **63.00 / 66.03 ms** (352f, ~40fps) | 0.08 / 0.83 / 4.78 ms |
| `direct_sublayer_d3` | 33.29 / 33.31 / 33.32 ms (2.00T, ΔP95=16.67ms, 0 zeros) | 19.44 / 26.21 / 33.84 ms (0) | 23.86 / 42.42 / 54.29 ms (1 zero) | 26.32 / 33.20 / 39.65 ms (0) | 42.01 / 49.18 / 49.77 ms (513f, 60fps) | 0.11 / 0.15 / 0.21 ms |

`nil` drawables across all 4,791 frames: **0**.

---

## 5. Historical Comparison: `CAMetalDisplayLink.Update.drawable` 8-Config Matrix vs `nextDrawable()`

Source: `raw-matrix-{frames,inputs}.csv` (10,248 frames, 3,760 events, `Built-in Retina Display`, `T = 16.6670 ms`).  
**Per-frame foreground audit disclosure (`analyze.py`)**: All 10,248 frames were `unoccluded=100%` and `unlocked=100%`. Five of eight configs (`backing_d2_l1`, `backing_d2_l2`, `backing_d3_l2`, `sublayer_d3_l1`, `sublayer_d3_l2`) were **100% `app_active=1, key_window=1`**. Three configs experienced mid-run backgrounding during concurrent workspace activity (`backing_d3_l1`: `168/1,272 active, 22/1,272 key`; `sublayer_d2_l1`: `669/1,283 active/key`; `sublayer_d2_l2`: `1,113/1,284 active/key`), which correlates directly with `backing_d3_l1` and `sublayer_d2_l1` shifting from `3T` to `4T` (`66.6 ms`) in WindowServer.

| Config (`CAMetalDisplayLink`) | Per-frame `active/key` | `continuous` steady `cb->pres` P50/P95/P99 (steady zeros) | `idle_single_keepalive` (n=10) P50/P95/P99 (avg drops) | `idle_single_pause_after` (n=10) P50/P95/P99 (avg drops) | `idle_burst` (n=10) P50/P95/P99 (avg drops) | `random_input_continuous` (n=220) P50/P95/P99 (zeros) | `random_input_ondemand` (n=220) P50/P95/P99 (zeros) |
|---|---|---|---|---|---|---|---|
| `backing_d2_l1` | **100% (1292/1292)** | 49.90 / 49.97 / 49.97 ms (3.00T, 0) | 102.82 / 106.22 / 108.36 ms (3.0) | 102.83 / 102.91 / 102.92 ms (2.0) | 108.57 / 108.74 / 108.74 ms (3.0) | 58.60 / 65.43 / 66.29 ms (0) | 58.93 / 66.12 / 66.41 ms (2) |
| `backing_d2_l2` | **100% (1291/1291)** | 49.93 / 49.97 / 49.98 ms (3.00T, 1) | 102.86 / 106.16 / 108.28 ms (3.0) | 102.72 / 102.91 / 102.92 ms (2.0) | 108.72 / 108.85 / 108.89 ms (2.8) | 59.21 / 65.75 / 66.28 ms (0) | 58.53 / 65.97 / 66.51 ms (2) |
| `backing_d3_l1` | 168/1272 act, 22/1272 key\* | 66.42 / 66.63 / 66.64 ms (4.00T, 3) | 69.46 / 102.79 / 102.85 ms (2.3) | 52.72 / 80.21 / 98.10 ms (1.1) | 108.68 / 118.07 / 123.81 ms (2.8) | 61.65 / 79.49 / 81.82 ms (9) | 58.85 / 66.74 / 79.30 ms (0) |
| `backing_d3_l2` | **100% (1298/1298)** | 49.92 / 66.62 / 66.64 ms (4.00T, 7) | 102.80 / 106.23 / 108.40 ms (3.0) | 102.85 / 119.50 / 119.51 ms (2.0) | 108.84 / 109.15 / 109.15 ms (3.0) | 58.99 / 66.26 / 73.62 ms (10) | 59.02 / 66.46 / 78.96 ms (2) |
| `sublayer_d2_l1` | 669/1283 act/key\* | 65.77 / 66.62 / 66.63 ms (4.00T, 6) | 52.88 / 102.68 / 102.72 ms (2.2) | 52.87 / 102.74 / 102.84 ms (1.4) | 116.83 / 127.02 / 127.13 ms (2.7) | 75.05 / 82.62 / 83.01 ms (0) | 59.77 / 81.15 / 83.02 ms (3) |
| `sublayer_d2_l2` | 1113/1284 act/key\* | 49.87 / 49.96 / 49.97 ms (3.00T, 0) | 80.37 / 102.84 / 102.85 ms (2.5) | 61.12 / 111.93 / 117.87 ms (1.4) | 80.83 / 118.81 / 124.37 ms (2.5) | 58.51 / 65.89 / 66.18 ms (2) | 58.38 / 65.02 / 66.24 ms (1) |
| `sublayer_d3_l1` | **100% (1268/1268)** | 49.82 / 49.95 / 49.96 ms (3.00T, 1) | 52.86 / 105.89 / 107.97 ms (2.3) | 52.66 / 58.98 / 62.97 ms (1.0) | 58.34 / 58.85 / 58.86 ms (2.0) | 57.54 / 65.79 / 66.43 ms (0) | 58.35 / 65.54 / 66.32 ms (0) |
| `sublayer_d3_l2` | **100% (1260/1260)** | 49.86 / 49.96 / 49.97 ms (3.00T, 1) | 52.87 / 102.93 / 102.94 ms (2.3) | 52.80 / 111.99 / 118.06 ms (1.2) | 108.85 / 109.24 / 109.28 ms (2.7) | 57.12 / 65.36 / 66.02 ms (2) | 58.56 / 66.13 / 66.36 ms (1) |

### Head-to-Head Gain: On-Demand `nextDrawable()` (`backing_d3`, 100% active/key) vs Best 100%-Active `CAMetalDisplayLink` (`backing_d2_l1`)
- **Steady-state `cb -> presented` P50**: **`33.30 ms (2.00T)` vs `49.90 ms (2.99T)`** (**`-1.00T` / `-16.6 ms`**).
- **Discrete random-phase input**: **P50 `26.44 ms (1.59T)` vs `58.93 ms (3.54T)`** (**`-1.95T` / `-32.5 ms`**); **P95 `35.35 ms (2.12T)` vs `66.12 ms (3.97T)`** (**`-1.85T` / `-30.8 ms`**).
- **Continuous random-phase input**: **P50 `42.33 ms (2.54T)` vs `58.60 ms (3.52T)`** (**`-0.98T` / `-16.3 ms`**); **P95 `52.91 ms (3.17T)`** (matrix quiet `49.07 ms / 2.94T`) vs **`65.43 ms (3.93T)`** (**`-0.75T` to `-0.98T`**).
- **Idle (≥ 500 ms) single submit**: **P50 `19.44 ms (1.17T)` / P95 `22.19 ms (1.33T)` vs `102.82 / 106.22 ms (6.17T / 6.37T)`** (**`-5.00T` / `-83.4 ms`, 5.3× faster!**), **0 drops vs 3.0 drops/event**!
- **Idle (≥ 500 ms) burst submit**: **P50 `24.28 ms (1.46T)` / P95 `24.34 ms (1.46T)` vs `108.57 / 108.74 ms (6.51T / 6.52T)`** (**`-5.06T` / `-84.4 ms`, 4.5× faster!**), **0/240 drops vs 3.0 drops/event**!
- **`preferredFrameLatency` 1.0 vs 2.0 on `CAMetalDisplayLink`**: On this host macOS 26.6 windowed mode, `CAMetalDisplayLink` consistently reported `targetPresentationTimestamp = callback + 3.00T` (`49.9 ms`) regardless of `preferredFrameLatency = 1.0` or `2.0` (consistent with Apple's documentation that windowed macOS may add latency beyond `preferredFrameLatency`).

---

## 6. Root-Cause Dissection: Why Round 1 Hit ~8T (116–133 ms) After Idle (and Why `CAMetalDisplayLink` Dropped 2–3 Frames)

From microsecond per-frame records in `raw-matrix-frames.csv`, the full causal chain of Round 1's `ux3_echo_after_idle` (`P50 = 116.29 ms / 6.98T`, `P95 = 132.78 ms / 7.97T`) is now completely separated into stages:

1. **Stage 1 — Wakeup (`unpause -> tick 0 callback`) is FAST**: Only `2.1–9.0 ms` (`0.13T–0.54T`), NOT 4T.
2. **Stage 2 — `CAMetalDisplayLink` unpause pipeline warm-up drops 2–3 leading drawables (`presentedTime == 0`)**:
   - On `CAMetalDisplayLink` after ≥ 500 ms idle, tick 0 (`V0 -> V1`) and tick 1 (`V1 -> V2`) ALWAYS returned `presentedTime == 0` at `V1` and `V2` respectively (`presented_cb ≈ targetTimestamp`, ~16.6 ms after callback).
   - Tick 2 (`V2 -> V3`) hit a razor-thin sub-millisecond WindowServer cutoff at `V2 + ~0.9 ms`:
     - Across all 80 `idle_burst` trials, when `f2.gpuEnd - V2` was early (median `0.75 ms`, 55/80 trials), WindowServer rejected `f2` immediately (`presented_cb ≈ V2 + 1.1 ms`, `presentedTime = 0`), forcing the first valid scanout to `f3` (`V3 -> V6 = +3T`), producing **`102.8–108.9 ms (6.17T–6.53T)`** total unpause-to-present!
     - When `f2.gpuEnd - V2` crossed the cutoff (median `1.19 ms`, 25/80 trials), WindowServer scanned `f2` out early at `V3` (`cb->pres = 16.5 ms = 1T`, `presented - targetPres = -33.3 ms`), producing **`52.5–58.8 ms (3.15T–3.53T)`**!
3. **Stage 3 — Why Round 1's kernel added ANOTHER +1T to +2T on top of `6.2T` -> reaching `7T–8T` (`116–133 ms`)**:
   - In Round 1 `TerminalRenderIntegrationUXLatencyBenchmarks.measureEcho`, `surfA.updatePresentation(presMutA)` woke the paused `CAMetalDisplayLink` BEFORE `driverA.enqueue(marker)` finished parsing on the parser queue. Tick 0 encoded stale pre-echo text and dropped (`presentedTime == 0`); the real marker arrived on tick 1 (`+1T`), ALSO dropped (`presentedTime == 0`); its async `addPresentedHandler(0)` fired at `V2` and posted a mailbox retry to the render thread, missing `V2` (or dropping `V2`) and submitting on `V3`/`V4`, which then waited `CAMetalDisplayLink`'s `3.00T` compositor pipeline (`V3 -> V6` or `V4 -> V7`) = **`6.98T–7.97T` (`116–133 ms`)**!
4. **Why `nextDrawable()` eliminates this entire 5T–6T penalty**:
   - Calling `CAMetalLayer.nextDrawable()` directly on demand after ≥ 500 ms idle bypasses `CAMetalDisplayLink`'s unpause pipeline warmup completely: **0/30 drops** in `direct_idle_single` (`P50 = 19.44 ms / 1.17T`, `P95 = 22.19 ms / 1.33T`; WindowServer composes and scans out on the very next vsync + 1T compositor stage).

---

## 7. Instruments `Metal System Trace` Verification

Source: `metal-system-trace-nextdrawable.trace`, `trace-toc.xml`, `trace-summary.txt`, `raw-trace-trace_direct_backing_d3-*.csv`.

- **Zero hangs**: `potential-hangs (>100ms) = 0` (main RunLoop completely responsive).
- **Render-thread isolation**: All `205` `CommandBufferSubmission` events ran on `thread=probe.bg.render.runloop` (`191–253 µs` steady submit duration).
- **GPU execution**: `409` Metal GPU intervals for `MetalLatencyProbe` (`204 Vertex`, `205 Fragment`), `P50 = 40.75 µs`, `P95 = 78.17 µs`, `max = 164.46 µs`.
- **Non-blocking `nextDrawable()`**: Only `2` sub-millisecond `ca-client-buffer-wait-interval` events (`291 ns` and `881.88 µs`) across all 205 submissions.
- **Compositor path & queue depth**:
  - `displayed-surfaces-interval`: `direct-to-display = No` (`787/787`), with explicit kernel reason `MetalLatencyProbe: display rejected` (`199` rows) confirming normal windowed macOS mode goes through WindowServer composition (NOT direct-to-display).
  - `display-surface-swap` (`Built-In Display`, `789` swaps): `render-buffer-depth` stays cleanly at **`0–1`** (no runaway queue buildup); swap `queue -> scanout` delay **`P50 = 11.59 ms`**, **`P95 = 26.72 ms`** (consistent with our observed `1.17T` idle / `1.59T` discrete / `2.00T` continuous `nextDrawable()` scanout latencies).

---

## 8. Evidence File Index

All files are located under `docs/refactor/phase-2-evidence/p2-04-r1-probe/`:
- Standalone app & scripts: `Sources/{main,ProbeConfig,ProbeEnvironment,ProbeRenderer,ProbeRunner,ProbeColdWindowRunner}.swift`, `Sources/Info.plist`, `build.sh`, `run.sh`, `capture-trace.sh`, `analyze.py`, `README.md`
- Optimal `nextDrawable()` ≥ 1,000-sample baseline: `raw-nextdrawable-optimal-1000-{frames,inputs}.csv`, `raw-nextdrawable-optimal-1000-environment.json`
- Cold-start new-window (`direct_cold_new_window`, `n = 1,000`) baseline: `raw-nextdrawable-cold-window-{frames,inputs,trials}.csv`, `raw-nextdrawable-cold-window-environment.json`, `../p2-04-r1b-probe-cold.txt`
- 4-config `nextDrawable()` + `CADisplayLink` matrix: `raw-nextdrawable-matrix-{frames,inputs}.csv`, `raw-nextdrawable-matrix-environment.json`
- Historical 8-config `CAMetalDisplayLink` matrix: `raw-matrix-{frames,inputs}.csv`, `raw-matrix-environment.json`
- Instruments trace & exports: `metal-system-trace-nextdrawable.trace`, `trace-toc.xml`, `trace-summary.txt`, `raw-trace-trace_direct_backing_d3-{frames,inputs}.csv`, `raw-trace-trace_direct_backing_d3-environment.json`
- Aggregated JSON & report: `analysis-summary.json`, `summary.md`

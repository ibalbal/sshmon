# Card B: `TERM-input-latency-fix` — Result Report

- **Base commit**: `ef6f1395`
- **Branch**: `swarm-term-latency-fix-d11443cf`
- **Card / Diagnosis**: Board `#180` / `#177` (`term-lag-diag`), coordinator directives `#186`, `#187`, `#192`, `#194`, `#195`
- **Wire / Go Contract Impact**: Zero (`mesh/**` untouched; all Go/IPC wire contracts preserved verbatim)

---

## 1. What Was Done (Structural Single-Owner Fixes)

### Pillar 1 — Single Authoritative Layout, Font & Cell Metrics Owner (Kills P0-1 & Layout Ping-Pong)
- Added single authoritative `MacTerminalLayoutCalculator` (`Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalLayoutCalculator.swift`) unifying font family resolution, font registry caching (invalidated via `kCTFontManagerRegisteredFontsChangedNotification` + `fontRegistryGeneration` + `fontRegistryDidChangeNotification`), `TerminalCellMetrics`, and `TerminalLayoutSnapshot` / `drawableSize` calculations.
- Delegated both `MacTerminalAppearanceProvider` (`App/macOS/Terminal/TerminalView/MacTerminalAppearanceProvider.swift`) and `MacTerminalSurfaceView+Layout` (`Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift`) to `MacTerminalLayoutCalculator` so `MesloLGS NF` 12/13/14pt and `Menlo` 13pt @1x/@2x produce byte-identical metrics and layouts.
- Enforced single layout owner when hosted (`surfaceHost.defersLayoutToHost = true`): `MacTerminalSurfaceView.layout()` skips divergent local recompute, avoids per-pass `TerminalFontCache()` allocation, does not bump `layoutRevision` twice or bounce `didChangeLayout` back to `SSHShellView`, and reports FindBar top inset cleanly via `reservedTopInsetPoints` / `didChangeReservedTopInset` while preserving live `subrowOffset`.
- Made `syncCurrentMetalLayerGeometry` a true no-op when `frame`/`contentsScale`/`drawableSize` are unchanged and avoided redundant `needsLayout = true` in `TerminalContainer.install(terminal:)` when already mounted with unchanged frame.

### Pillar 2 — Eliminate Main-Thread High-Frequency Invalidations & Idle CPU Burn
- Replaced `_ = observedCore.metrics` in `SSHTerminalSession.observeCore` (`App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift`) with low-frequency `_ = observedCore.parsedShellGeneration` (backed by `TerminalSessionCore.parsedShellGeneration`), stopping per-echoed-byte MainActor full state projection + viewport fit.
- Added equality guards on all `@Observable` mutations in `WorkbenchBrokerCoordinator.refreshNow()` (`App/macOS/Workbench/WorkbenchBrokerCoordinator.swift`) — including steady polls with open Audit sheet and persistent audit failures — and in `AppModel.refreshLocalTab(_:)` (`App/macOS/App/AppModel+WorkbenchSessions.swift`).
- Cached `L10n.resolvedLanguageCode` (`Packages/SSHMonKit/Sources/SSHMonShared/L10n.swift`) with automatic invalidation on `NSLocale.currentLocaleDidChangeNotification` and app language override changes, eliminating per-call `CFPrefsD` spam on MainActor.

### Pillar 3 — Fix Typing & Backspace Input Latency (Kills P0-2 & P1-1)
- Narrowed `pendingDestructiveErase` in `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift`: routine prompt-editing `EL 0` (`ESC[K`) and `ED 0` (`ESC[J` when rows below the cursor are already empty) no longer bump `eraseRevision` or stall erase coalescing, while genuine full-screen / multi-line clears (`ED 2`, non-empty multi-row `ED 0`/`ED 1`) retain full flicker protection.
- Unified consumer-local frame-diff echo classification across `TerminalStateGuard.swift`, `TerminalRenderFrameTypes.swift`, `TerminalRenderSource.swift`, and `TerminalFrameScheduler.swift`:
  - `TerminalStateGuard` tracks monotonic `parserContentRevision` (parser write transactions only).
  - `TerminalRenderFrame.update` computes `visibleChangedRows` directly across visible screen rows `0..<terminal.rows` against the consumer's previously committed frame (immune to split-packet DECSC/CUP/DECRC, multi-consumer ordering, trailing 0-row OSC transactions, bulk output + 1-char bursts, and `prior`-reused row shifts such as `ESC[1;1H ESC[L !`), and pairs it with `touchesCursorRow` on the exact same consumer baseline.
  - `TerminalFrameScheduler` prevents dark-cursor `resetSolid` blink-reset submissions from stealing the refresh-period submit slot from an imminent discrete keystroke echo.
- Gated `NSAccessibility.post(.valueChanged)` in `MacTerminalAccessibilityAdapter.swift` behind active assistive technology (`NSWorkspace.shared.isVoiceOverEnabled`) and deduplicated accessibility ownership (`SSHShellView+Accessibility.swift` delegates full AX queries to `MacTerminalAccessibilityAdapter` while disabling duplicate AX `textArea` on hosted `MacTerminalSurfaceView`).
- Skipped wasted `DispatchQueue.main.async { follow() }` bounces in `TerminalSessionInputs.swift` when already pinned at bottom (`scrollbackDistance == 0` and `!hasFractionalScrollOffset()`).

### Pillar 4 — Instant New-Terminal Readiness Without Changing Go Wire Contracts (Kills P0-3 & P0-4)
- Cached and reused a single shared `AirTTYLocalPTYClient` (and its `AirTTYControlNegotiator`) on `AppModel.sharedLocalPTYClient` (`App/macOS/App/AppModel.swift`, `App/macOS/App/AppModel+WorkbenchSessions.swift`, `Packages/SSHMonKit/Sources/SSHMonSSHMac/MeshIPC/MeshIPCClient+LocalPTY.swift`), eliminating redundant `/v1/conn/hello` handshakes on every new local tab.
- Flushed discrete lifecycle transitions (`.attached`, `.controlChanged`, `.reconnecting`, `.reconnected`, `.daemonRestarting`, `.ended`) immediately (`flushImmediately()`) in `TerminalSessionEventHandler.swift` and `TerminalSessionEventHandler+Size.swift` instead of waiting for `framePublishInterval` (16ms × 2), while keeping high-frequency output/title/input notices coalesced.
- Unified `TerminalSessionInputGate` control-state parity (`InputCursor.controlStateKey`) across `controlAdmission` and `initialCreatorControlAdmission` so `.replayEnded` racing ahead of `parserQueue` never causes a transient false `.unavailable` rejection when attach/role/replayLeg/permission already match.
- Hardened one-shot creator claim (`TerminalSessionControl.swift`, `TerminalSessionCore.swift`, `AirTTYLocalPTYSessionController.swift`, `AirTTYLocalPTYSessionController+Lifecycle.swift`): strict non-empty `expectedPTYSessionID` matching, single-flight coalescing (`inFlightInitialClaim`), immediate settlement when transport returns `false` without Gate version change or when `connectionService == nil`, and suppression of the 36pt `.observer` banner during creator auto-claim (`isAwaitingInitialControlClaim`) in `WorkbenchLocalTerminalPane.swift` / `WorkbenchLocalTerminalOverlays.swift` / `LocalPTYSession.swift` so terminal height and PTY row count stay constant (with immediate reveal on denial or coalesced reconnect, strictly preserving read-only `canWrite` admission per `#186`).
- Started `pane.start()` immediately in `SSHTerminalSession.activate(in:focus:)` when presented and visible without the redundant `DispatchQueue.main.async` hop or synchronous `layoutSubtreeIfNeeded()`.

---

## 2. Deleted / Replaced Duplicate Symbols
- Removed duplicate `MacTerminalAppearanceProvider.resolveCTFont` and divergent cell-metrics / `drawableSize` formulas in `MacTerminalAppearanceProvider.swift` and `MacTerminalSurfaceView+Layout.swift` (replaced by single owner `MacTerminalLayoutCalculator`).
- Removed duplicate `kCTFontManagerRegisteredFontsChangedNotification` observer in `SSHTerminalAppearance.swift` (replaced by `MacTerminalLayoutCalculator.fontRegistryGeneration` + `fontRegistryDidChangeNotification`).
- Removed duplicate FindBar local layout recompute and `didChangeLayout` bounce path in hosted `MacTerminalSurfaceView+Layout.swift` (replaced by `reservedTopInsetPoints` + `didChangeReservedTopInset`).
- Removed duplicate AX `textArea` element on hosted `MacTerminalSurfaceView` and hand-rolled AX range frame calculation in `SSHShellView+Accessibility.swift` (delegated cleanly to `MacTerminalAccessibilityAdapter`).
- Removed high-frequency `_ = observedCore.metrics` observation in `SSHTerminalSession.observeCore` (replaced by low-frequency `observedCore.parsedShellGeneration`).
- Removed per-transaction mutable `changedRowCount` tracking from `TerminalStateGuard.Owner` (replaced by monotonic `parserContentRevision` + per-consumer `TerminalRenderFrame` visible-row diff).
- Removed pre-attach startup input buffering and fixed retries per coordinator directive `#186` (single `canWrite` admission contract preserved).

---

## 3. Verification Summary

| Check / Suite | Command | Result |
| --- | --- | --- |
| SwiftTerm full suite | `swift test --package-path Packages/SwiftTerm` | **345/345 PASS** (7 pre-existing skipped, 0 failures) |
| SwiftTerm latency regressions (post-R6 fix) | `swift test --package-path Packages/SwiftTerm --filter TerminalInputLatencyRegressionTests` | **6/6 PASS** (0.215s, incl. `ESC[1;1H ESC[L !` row-reuse shift) |
| SSHMonKit terminal/localPTY/shared suites | `AIRTTY_DATA_ROOT=/tmp/airtty-test-data swift test --package-path Packages/SSHMonKit --filter "Terminal\|LocalPTY\|SharedTests\|AirTTYData\|AirTTYTerminalAttachment"` | **631/631 PASS** (40 Shared + 8 SSHMac + 583 Core, 1 pre-existing skipped, 0 failures) |
| Real `netd` local PTY stability (3x back-to-back) | `AIRTTY_DATA_ROOT=/tmp/airtty-test-data swift test --package-path Packages/SSHMonKit --filter AirTTYLocalPTYLaunchClientTests` (×3) | **18/18 PASS** (6/6 × 3, 0 failures) |
| SSHMonKit latency regressions (post-R6 fix) | `AIRTTY_DATA_ROOT=/tmp/airtty-test-data swift test --package-path Packages/SSHMonKit --filter TerminalInputLatencyRegressionTests` | **8/8 PASS** (0.071s) |
| macOS App suites | `TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-app-test xcodebuild test -project SSHMon.xcodeproj -scheme SSHMon -destination "platform=macOS" -only-testing:...` | Full 36 affected suites **245/245 PASS**; final incremental verification (`MacTerminalLatencyAndReadinessRegressionTests` + `TerminalArchitectureUpgradeTests`) **11/11 PASS** (1.88s) |
| Apple standards & 500-line ceiling | `bash scripts/check-apple-standards.sh` | **PASS** (all modified Swift source files <= 500 lines) |
| Unwired hooks gate | `./scripts/check-unwired-hooks.sh` | **PASS** (151 scanned, 139 wired, 12 allowlisted) |
| Whitespace / patch cleanliness | `git diff --check ef6f1395..HEAD` | **PASS** (0 issues) |

---

## 4. Codex 6.3 Read-Only Adversarial Review
- **Report**: `docs/refactor/dispatch/TERM-input-latency-fix-review-codex.last.md` (Round 7, `gpt-6.3-astra`, `high` reasoning, read-only)
- **Final Verdict**: **`P0: 0 | P1: 0 | P2: 2`** (all in-diff P0/P1 findings eliminated; accepted for delivery per `#187` / `#194` / `#195`).

---

## 5. Non-Blocking / Out-of-Scope Items for Coordinator BACKLOG Triage
*(Per strict card ownership rules, `docs/refactor/BACKLOG.md` was NOT edited directly.)*
1. **Pre-existing `ef6f1395` baseline (`#195`)**: `SSHTerminalSession` queued startup command/directory can survive a `.policyDenied` refusal and execute on a later explicit `start(target:)` call (and pre-existing live typing before first output vs queued startup command ordering noted in `#186`).
2. **Codex R7 P2 #1 (internal contract edge)**: `TerminalSessionControl.invalidateControlRequest()` cancels `inFlightInitialClaim` and clears its slot immediately; if a future caller re-entered `claimInitialControlOnce` on the same Core while an already-transmitted transport call had not yet returned, a second wire claim could be sent.
3. **Codex R7 P2 #2 (test hardening)**: Strengthen `testCreatorClaimSingleShotAcrossConcurrentEpochAdvanceAndClearsAwaitingWhenConnectionServiceMissing` with an explicit synchronization barrier proving the second task enters the reuse branch before releasing `releaseClaim`, and assert identical returned results.

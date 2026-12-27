# HARD-P1-1 Delivery Result

- **Card**: `HARD-P1-1` — Remote OSC 52 clipboard default changed from `.allow` to `.confirmToast` (atomic single-key schema-versioned migration + non-destructive future-schema protection; unconditional OSC 52 `?` read rejection; immutable request-ID confirmation binding on macOS) + centralized `TerminalQueryResponsePolicy` gating automatic terminal escape-sequence replies, `DECRQM` allowlisting, host cell pixel metric isolation across inline image insertion & relayout, and `XTSMGRAPHICS` CSI `S` dispatch
- **Base Commit**: `ef6f139543c0c635b2ec4d12069f466b6d923cc1` (`ef6f1395`)
- **Authoritative Specs & Scope Rulings**:
  - `docs/refactor/design/isolation-privacy-audit-20261225.md` (缺口 6, §5 P1-1)
  - `docs/refactor/cards/ACC-00-interface.md` (§6.1 `HARD-P1-1`)
  - Coordinator Wave-2 assignment brief (swarm board `#79`): authorizes exclusive ownership across `Packages/SwiftTerm/**`, `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`, `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`, `App/macOS/Terminal/**` (excluding `AppModel+TerminalFeatures.swift`), `App/macOS/Workbench/LocalPTYSession*.swift`, `App/iOS/Terminal/**`, `App/iOS/Stores/TerminalStore+Appearance.swift`, `App/iOS/MobileTerminalSessionController*.swift`, `App/Tests/SSHMonAppTests/Terminal*.swift`, `App/iOS/Testing/MobileTerminalSessionControllerTests*.swift`, and `docs/refactor/cards/HARD-P1-1.result.md` (zero overlap with parallel Wave-2 workers `HARD-P0-5` and `ACC-00-G`).
  - Coordinator R2 scope ruling (swarm board `#98`): authorizes updating `App/Tests/SSHMonAppTests/MacLocalHostBindingTests.swift` and `App/Tests/SSHMonAppTests/MacLocalHostBindingTests+Routing.swift` to migrate callers and delete the unsafe ID-less `confirmPendingOSC52Clipboard()` overload with zero dual paths.
  - Coordinator R3 finish-line ruling (swarm board `#106`): closes generic `allows(.modeStatus)` on `.remoteSafe`, removes coupled mouse-protocol modes (`1000/1002/1003/1006`) from `remoteSafeAllowedDECModes`, routes image relayout & resize protocol geometry through `protocolCellMetrics`, removes duplicate `guard collect.isEmpty` in `cmdScrollUp`, and excludes compatibility code for the unshipped R1 draft key `airtty.terminal.osc52PolicySchemaVersion` per `AGENTS.md` Discipline #3.
  - `AGENTS.md` (Iron Laws #1–#4, Disciplines #1–#8, <= 500-line Swift ceiling on `App/` & `SSHMonKit`, zero new `try?`, zero unwired hooks)

---

## 1. Complete Audit of Automatic Terminal Query Sequences & Side Channels in SwiftTerm

Every `sendResponse` and `tdel.send` site in `Packages/SwiftTerm/Sources/SwiftTerm/` was audited. Only two non-query `tdel.send` sites remain — both strictly host UI input events:
- `Terminal.swift` (`setTerminalFocus` — host focus in/out notification)
- `Terminal.swift` (`sendEvent` — host mouse press/move/release event)

`ENQ (0x05)`, `OSC 17/19/104/110/111`, and `XTSMGRAPHICS` (`CSI ? Pi ; Pa ; Pv S`) emit 0 response bytes and never scroll or alter screen text/cursor state. `SixelDcsHandler.swift` emits 0 response bytes (it attaches inline image stripes and advances lines using canonical fixed metrics under `.remoteSafe`). Every automatic escape-sequence response in `Terminal.swift` and `KittyGraphics.swift` routes through `Terminal.sendQueryResponse(_:_:)` / `Terminal.sendModeStatusResponse(namespace:mode:status:)` / `Terminal.allowsQueryResponse(_:)` governed by the single centralized `TerminalQueryResponsePolicy`:

| Escape Sequence / Handler | File & Handler | `TerminalQueryKind` / Policy Gate | `.remoteSafe` (Remote Default) | `.remoteSafe(allowKittyKeyboardQuery: true)` | `.localFull` (Local PTY) |
| --- | --- | --- | --- | --- | --- |
| `CSI 5 n` (DSR), `CSI 6 n` (CPR), `CSI ? 6 n` (DECXCPR) | `Terminal.swift` `cmdDeviceStatus` | `.deviceStatus` | Allow (`CSI 0 n`, `CSI r;c R`, `CSI ? r;c;1 R`) | Allow | Allow |
| `CSI c` / `CSI 0 c` (DA1 primary attributes) | `Terminal.swift` `cmdSendDeviceAttributes` | `.primaryDeviceAttributes` | Allow minimal non-fingerprinting VT220+ANSI (`CSI ? 62 ; 22 c`, `usesMinimalPrimaryDA == true`) | Allow minimal | Allow full vector |
| `CSI ? Pm $ p` / `CSI Pm $ p` (DECRQM mode status) | `Terminal.swift` `cmdDecRqm` | `allowsModeStatusQuery(namespace:mode:)` (generic `allows(.modeStatus)` returns `false` on `.remoteSafe`) | Allow strictly non-coupled session-controlled modes (`DEC`: `1, 7, 25, 47, 1004, 2004`; `ANSI`: `4, 20`). Suppress geometry (`?3`), mouse-protocol modes (`?1000/?1002/?1003/?1006`), extensions (`?1016`, `?2026`, `?2027`, `?80`, `?1005`, `?1015`), empty `$p`, and unknown-mode enumeration (0 bytes) | Same allowlist | Allow all |
| `CSI ? u` (Kitty keyboard enhancement query) | `Terminal.swift` `handleKittyKeyboardProtocol` | `.kittyKeyboard` | Suppress (0 bytes) | Allow | Allow |
| `CSI ? 4 m` (XTQMODKEYS `modifyOtherKeys` query) | `Terminal.swift` `cmdCsiM` | `.modifyOtherKeys` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `CSI > c` / `CSI > 0 c` (DA2 secondary attributes) | `Terminal.swift` `cmdSendDeviceAttributes` | `.secondaryDeviceAttributes` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `CSI = c` / `CSI = 0 c` (DA3 tertiary attributes) | `Terminal.swift` `cmdSendDeviceAttributes` | `.secondaryDeviceAttributes` | Silent (0 bytes) | Silent (0 bytes) | Silent (0 bytes) |
| `CSI > q` / `CSI > 0 q` (XTVERSION emulator identity) | `Terminal.swift` `cmdSetCursorStyle` | `.terminalVersion` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `OSC 4 ; idx ; ?`, `OSC 10/11/12 ; ?` (host theme/palette colors) | `Terminal.swift` `oscChangeOrQueryColorIndex`, `reportColor` | `.colorPalette` | Suppress (0 bytes; inline color sets in compound OSCs still apply) | Suppress (0 bytes) | Allow |
| `XTWINOPS` `CSI 11/13/14/14;2/15/16/18/19/20/21 t` (window/pixel/cell/title) | `Terminal.swift` `cmdWindowOptions` | `.windowMetrics` | Suppress (0 bytes; guarded before `tdel.windowCommand`) | Suppress (0 bytes) | Allow (`14/15/16/18/19/20/21`; `11/13` unhandled -> 0 bytes) |
| `DCS $ q <Pt> ST` (DECRQSS request status string) | `Terminal.swift` `DECRQSS.unhook` | `.statusString` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `CSI ... * y` (DECRQCRA rectangular area checksum) | `Terminal.swift` `cmdDECRQCRA` | `.rectangularChecksum` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `CSI ? 15/25/26/55/56/62/63/75/85 n` (DEC private DSRs) | `Terminal.swift` `cmdDeviceStatus` | `.extendedDeviceStatus` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| `APC G ...` (`a=q` probe & OK/ERR replies) | `KittyGraphics.swift` `sendKittyOk`, `sendKittyError` | `.kittyGraphics` | Suppress (0 bytes) | Suppress (0 bytes) | Allow |
| Kitty / Sixel / iTerm2 inline image placement, relayout (`setCellMetrics` / `applyConfiguration`), deletion (`a=d,d=X`) + `CSI 6 n` CPR side channel | `KittyGraphics.swift`, `TerminalGuardImageRelayout.swift`, `TerminalGuardResize.swift` | `isolatesHostCellMetrics` (`protocolCellMetrics` / `protocolCellSizeInPixels`) | Uses canonical fixed `TerminalCellMetrics.default` (16×32 px) for all protocol-observable placement grid sizing, relayout, `placementsByKey`, scroll, and cursor movement (identical CPR across all host pixel metrics) | Canonical fixed metrics | Host `cellMetrics` |
| `XTSMGRAPHICS` (`CSI ? Pi ; Pa ; Pv S`) | `EscapeSequenceParser.swift`, `Terminal.swift` `csiS` / `cmdScrollUp` | CSI `S` dispatch (`csiS` owns `collect.isEmpty` guard) | Ignored (0 bytes, zero scroll/buffer mutation); plain `CSI Ps S` (SU) scrolls normally | Ignored | Ignored |
| `ENQ (0x05)`, `OSC 17/19/104/110/111` | `Terminal.swift` | No-reply handlers | 0 bytes, zero text/cursor mutation | 0 bytes | 0 bytes |
| `OSC 52 ; <target> ; ?` (including whitespace-padded `" ? "`) | `Terminal.swift` `oscClipboard` | Unconditional block | Rejected (0 bytes, 0 clipboard events) | Rejected | Rejected (always blocked) |

---

## 2. What Was Done

### A. Centralized `TerminalQueryResponsePolicy` & Side-Channel Isolation in SwiftTerm
- **Added** `Packages/SwiftTerm/Sources/SwiftTerm/TerminalQueryResponsePolicy.swift` (214L):
  - Exhaustive `TerminalQueryKind` (`CaseIterable`, **13** cases: `deviceStatus`, `primaryDeviceAttributes`, `modeStatus`, `kittyKeyboard`, `modifyOtherKeys`, `secondaryDeviceAttributes`, `terminalVersion`, `colorPalette`, `windowMetrics`, `statusString`, `rectangularChecksum`, `extendedDeviceStatus`, `kittyGraphics`), `TerminalModeNamespace` (`.ansi`, `.decPrivate`), and `TerminalQueryResponsePolicy` (`.remoteSafe`, `.remoteSafe(allowKittyKeyboardQuery:)`, `.localFull`) with `allows(_:)`, `allowsModeStatusQuery(namespace:mode:)`, `usesMinimalPrimaryDA`, `isolatesHostCellMetrics`, and single-source-of-truth `protocolCellMetrics(hostMetrics:)`.
  - Under `.remoteSafe`, generic `allows(.modeStatus)` returns `false` so DECRQM replies MUST specify `(namespace, mode)` via `allowsModeStatusQuery(namespace:mode:)`. `remoteSafeAllowedDECModes` is `[1, 7, 25, 47, 1004, 2004]` and `remoteSafeAllowedANSIModes` is `[4, 20]`, excluding mouse-protocol modes (`1000/1002/1003/1006`) so shared `mouseProtocol` state cannot indirectly probe `1005/1015/1016`.
  - Single gate methods on `Terminal` (`queryResponsePolicy`, `allowsQueryResponse(_:)`, `allowsModeStatusQuery(namespace:mode:)`, `sendQueryResponse(_:_:)`, `sendModeStatusResponse(namespace:mode:status:)`, `protocolCellMetrics(hostMetrics:)` delegating to `queryResponsePolicy.protocolCellMetrics(hostMetrics:)`, `protocolCellSizeInPixels()`) and read-only accessor `TerminalStateGuard.queryResponsePolicy`.
- **Updated** `Packages/SwiftTerm/Sources/SwiftTerm/TerminalOptions.swift` (104L): added `queryResponsePolicy: TerminalQueryResponsePolicy` defaulting to `.remoteSafe` (fail-closed).
- **Updated** `Packages/SwiftTerm/Sources/SwiftTerm/EscapeSequenceParser.swift` (892L, pre-existing upstream file, net 0L) & `Terminal.swift` (7546L, pre-existing upstream file, net +27L from baseline `ef6f1395` 7519L):
  - Routed every automatic query handler through `sendQueryResponse` / `sendModeStatusResponse` / `allowsQueryResponse`.
  - Dispatched CSI `S` (`0x53`) through `csiS(_:_:)` (sole owner of `guard collect.isEmpty`, calling `cmdScrollUp(_ pars: [Int])` without duplicate checks) so `XTSMGRAPHICS` (`CSI ? 1;1;0 S`) neither emits replies nor scrolls the buffer.
  - Hardened `oscClipboard` to unconditionally reject whitespace-padded `" ? "` read queries.
- **Updated** `Packages/SwiftTerm/Sources/SwiftTerm/KittyGraphics.swift` (2007L, pre-existing upstream file, net 0L), `Concurrency/TerminalGuardImageRelayout.swift` (475L), & `Concurrency/TerminalGuardResize.swift` (483L):
  - Routed Kitty placement/offset clamping, Sixel/iTerm2/Kitty image insertion, AND `setCellMetrics` / `applyConfiguration` relayout protocol placement geometry (`box.cols`, `box.rows`, `placementsByKey`) strictly through `protocolCellSizeInPixels()` / `protocolCellMetrics(hostMetrics:)`. Under `.remoteSafe`, host cell pixel size never mutates protocol-observable image layout, `a=d,d=X` deletion boundaries, or `CSI 6 n` CPR replies, while `.localFull` preserves full host pixel sizing and relayout.

### B. Atomic Versioned OSC 52 Default, Non-Destructive Future-Schema Protection, & Provenance Wiring in SSHMonCore
- **Updated** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift` (234L):
  - Changed `defaultOSC52Policy` from `.allow` to `.confirmToast` and persisted schema version + policy together in a **single atomic JSON record** under `airtty.terminal.osc52PolicyRecord` (`{"policy":...,"schemaVersion":2}`), eliminating any split-key interrupted-write window.
  - Fresh defaults (neither atomic record nor legacy key present) return `.confirmToast` without writing any keys to `defaults`.
  - Unversioned legacy `airtty.terminal.osc52Policy` (the only shipped pre-HARD-P1-1 key on `main`) is read-only migration input: `"allow"` migrates atomically to v2 `.confirmToast` and `"block"` migrates atomically to v2 `.block` BEFORE removing the legacy key; per `#106` item 3 (`AGENTS.md` Discipline #3), no compatibility code is kept for the unshipped R1 draft key `airtty.terminal.osc52PolicySchemaVersion`.
  - Unknown future schema versions (`> 2`) in `airtty.terminal.osc52PolicyRecord` fail closed in memory (`.block` -> `.block`; `"allow"` / unknown -> `.confirmToast`) and set `osc52RecordProtectedFutureSchema = true`, so subsequent in-process user mutations update live sessions and `version` WITHOUT downgrading or overwriting the future-schema bytes on disk.
  - Corrupt/truncated records or non-integer / `CFBoolean` `schemaVersion` values fail closed safely without preserving legacy `"allow"`.
- **Updated** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalEngineConfiguration.swift` (156L): added `TerminalSessionProvenance` (`.local` -> `.localFull`, `.remote` -> `.remoteSafe`) and optional `queryResponsePolicy: TerminalQueryResponsePolicy? = nil` forwarded in `makeGuardUpdate(...)`.
- **Updated** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift` (488L): added `provenance: TerminalSessionProvenance = .remote` (fail-closed default) and optional `queryResponsePolicy: TerminalQueryResponsePolicy? = nil` on both initializers, exposing `provenance` and `queryResponsePolicy`.
- **Updated** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift` (477L): changed `initialOSC52Policy` default from `.allow` to `.confirmToast`.
- **Updated** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/AirTTYLocalPTYSessionController.swift` (494L): wired `provenance: .local` into `TerminalSessionCore`.

### C. macOS & iOS Session Wiring & Request-ID-Bound OSC 52 Confirmation (TOCTOU Fix)
- **Updated** `App/macOS/Terminal/Host/MacTerminalOverlayState.swift` (32L), `App/macOS/Terminal/Host/MacTerminalHostBinding+Chrome.swift` (119L), `App/macOS/Terminal/Views/MacTerminalHostChrome.swift` (97L), and `App/macOS/Terminal/Session/SSHTerminalSession+SemanticLinksAndHooks.swift` (277L):
  - Added immutable `id: UUID` (`Identifiable`) to `PendingOSC52ClipboardRequest`, required `id: UUID` on `confirmPendingOSC52Clipboard(id:alwaysAllow:)` and `dismissPendingOSC52Clipboard(id:)` (deleting the unsafe ID-less overloads completely), and bound `MacTerminalOSC52PromptSlot` (`.id(requestID)` + Copy / Always Allow / Dismiss actions) to the rendered `requestID`.
- **Updated** `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift` (450L): wired `provenance: target.local ? .local : .remote` (and `.remote` in `showPreview`).
- **Updated** `App/macOS/Terminal/Session/SSHTerminalSession+InputAndPaste.swift` (135L), `SSHTerminalSession+StateForwarding.swift` (231L), `App/macOS/Workbench/LocalPTYSession+Appearance.swift` (77L): binary toggle / setter maps `true -> .confirmToast`, `false -> .block` (never silently `.allow`).
- **Updated** `App/macOS/Terminal/TerminalView/SSHShellView.swift` (496L) & `SSHShellView+Paste.swift` (372L): default `appearanceInput.osc52Policy = .confirmToast`; `allowOSC52ClipboardEnabled` setter maps `true -> .confirmToast`, `false -> .block`; `osc52Policy` setter commits through `applyAppearanceInput(next)`; `handleOSC52ClipboardCopy(_ request: TerminalClipboardRequest)` honors `request.requiresConfirmation` via an exhaustive `switch`.
- **Updated** `App/iOS/MobileTerminalSessionController.swift` (473L): wired `provenance: .remote` into `TerminalSessionCore`.

### D. Deterministic Unit & Integration Tests
- **Added** `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalQueryResponsePolicyTests.swift` (438L, **12** tests):
  - Default fail-closed `.remoteSafe` & exhaustive 13-case `TerminalQueryKind.allCases` matrix verifying `remote.allows(.modeStatus) == false` and exact allowlists.
  - Zero-byte suppression across all **63** matrix cases (fingerprinting, info-leak, geometry/mouse/extension/unknown/empty DECRQM, ENQ, OSC 17/19/104/110/111, XTSMGRAPHICS, OSC 52 read).
  - Differential `DECRQM` tests across 80-col vs 132-col grids + indirect mouse-protocol probe regression (`CSI ? 1006 h` -> `CSI ? 1016 h`/`1005 h`/`1015 h` -> `CSI ? 1006 $ p` emits 0 bytes under `.remoteSafe`).
  - No-reply & `XTSMGRAPHICS` (`CSI ? 1;1;0 S`) buffer-invariance test proving 0 bytes and unchanged screen lines/cursor while plain `CSI 1 S` still scrolls up.
  - Differential host cell-pixel-metric isolation tests across `8×16@1x`, `8×16@2x`, and `12×24@2x`:
    - Initial placement CPR invariance for Kitty top, Kitty bottom-scroll, Sixel, and iTerm2 PNG.
    - Post-placement relayout + `a=d,d=X,x=6` + `a=p,i=1` + `CSI 6 n` CPR invariance across `setCellMetrics`, metrics-only `applyConfiguration`, AND resize+metrics `applyConfiguration` (while `.localFull` relayouts to 8 cols and deletes `i=1`).
  - Explicit Kitty keyboard opt-in isolation, `.localFull` standard replies with unconditional OSC 52 `?` rejection, compound set+query OSC behavior, runtime `applyConfiguration` update & `nil`-preservation, and checkpoint restore policy non-weakening.
- **Added** `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionQueryAndOSC52PolicyTests.swift` (301L, 5 tests): end-to-end `TerminalSessionCore` + `TerminalSessionParserDriver` query suppression on remote sessions (including indirect `?1006h ?1016h ?1006$p`) vs full replies on local sessions and `AirTTYLocalPTYSessionController`, appearance-update policy preservation, runtime policy updates, and default `.confirmToast` / `.block` / explicit `.allow` OSC 52 lifecycle.
- **Updated** `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAppearanceStoreTests.swift` (229L, 6 tests) & `TerminalEngineConfigurationTests.swift` (478L): atomic single-key migration, `.block` preservation, simulated interrupted-write/crash states, corrupt JSON, future-schema non-destructive disk preservation across init and user mutations + reloads, and `.local` provenance for host-pixel-metric image relayout test.
- **Updated existing tests**:
  - SwiftTerm: `TerminalCheckpointTests.swift`, `TerminalEngineConfigurationTests.swift` (494L), `TerminalRenderImagesM2Tests.swift` (501L, pre-existing baseline line count unchanged), `TerminalRenderIntegrationVisualAndM2Tests.swift`, `TerminalRenderStateAndFrameTests.swift`, `TerminalRenderStateReworkTests.swift`, `TerminalSemanticAndModeTests.swift`, `TerminalSessionGuardExtensionTests.swift`, `TerminalSliceTests.swift`.
  - macOS App: `TerminalAICLIProtocolTests.swift` (311L), `TerminalAppearanceStoreMigrationTests.swift` (476L), `TerminalAppearanceStoreMigrationTests+IsolationAndLimits.swift` (500L), `TerminalArchitectureUpgradeTests.swift` (382L, including A->B TOCTOU stale confirm / stale always-allow / stale dismiss / replay tests), `TerminalCopyAndWorkspaceTests.swift` (274L), `MacLocalHostBindingTests.swift` (309L, `#98`), `MacLocalHostBindingTests+Routing.swift` (418L, `#98`).
  - iOS App: `App/iOS/Testing/MobileTerminalSessionControllerTests+PasteAndClipboard.swift` (405L).

---

## 3. What Was Deleted

- Deleted implicit-`.allow` OSC 52 defaults in `TerminalAppearanceStore`, `TerminalSessionParserDriver`, `SSHShellView`, and boolean OSC 52 toggle setters (replaced with `.confirmToast`).
- Deleted split-key `airtty.terminal.osc52PolicySchemaVersion` storage in `TerminalAppearanceStore` (replaced with single atomic `airtty.terminal.osc52PolicyRecord`).
- Deleted unsafe ID-less `confirmPendingOSC52Clipboard(alwaysAllow:)` and `dismissPendingOSC52Clipboard()` methods on `MacTerminalHostBinding` and `SSHTerminalSession` (replaced with strict `id: UUID` binding).
- Deleted generic `.modeStatus` allow-all path under `.remoteSafe` and coupled mouse-protocol modes (`1000/1002/1003/1006`) from `remoteSafeAllowedDECModes`.
- Deleted redundant `guard collect.isEmpty` and unused `collect` parameter in `Terminal.cmdScrollUp` (sole caller `csiS` owns the guard).
- Deleted unreachable duplicate `else if collect == [UInt8(ascii: ">")]` dead DA2 branch in `Terminal.cmdSendDeviceAttributes`.
- Deleted direct unguarded `sendResponse(...)` calls from all **13** automatic query handlers (`Terminal.swift` 11 + `KittyGraphics.swift` 2).

---

## 4. Verification Commands & Results (R4 Final)

1. **Standards, Unwired Hooks, Data Isolation, & Zero New `try?`**:
   - Command: `bash scripts/check-apple-standards.sh && bash scripts/check-unwired-hooks.sh && bash scripts/check-data-isolation.sh` (also executed inside `test-all.sh`)
   - Result: **PASS (exit 0)** — 0 `App/` or `SSHMonKit` Swift files > 500 lines (`App/` max 500, `SSHMonKit` max 500), 151 optional hooks scanned / 139 wired / 12 allowlisted / 0 unwired, data isolation PASS.
   - Diff `try?` check: **0 new `try?`** across the entire `ef6f1395..HEAD` diff or new files (upstream `Terminal.swift:6947` carries a pre-existing unrelated `try?` untouched by this card).
2. **Official Standards & SwiftTerm Gate (`test-all.sh`) on R4**:
   - Command: `bash scripts/test-all.sh --only standards,swift-swiftterm`
   - Summary: `.build/test-all/20261227-150137-34177/summary.txt` (`verdict PARTIAL, exit 0`, `源码一致性: 一致`, non-stale)
   - Step results:
     - `apple-standards`, `data-isolation`, `unwired-hooks`, `go-file-size`: **PASS (0)**
     - `swift-swiftterm`: **PASS (0)** — **344 passed, 0 failed, 7 skipped** (all 7 skipped are opt-in release benchmarks; `TerminalQueryResponsePolicyTests` **12/12 passed**)
3. **Official SSHMonKit & Required-Tests Gate (`test-all.sh`) on R3 (zero `SSHMonKit` changes in R4)**:
   - Command: `bash scripts/test-all.sh --only standards,swift-swiftterm,swift-sshmonkit`
   - Summary: `.build/test-all/20261227-144908-72822/summary.txt` (`源码一致性: 一致`, non-stale)
   - Step results:
     - `required-tests`: **PASS (0)** — `SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd` PASS
     - `swift-sshmonkit`: **1284 passed, 1 failed, 2 skipped** (1 Askpass env skip, 1 opt-in benchmark):
       - All `Terminal*` tests passed 100% (`TerminalAppearanceStoreTests` 6/6, `TerminalSessionQueryAndOSC52PolicyTests` 5/5, `TerminalEngineConfigurationTests`, `TerminalAuthoritativeSizeTests`, etc.).
       - Sole failure is out-of-scope `SSHMonCoreTests.ConnectionGoldenRoundTripTests/testAllGoldenContractFilesAreRegisteredAndRoundTrip` caused solely by 27 pre-populated untracked Wave-1 `mesh/conn/testdata/contract/acc/*.json` files inherited in this share worktree (registered by parallel card `ACC-00-G`, outside `HARD-P1-1` ownership).
4. **macOS App Targeted Terminal & Host-Binding Test Suites (`xcodebuild test`)**:
   - Executed on R2 `77c3a897` (zero `App/**` production or test changes in R3–R4):
   - Command: `xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination platform=macOS ... -only-testing:SSHMonAppTests/TerminalAppearanceStoreMigrationTests -only-testing:SSHMonAppTests/TerminalArchitectureUpgradeTests -only-testing:SSHMonAppTests/TerminalCopyAndWorkspaceTests -only-testing:SSHMonAppTests/TerminalAICLIProtocolTests -only-testing:SSHMonAppTests/TerminalSplitPolishTests -only-testing:SSHMonAppTests/MacLocalHostBindingTests -only-testing:SSHMonAppTests/MacTerminalParityCoverageTests test`
   - Result: **`** TEST SUCCEEDED **` (exit 0)** — **42 passed, 0 failed** in 4.53s.

---

## 5. Gate Scope & Merge-Gate Notes

- Per Wave-2 worktree isolation, full dual-track (`--track direct` + `--track mas`) `./scripts/test-all.sh` (including `ios-build`, `ios-tests`, full `macos-app`, and clean `ConnectionGoldenRoundTripTests` once `ACC-00-G` lands alongside `mesh/conn/testdata/contract/acc/*.json`) executes at the Wave-2 merge gate on the clean merged tree.

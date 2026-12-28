# LOCAL-restore-auto-control (`Option A`) — Delivery Result

- **Branch**: `swarm-local-restore-control-a-faf2a202` (based on `0f8f3bb7`)
- **Scope**: `Packages/SSHMonKit/**`, `App/macOS/**`, `App/Tests/SSHMonAppTests/**`
- **`mesh/**` untouched**: Verified (`git diff --name-only 0f8f3bb7..HEAD -- mesh/` is empty).

## 1. What Changed (Single-Owner Structural Design)

### SSHMonKit (`Packages/SSHMonKit/Sources/SSHMonCore/**`)
- **Control state & wire-boundary arbitration (`Connection/`)**:
  - `AirTTYTerminalEvent.swift`: Added non-wire `controllerID: UInt64?` (excluded from `Codable`, `Equatable`, `Hashable`) and `hasActiveController: Bool` (`role == .controller || !(controllerDeviceName?.isEmpty ?? true) || (controllerID ?? 0) != 0`).
  - `AirTTYPTYFrameSplitter.swift`: Added single-owner `installControlState(_:isInitial:)` unifying `init(session:)`, `applyReplayBoundary(_:)`, `applyPresenceUpdate(_:)`, and `applyControlDenied(_:)`; atomically updates `(controllerDeviceName, controllerID)` on `control_denied` and maintains irreversible connection-layer `otherControllerObservedSeq` / `hasObservedOtherController`.
  - `AirTTYTerminalAttachment+Input.swift`, `AirTTYPTYActivity.swift`, `TerminalPTYTransport.swift`: Added `requireUncontrolled: Bool` to `claimControl` and `AirTTYControlClaim`; enforces `!hasObservedOtherController` at the connection-layer wire-send boundary right after `onBeforeWireWrite` and before `wire.write(bytes)`, while preserving manual unconditional `requestControl()` and `.creator` semantics (and ensuring manual claims supersede parked conditional claims).
- **Terminal session core & gate (`Terminal/`)**:
  - `TerminalSessionEventHandler+Size.swift`: Flushes immediately on `hasActiveController` changes.
  - `TerminalSessionInputGate.swift`: Tracks `accessScope`, `hasActiveController`, irreversible `otherControllerObservedSeq`, and irreversible `hasReceivedInitialControlState`; exposes atomic `deliveredArbitrationSnapshot` and `hasObservedDeliveredControlState`.
  - `TerminalSessionCore.swift` & `TerminalSessionControl.swift`: Replaced `waitingForControl` + `waitingForControlDeniedSeq` with single-owner `TerminalPendingControlWait(admission, requireUncontrolled, startDeniedSeq, startOtherControllerSeq)`; covers pending grant publication until `applyParserSnapshot` publishes `.controller` (or clears immediately on demotion/precondition loss/disconnect); coalesces `TerminalControlRequest` by `(admission, requireUncontrolled)` so manual unconditional `requestControl()` cancels and supersedes any parked conditional claim.
  - `AirTTYLocalPTYSessionController.swift` & `AirTTYLocalPTYSessionController+Lifecycle.swift`:
    - Public `InitialControlClaimPolicy` restricted to `.never` / `.ifUncontrolled` (`.creator` strictly internal inside `InitialControlClaimMode`).
    - Replaced fragmented flags with single-owner `LogicalPTYInitialClaimState(ptySessionID, boundCoreID, phase: .deferred | .armed | .consumed)` bound to the installed `TerminalSessionCore` (`boundCoreID`) so late callbacks from a prior ended Core cannot consume a new `restart()` launch.
    - Before wire submission under `.ifUncontrolled`, runs non-retaining `confirmAuthoritativeUncontrolledLocalOwnerPTY` via `ptySessions.list(peerNodeID: nil)` verifying `!live.exited && live.opener.kind != .share && !live.attachments.contains(where: \.isController)` (fail-closed on error/missing/share/unnamed controller).
    - `retryAttach()` inherits `initialClaim` directly (never re-derives `.creator` from `lastRequest?.requiresManagedCreate`); once any control state is observed (`hasObservedDeliveredControlState`), eligibility is permanently `.consumed` across retries and same-PTY reattaches.
- **Test support (`Testing/`)**:
  - `FakePTYHandle.swift`: Added `claimControlCount` and `hasObservedOtherController` enforcement matching `AirTTYPTYActivity`.
  - `FakePTYSessionService.swift`: Derived initial `attachments` and `opener.kind` truthfully from `handle.initialControl` and `handle.accessScope`.

### macOS App (`App/macOS/**`)
- `App/macOS/Workbench/LocalPTYSession.swift`: Wired `initialControlClaim: InitialControlClaimPolicy` into `attachExisting` & `attachIfDeferred`; suppressed transient `"正在旁观 · 只读"` in `statusText` while `isAwaitingInitialControlClaim` is true.
- `App/macOS/Terminal/Session/MacTerminalColdRestoreCoordinator.swift` & `App/macOS/App/AppModel+TerminalColdRestore.swift`: `LeafPlan.initialControlClaim` defaults fail-closed to `.never`; grants `.ifUncontrolled` uniformly to foreground and background local non-`.share` live owner sessions (`listSucceeded && live != nil && !live.exited && live.opener.kind != .share`).
- `App/macOS/App/AppModel+SessionManagement.swift`: Unified `localInitialControlClaimPolicy(for:action:)` granting `.ifUncontrolled` iff `action == .attach && hostInfo != nil && hostInfo.opener.kind != .share`, wired across all three local `openDirectorySession` branches (`attachIfDeferred`, disconnected reattach, unopened restore).
- `App/macOS/App/AppModel+SessionDirectory.swift` & `App/macOS/Workbench/WorkbenchSidebarView+Locations.swift`: Added `directoryDisplayRole(_:)` suppressing transient `.observer` / `"本机旁观"` while `isAwaitingInitialControlClaim` is true.

## 2. Deleted / Replaced Symbols
- Removed `AirTTYLocalPTYSessionController.pendingInitialControlClaim: Bool` (replaced by `initialClaim: LogicalPTYInitialClaimState`).
- Removed `AirTTYLocalPTYSessionController.hasAttemptedInitialControlClaim: Bool` and `claimControlOnce: Bool` parameters on `attachToHostedPTY` / `attachViaConnectionService`.
- Removed `TerminalSessionCore.waitingForControlDeniedSeq: UInt64` (unified into `TerminalPendingControlWait`).
- Removed `retryAttach()` re-derivation of `.creator` from `lastRequest?.requiresManagedCreate`.

## 3. Verification Summary

1. **SSHMonKit targeted suites (`53/53 PASS, 0 failures`, 1.663s)**:
   ```sh
   AIRTTY_DATA_ROOT=/tmp/airtty-kit-lra \
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit \
     --filter "LocalPTYInitialControlClaimTests|AirTTYLocalPTYLaunchTypesTests|ConnectionPTYFrameSplittingTests|TerminalInputLatencyRegressionTests|AirTTYTerminalAttachmentControlTests|TerminalAuthoritativeSizeAdmissionTests"
   ```
   - `AirTTYLocalPTYLaunchTypesTests`: 12/12 PASS
   - `AirTTYTerminalAttachmentControlTests`: 7/7 PASS
   - `ConnectionPTYFrameSplittingTests`: 10/10 PASS
   - `LocalPTYInitialControlClaimTests` (incl. `+R3Concurrency`): 10/10 PASS
   - `TerminalAuthoritativeSizeAdmissionTests`: 6/6 PASS
   - `TerminalInputLatencyRegressionTests`: 8/8 PASS

2. **macOS App targeted suites (`83/83 PASS, 0 failures`, 48.532s)**:
   ```sh
   TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-app-lra \
   TEST_RUNNER_CFFIXED_USER_HOME=/tmp/airtty-app-lra \
   TEST_RUNNER_TMPDIR=/tmp/airtty-app-lra \
   SSHMON_SKIP_PREACTION_SYNC=1 \
   xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination 'platform=macOS' \
     -derivedDataPath /tmp/dd-local-restore-a -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
     AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
     SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 CLANG_MODULE_CACHE_PATH=/tmp/xcode-mod-lra \
     -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests \
     -only-testing:SSHMonAppTests/MacTerminalLatencyAndReadinessRegressionTests \
     -only-testing:SSHMonAppTests/MacParityTests \
     -only-testing:SSHMonAppTests/MacP205CDFix1RegressionTests \
     -only-testing:SSHMonAppTests/WorkbenchBrokerAndLocalPTYTests test
   ```
   - `MacColdRestoreAndLifecycleTests` (incl. `MacSessionDirectoryTests`, `MacSessionDirectoryReviewTests`, `WorkbenchSessionListTests`, `MacLocalRestoreAutoControlTests`): 63/63 PASS
   - `MacP205CDFix1RegressionTests`: 7/7 PASS
   - `MacParityTests`: 2/2 PASS
   - `MacTerminalLatencyAndReadinessRegressionTests`: 6/6 PASS
   - `WorkbenchBrokerAndLocalPTYTests`: 5/5 PASS

3. **Standards, hooks, & diff hygiene**:
   - `bash scripts/check-apple-standards.sh`: **PASS** (all production Swift files `<= 500` lines; new test files 469, 415, 494 lines `<= 500`).
   - `./scripts/check-unwired-hooks.sh`: **PASS** (151 scanned, 139 wired, 12 allowlisted across 814 files).
   - `git diff --check 0f8f3bb7`: **PASS** (0 issues).
   - `git diff --name-only 0f8f3bb7 -- mesh/`: **empty**.

## 4. Codex 6.3 Read-Only Adversarial Review
- **Artifact**: `docs/refactor/dispatch/LOCAL-restore-auto-control-review-codex.last.md`
- **Model**: `gpt-6.3-astra` (`model_reasoning_effort=high`, `-s read-only`)
- **Final Verdict (Round 5)**: **`VERDICT: APPROVE` (`P0: 0 | P1: 0 | P2: 3`)**
- **Non-blocking P2 notes** (recorded per agile `P0: 0 | P1: 0` stop policy):
  - `P2-01` / `P2-02`: Optional tighter test-synchronization assertions in `LocalPTYInitialControlClaimTests+R3Concurrency.swift` (publish-boundary barrier in Sections 6–7, explicit `pendingControl` overlap barrier & frame payload decode in Section 8).
  - `P2-03`: Avoid clearing `lastControlClaimError` when an authoritative list check fails concurrently after an independent manual `requestControl()` failure.

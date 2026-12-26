VERDICT: REQUEST_CHANGES  
P0: 0 | P1: 7 | P2: 7

## P0

None.

## P1

### 1. An unconfirmed claim pollutes the reconnect size

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Input.swift:128–135`

`claimControl` assigns `self.size` immediately after the claim frame is written. A successful socket write does not establish that the host accepted the claim.

**Counterexample:** An observer attached at `80×24` requests control at `120×40`. The frame is written, but the connection drops before the host processes it. The next attachment opens at `120×40` despite no confirmed promotion.

The new test at `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:467–478` explicitly asserts this incorrect behavior without delivering a promotion.

**Structural fix:** Remove the size assignment from `claimControl`. Keep the successful, current `resize` path as the sole reconnect-size mutation. Test both disconnect-before-promotion and confirmed-promotion reconnect through Core.

### 2. Overflow reset can retain stale authoritative dimensions

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift:159–179`

Size invalidation occurs only when `baseOffset > offset` or `recoveryBytes > 0`.

**Counterexample:** Establish size `94×37` at offset 100, receive `overflow_reset(baseOffset: 100, recoveryBytes: 0)`, then receive real data without a new `outputSize`. The splitter accepts it using the old size because `currentOutputSize` remains populated.

This violates the frozen reset invariant and the newly updated `WIRE.md`.

**Structural fix:** Unconditionally invalidate `currentOutputSize` on every accepted overflow reset. Perform boundary retirement independently of whether the reset advances the real cursor or carries synthetic bytes.

### 3. A rejected resize can enter an unbounded retry loop

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift:162–183, 288–298`

After `transport.resize` returns `false`, the writer recreates its pending request whenever the revision remains unsubmitted and Core still considers the attachment writable.

**Counterexample:** Connection advances its replay leg while Core consumption is paused. The old resize repeatedly fails Activity admission. Core's unchanged snapshot immediately admits the same request again, producing a tight asynchronous retry loop until Core catches up. A transport that persistently returns `false` can prevent `drain()` from completing.

**Structural fix:** Consume the failed attempt once. Rearm only when a newer layout revision, changed admission identity, or explicit controller synchronization supplies a new reason to send. Preserve the unsubmitted revision without continuously rescheduling it.

### 4. Gesture ownership can continue remote reporting after demotion

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:31–76, 127–142, 295–331`

Mouse authorization is evaluated when the scroll destination is selected. Subsequent events use the cached `.remoteMouse` destination without checking the current permission. Active mouse-button drag and release paths have the same problem.

**Counterexample:** Begin a vertical wheel gesture as a writable TUI controller. Become a read-only observer during momentum. Subsequent wheel events still call `driver.send(.mouse(...))` and bypass local panning.

Core may reject the write, but the observer still loses the required local interaction.

**Structural fix:** Make current mouse-reporting authorization an invariant at the remote dispatch boundary. On revocation, invalidate remote gesture ownership and active remote buttons, then route remaining wheel motion locally.

### 5. Horizontal gesture classification can forward unintended remote wheel input

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:31–44, 58–67`

Horizontal ownership requires both `canPanHorizontally` and an extra `abs(deltaX) > 0.1` threshold. A zero-delta trackpad begin also locks ownership to remote mouse before the gesture has established direction.

**Counterexample:** A writable mouse-reporting TUI receives a zero-delta `.began`, followed by `.changed` with `deltaX = -80`, `deltaY = -4`. The cached destination remains remote and the vertical component can generate remote wheel input.

The same misrouting occurs for horizontal-dominant gestures when the grid has no horizontal overflow.

**Structural fix:** Resolve directional ownership on the first meaningful movement. Apply the coordinator's horizontal-dominance rule independently of available pan distance. Clamp the resulting local movement separately.

### 6. Panning loses deltas between rendered frames

**Location:**  
- `App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:96–116`
- `App/macOS/Terminal/TerminalView/SSHShellView.swift:149–157`
- `Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalSurfaceView+Layout.swift:18–43`

Each incremental pan starts from the latest **presented** snapshot, while the requested offset is written into `presentationState.transform.panOffset`.

**Counterexample:** Starting at zero, two horizontal deltas of `-20 pt` arrive before another frame is presented. Both compute a target of `20 pt`. The second update is discarded as unchanged. The requested movement should total `40 pt`.

At a vertical boundary, this also makes the residual scrollback calculation incorrect.

**Structural fix:** Let the surface own incremental pan accumulation against its latest requested offset. Clamp against current geometry and return the actual consumed delta to the shell. Use the presented snapshot for presented-frame hit testing.

### 7. SGR-Pixel coordinates include viewport padding

**Location:** `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:334–351`

`viewToGrid` returns coordinates in the unscaled layout coordinate system, including the content origin. The mouse encoder multiplies those coordinates directly by backing scale.

**Counterexample:** With a `12 pt` leading inset at `2×`, a click at the first grid pixel reports approximately pixel X `24` instead of `0`. The cell hit correctly resolves column zero, so cell and SGR-Pixel coordinates disagree.

The fallback also uses untransformed local capacity when snapshot hit testing fails.

**Structural fix:** Derive cell and pixel coordinates from one authoritative snapshot conversion. Subtract the grid origin, account for the row transform, and clamp to the authoritative grid before encoding.

## P2

### 1. Initial arbitration epoch is minted but never delivered

**Location:**  
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift:76–78`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift:146`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift:329–343`

The splitter stamps initial control with epoch `1`, but the actual handshake exposes `session.control`. Attachment forwards that unstamped value.

Core currently reconstructs epoch `1` through its synthetic-fixture fallback. Production therefore depends on the fallback that the specification reserves for test doubles.

**Structural fix:** Export the splitter-minted initial control through the handshake and assert the epoch on the first real socket-delivered `.controlChanged`.

### 2. Remote appearance configuration dirties checkpoints

**Location:** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionConfiguration.swift:211–225`

The remote configuration path calls `checkpointController.markDirty` whenever `commit.anythingChanged` is true. That includes palette, cursor-style and cell-metric changes.

**Counterexample:** Switching the shared observer's theme with unchanged capacity preserves the grid and sends no resize, but still dirties the checkpoint.

**Structural fix:** Separate presentation invalidation from checkpoint-relevant mutations. Add a checkpoint dirty-state or save-count assertion to the theme-only test.

### 3. Gesture completion can leave interactive rendering active

**Location:**  
- `App/macOS/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:80–101`
- `App/macOS/Terminal/TerminalView/SSHShellView+Viewport.swift:110–116`

Pan updates publish `.interactiveGesture(!ended)` only when movement occurs. A zero-delta terminal event or an event already clamped at the pan boundary skips the update. Discrete wheel events also have no explicit gesture-ending phase.

**Counterexample:** Pan once on an alternate screen, then receive `.ended` with zero movement. The rendering scheduler can retain interactive state indefinitely.

**Structural fix:** Settle interaction lifecycle independently of consumed movement, including cancellation, momentum completion and discrete events.

### 4. SSH dimension projection retains duplicate mutable state

**Location:**  
- `App/macOS/Terminal/Session/SSHTerminalSessionTypes.swift:127–130`
- `App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:26–33, 112–127`
- `App/macOS/Terminal/Session/SSHTerminalSession+NotificationsAndViewport.swift:149–168`
- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:396–399`

The SSH session stores both local and displayed dimensions while also exposing `core.state.gridSize`. Several callbacks independently reconcile those values.

**Counterexample:** A host size notification updates the displayed dimensions before the coalesced Core snapshot is published. A viewport callback can subsequently copy the previous Core dimensions back into the display cache.

**Structural fix:** Derive displayed columns and rows from the authoritative Core grid while attached, with local capacity as the detached fallback. Remove the independent displayed-size reconciliation paths.

### 5. Test doubles violate lock discipline and weaken admission identity

**Location:**  
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYHandle.swift:224–232, 354–362`
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift:121–129`

`FakePTYHandle` invokes `claim.matches` and `token.isCurrent()` while holding its own lock. Both can invoke external closures. `FakeTerminalPTYTransport` additionally treats epoch zero as a wildcard.

**Counterexample:** A currentness closure re-enters a lock-protected fake property, causing a nonrecursive lock deadlock. Separately, an unstamped control request can pass a fake admission check that production would reject.

**Structural fix:** Capture internal identity under lock, evaluate external currentness outside it, and validate the captured identity during the final internal update. Require actual epoch equality in the fake.

### 6. Acceptance tests do not establish several claimed behaviors

**Location:**  
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:172–199, 226, 281, 367, 467–478`
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift:10–60, 165–233`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift:103–177`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:205`

The new coverage has material gaps:

- Configuration interleavings rely on independent MainActor task scheduling.
- Wire barrier timeouts are swallowed with `try?`.
- The reconnect test treats wire submission as confirmed promotion.
- The column-159 test checks links and hit testing, but does not exercise selection or IME at that column.
- Cross-scale tests construct DEC and Kitty fixtures without asserting their rendered pixels. The Metal test checks buffer dimensions and nonemptiness, which also pass for an entirely blank render.
- The empty-scissor test does not verify zero draws or unchanged clear pixels.
- Mac tests use discrete synthetic events and omit momentum, mid-gesture demotion and consecutive pre-presentation deltas.
- The banner test exercises string helpers without verifying the takeover action.

**Structural fix:** Use deterministic admission and parser barriers that fail explicitly on timeout. Exercise the production promotion path, assert pixel locations and clipping against captured output, and test complete gesture sequences and wired takeover behavior.

### 7. The new authoritative-size test file exceeds the hard file limit

**Location:** `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift:501–645`

The new file is **645 lines**, exceeding the 500-line limit. Other touched files also exceed the limit, including `TerminalEngineConfigurationTests.swift:536`, `TerminalSessionTestHelpers.swift:527`, and `ConnectionPTYReplayBoundaryTests.swift:526`.

**Structural fix:** Split the new tests by protocol splitting, admission/reconnect and Core configuration behavior. Extract shared fixtures where necessary. Obtain coordinator approval for additional files outside the frozen whitelist.

## Scope and verification

- Confirmed `HEAD` is `4b40f023`, with parents `7a330ee3` and `b79f3165`.
- **Zero TERM-size-A protected files were modified.**
- Inspected the uncommitted diff and all seven requested new files.
- The strict size decoding, capability registration, twentieth golden, replay-leg invalidation, multi-boundary splitting, hosted DECCOLM guard, 32-byte shader ABI and GPU scissor implementation appear consistent with the reviewed contract.
- The worktree also contains changes outside the frozen B whitelist, including `TerminalSessionPlugin.swift`, `LocalPTYSession.swift` and additional test files. The requested Mac behavior explains some of these changes, but the expanded ownership should be recorded explicitly.

**Verification limitation:** This was a strictly read-only static review. I did not run builds, tests, Metal captures or acceptance gates, and made no file changes.
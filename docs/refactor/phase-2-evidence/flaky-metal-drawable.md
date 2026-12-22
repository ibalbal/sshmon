# FLAKY-metal-drawable · Metal 帧节奏单所有者修正与门禁报告

## 方案说明（对照 `AGY-CODE-RULES.md` §0）
- **卡的方案**：在 `MetalTerminalRenderer` 内用单锁统一管理在途帧数与待重绘并删除 `frameSemaphore` 及超时等待路径；正常滚动测试删去 `drawableID`/`ObjectIdentifier` 与逐帧 GPU 栅栏（若环境可稳定拿到 `presentedTime > 0` 则加实际上屏断言）；新增背压恢复测试（如通过测试入口延后完成回调释放）验证三槽满载释放后无需新输入自动呈现最新视口。
- **本实现方案**：
  1. 生产侧在 `MetalTerminalRenderer` 中引入私有 `FramePacingState` + 私有 `stateLock`，由 `tryAcquireFrameSlot()` 与 `releaseFrameSlot()` 在同一临界区完成三槽申请、槽满置 `pendingRedraw`、释放槽位并消费 `pendingRedraw` 后异步调用既有 `requestVSyncFrame()`；彻底删除 `frameSemaphore`、`lastPresentedDrawableSize`、`isDrawableResize`/`waitTimeout`、`markPendingRedraw()`、`consumePendingRedraw()`；保留只读加锁计算属性 `pendingRedraw` 以兼容并消除白名单外 `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench+Workloads.swift` 的无锁读竞态；在 `draw(in:)` 入口与 `drawNowOnActiveVSync` 保持一致先 `driver.pause()` 防止 AppKit 与 DisplayLink 双重绘帧。
  2. 测试侧不向生产代码注入任何测试专用分支/钩子，改用 `renderer.commandQueue` 上的真实 `MTLSharedEvent`（`encodeWaitForEvent`）确定性占满三槽，并通过主线程 `CFRunLoopObserver(.beforeWaiting, order: .max)` 确认阻塞绘制已执行并清掉 `CALayer` 脏标记后再释放事件，证明后续恢复帧完全由槽位释放回调触发；同时经 `xctest` 实测确认 headless 窗口 `occlusionState.visible == false` 且全部 `drawable.presentedTime == 0.0`（WindowServer 未上屏合成），故按卡面与 §0 不加 `presentedTime > 0` 断言。
- **为什么更好**：生产代码零测试分支、`stateLock`/`framePacing` 由 Swift `private` 强制单一所有权、同步修复 `App/Tests` 读 `renderer.pendingRedraw` 的 TSan 竞态；背压恢复测试走真实 Metal GPU 队列且单次仅耗时 `~51 ms`（远低于 GPU watchdog）。
- **代价**：`MetalTerminalRenderer.swift` 增至 729 行（原 697 行，+32 行；受白名单限制未拆新文件）；`testMetalBackpressureRecoversLatestViewportWithoutNewInput` 对旧实现中「顺序释放（在 `markPendingRedraw()` 返回后再释放三槽）」场景本就会通过，详见下方 RED/GREEN 说明。

## 改动文件清单（均在白名单内）
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift`
  - 新增 `private struct FramePacingState`（`maxInFlightFrames = 3`、`inFlightFrames`、`pendingRedraw`、`surfaceNeedsRecovery`）、`private let stateLock = NSLock()`、`private var framePacing = FramePacingState()`、线程安全只读计算属性 `var pendingRedraw: Bool` 与 `var needsSurfaceRecovery: Bool`。
  - 新增 `private func tryAcquireFrameSlot() -> Bool`、`private func releaseFrameSlot()`、`func setSurfaceNeedsRecovery(_:)`。
  - `renderFrame(into:in:)` 改为 `guard tryAcquireFrameSlot() else { return }`，两条早退路径及 `commandBuffer.addCompletedHandler` 统一调用 `releaseFrameSlot()`；`draw(in:)` 在非重入绘制前暂停 `MetalDisplayLinkDriver`。
  - 删除 `frameSemaphore`、`lastPresentedDrawableSize`、`isDrawableResize`、`waitTimeout` 及原无锁存储属性 `pendingRedraw`、`surfaceNeedsRecovery`。
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer+Encoding.swift`
  - 删除分离的 `markPendingRedraw()`、`consumePendingRedraw()`，以及迁至 `MetalTerminalRenderer.swift` 与锁同域的 `setSurfaceNeedsRecovery(_:)`。
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift`
  - 重写 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`：删去 `drawableID`、一切 `ObjectIdentifier` 身份断言与逐帧 GPU 栅栏；通过真实 `smoothScroll -> requestVSyncFrame -> MTKView.draw()` 路径驱动 4 次有效 tick，逐次断言恰好一次提交、视口精确推进 `6.0 pt`、`metalDirtyRange` 消费、`!driver.hasPendingFrame`、`!renderer.needsSurfaceRecovery`。
  - 新增 `testMetalBackpressureRecoversLatestViewportWithoutNewInput`：用 `MTLSharedEvent` 确定性占满三槽，在三槽占满期间连续两次 `smoothScroll` 并等待真实绘制尝试完成且清除 `CALayer` 脏标记（断言仍为 3 帧、`metalDirtyRange != nil`、`renderer.pendingRedraw == true`、`!driver.hasPendingFrame`），随后不产生任何新输入释放事件，断言 `redrawRequestCountForTesting` 增长且自动提交最新视口（`-30.0 pt`）、消费 `metalDirtyRange` 并清除 `pendingRedraw` 与 `needsSurfaceRecovery`。
- `docs/refactor/phase-2-evidence/flaky-metal-drawable.md`（本报告）

## 删除符号与零命中验证
- **删除的生产符号**：
  - `frameSemaphore`（`MetalTerminalRenderer.swift`）
  - `lastPresentedDrawableSize`、`isDrawableResize`、`waitTimeout`（`MetalTerminalRenderer.swift`）
  - `markPendingRedraw()`、`consumePendingRedraw()`（`MetalTerminalRenderer+Encoding.swift`）
- **删除的测试符号**（`testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll` 内）：
  - `PresentedFrame.drawableID`、`drawable.drawableID` 断言、逐帧 `fence` + `DispatchSemaphore` GPU 栅栏（及上一版已删的 `ObjectIdentifier(drawable)`）
- **验证命令**（沙箱内 `rg` 返回 `operation not permitted`，实跑 `/usr/bin/grep`，等价 `rg` 见注释）：
  ```sh
  /usr/bin/grep -rnE --include="*.swift" --exclude-dir=".build" \
    "frameSemaphore|markPendingRedraw|consumePendingRedraw|lastPresentedDrawableSize|isDrawableResize|waitTimeout" \
    Packages/SwiftTerm/Sources Packages/SwiftTerm/Tests App Packages/SSHMonKit
  # 等价 rg 命令:
  # rg -n 'frameSemaphore|markPendingRedraw|consumePendingRedraw|lastPresentedDrawableSize|isDrawableResize|waitTimeout' \
  #   Packages/SwiftTerm/Sources Packages/SwiftTerm/Tests App Packages/SSHMonKit
  ```
  - **结果**：退出码 `1`（全仓 0 命中）。
- **测试文件身份断言与信号量核查**：
  ```sh
  /usr/bin/grep -nE "drawableID|ObjectIdentifier|DispatchSemaphore" \
    Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift
  # 等价 rg 命令:
  # rg -n 'drawableID|ObjectIdentifier|DispatchSemaphore' \
  #   Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift
  ```
  - **结果**：`testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll` 与 `testMetalBackpressureRecoversLatestViewportWithoutNewInput` 内 **0 命中**；全文件仅剩未改动用例的两处既有引用：
    - 第 581/587/623 行：`testDisplaySchedulerPresentsMetalOnSameVSyncTickWithoutSecondDisplayLinkHop`（既有单 VSync 调度器用例，未在本卡改动范围）
    - 第 674/683 行：`testMetalResetCursorBlinkSkipsRedrawWhenAlreadyVisibleAndReusesTimer`（`Timer` 实例复用校验，非 drawable）

## RED / GREEN 验证记录

> 环境说明：本机 Xcode 27 独立分发 MetalToolchain（`xcodebuild -showComponent MetalToolchain` -> `/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf`），沙箱内 SwiftPM 无法访问 Clang ModuleCache 与 Metal GPU，以下全部 `swift test` 均在真实 Apple M2 Max GPU 环境下执行并校验 `0 skipped`。

### RED 与环境实测（修改生产代码之前）
1. **旧实现基线平滑滚动失败（来自未修改生产代码前的 6 进程 CPU 压测）**：
   - 原 4 次紧循环 tick + 三槽 `frameSemaphore` 在 40 次 6 进程 CPU 压测下失败 `7/40`（4 次 `ObjectIdentifier` 地址复用 + 3 次第 4 帧命中 `frameSemaphore.wait(timeout: .now()) == .timedOut` 报 `XCTAssertEqual failed: ("3") is not equal to ("4")`）。
2. **`xctest` 环境 `addPresentedHandler` / `presentedTime` 实测（未修改生产代码）**：
   - 在 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll` 中对 4 帧全部挂接 `drawable.addPresentedHandler` 并打印：
     ```text
     PROBE occlusionVisible=false presentedTimes=[0.0, 0.0, 0.0, 0.0]
     ```
   - 结论：`xctest` headless 窗口 `window.occlusionState.contains(.visible)` 恒为 `false`，WindowServer 未实际合成上屏，`MTLDrawable.presentedTime` 恒为 `0.0`，无法可靠获得 `presentedTime > 0`；按卡面与 §0 不加该断言。
3. **旧实现下背压恢复的诚实 RED 分析**：
   - 在未修改的旧 `MetalTerminalRenderer.swift` 上运行 `testMetalBackpressureRecoversLatestViewportWithoutNewInput` 时：
     - **顺序释放（第 4 帧 `renderFrame` 返回 `markPendingRedraw()` 之后再释放三槽）**：旧实现已通过（`0.136 s`），因为旧实现原本就有 `markPendingRedraw()` / `consumePendingRedraw()`，且释放严格发生在 `markPendingRedraw()` 之后，未进入漏唤醒窗口。
     - **漏唤醒缺陷窗口本身（`MetalTerminalRenderer.swift:377–378` 与 `:428–436`）**：缺陷仅在「主线程 `frameSemaphore.wait(.now())` 返回 `.timedOut` 之后、`markPendingRedraw()` 拿到 `stateLock` 之前（约 5 ns 无锁缝隙）」，全部 3 个在途 GPU 完成回调恰好依次执行完 `semaphore.signal()` 与 `consumePendingRedraw() -> false` 时触发。在不修改旧生产代码注入人工断点（该做法既违反 §2「为测试开的生产分支」，也在统一单锁后不再存在对应缝隙）的前提下，外部黑盒测试无法确定性停在该 5 ns 指令缝隙内。
     - 本次修复通过将 `inFlightFrames` 与 `pendingRedraw` 合并到同一 `private let stateLock` 临界区（`tryAcquireFrameSlot` / `releaseFrameSlot`），从结构上彻底消除该竞态窗口；新测试在最终实现上严格验证了三槽满载拦截、脏区保留、`CALayer` 脏标记排空、槽位释放自动触发 `requestVSyncFrame()` 并呈现最新 `-30.0 pt` 视口。

### GREEN（最终未再改动的代码实测）
执行命令：
```sh
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
  swift test --package-path Packages/SwiftTerm --filter TerminalRenderingAndMetalTests
```
以及同批次 20 次空闲、20 次 6 进程 CPU 压测与 `--sanitize=thread`：
1. **整类测试（全量 15 个用例）**：
   - `Build complete! (2.02秒)`，零 Swift 编译告警。
   - `Executed 15 tests, with 0 failures (0 unexpected) in 0.345 (0.349) seconds`（0 skipped）
     - `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`: `passed (0.054 seconds)`
     - `testMetalBackpressureRecoversLatestViewportWithoutNewInput`: `passed (0.051 seconds)`
2. **两用例连续 20 次空闲**：
   - `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll idle: 20/20 PASS (0 skipped)`
   - `testMetalBackpressureRecoversLatestViewportWithoutNewInput idle: 20/20 PASS (0 skipped)`
3. **两用例 6 进程 `python3` CPU 压测各连续 20 次**：
   - `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll CPU-stress (6 procs): 20/20 PASS (0 skipped)`
   - `testMetalBackpressureRecoversLatestViewportWithoutNewInput CPU-stress (6 procs): 20/20 PASS (0 skipped)`
4. **ThreadSanitizer（`--sanitize=thread`）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
     swift test --package-path Packages/SwiftTerm \
     --scratch-path /Users/y/data/ios/sshmon/.build/spm-swiftterm-tsan \
     --sanitize=thread --filter TerminalRenderingAndMetalTests
   ```
   - `Executed 15 tests, with 0 failures (0 unexpected) in 0.924 (0.929) seconds`（0 TSan warning / 0 skipped；两目标用例均为 `0.087 seconds`）。
5. **未接线钩子门禁**：
   ```sh
   bash scripts/check-unwired-hooks.sh
   ```
   - `PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).`

## 自查：逐条确认 `AGY-CODE-RULES.md` 第 2 节无命中
- **绕过所有权**：无命中（无关联对象、无单例/全局状态、无扩展偷挂状态、无反射或 swizzle；帧节奏状态收敛为 `MetalTerminalRenderer` 内 `private let stateLock` + `private var framePacing` 单一所有者）。
- **豁免与特例**：无命中（未新增任何布尔开关、环境分支、进程类型分支或测试专用生产分支；背压测试使用 Metal 公开的 `MTLSharedEvent` 阻塞既有 `commandQueue`，不向生产代码加测试入口）。
- **事后对账**：无命中（无 `didSet` 修补或二次对账；`pendingRedraw` 与 `needsSurfaceRecovery` 均为直接从 `framePacing` 派生的加锁只读计算属性）。
- **可选依赖 + 回退**：无命中（彻底删除旧 `frameSemaphore` / `markPendingRedraw` / `consumePendingRedraw` 路径，无新旧并存或兼容桥；测试中前置对象均用 `try XCTUnwrap`）。
- **吞错**：无命中（无 `try?`、空 `catch` 或吞掉失败返回空结果；drawable / commandBuffer 创建失败时仍显式 `releaseFrameSlot()` 并进入 `markSurfaceRecoveryNeeded`）。
- **暂态拼凑**：无命中（删去分离的信号量计数 + 独立 `pendingRedraw` 标志拼凑，改为同一临界区内的 `FramePacingState` 原子转换）。
- **测试补丁**：无命中（零 `sleep`、零 `Task.yield()`、零逐帧 GPU 排空栅栏、零放宽断言；`waitForBlockedDisplayPass` 使用 `CFRunLoopObserver(.beforeWaiting, order: .max)` 精确事件通知而非轮询或休眠；所有断言均面向用户可见行为——提交次数、视口滚动偏移、脏区消费、无恢复与无需新输入自动恢复最新视口）。

## 质询 / 未完成项
- **未完成项**：无（未读 `.git`、未运行 `git`、未修改白名单外文件）。
- **文件行数说明**：`MetalTerminalRenderer.swift`（原 697 行 -> 现 729 行）与 `TerminalRenderingAndMetalTests.swift`（原 667 行 -> 现 806 行）均在改动前即超过 500 行建议线；因本卡文件白名单明确限定仅改已有文件、不得新建文件，未拆独立文件。
- **范围外存量提醒（供 Claude 决定是否进 BACKLOG）**：同测试文件内未改动的 `testDisplaySchedulerPresentsMetalOnSameVSyncTickWithoutSecondDisplayLinkHop`（第 581/623 行）仍保留对 `drawable.drawableID` 严格递增的断言；本卡仅限定修改平滑滚动用例并新增背压恢复用例，故未触碰该既有测试。

---

## fix3 · 恢复缩放有界等待、撤销无条件 `driver.pause()` 与漏唤醒真 RED 回归

### 方案说明（对照 `AGY-CODE-RULES.md` §0）
- **卡的方案**：保留 fix2 的单锁帧节奏架构，用单一 `NSCondition` 同时管理在途槽位、待重绘与缩放有界等待（仅当 drawable 尺寸变化且 `presentsWithTransaction` 时按固定截止时间循环等待最多 16 ms，超时在锁内登记待重绘；不恢复信号量；恢复 `lastPresentedDrawableSize`）；撤销 `draw(in:)` 入口的 `driver.pause()`；补齐漏唤醒真 RED（纯值类型状态机确定性转换，不向生产加测试分支）与缩放等待测试，并在报告中准确限定 headless 滚动测试结论。
- **本实现方案**：将帧节奏提炼为两个紧邻的小型内部类型：`MetalFramePacingState`（纯值类型状态机，仅提供 `tryAcquireSlot()`、`acquireOrMarkPending()`、`releaseSlot()`，不暴露分离的无条件 `markPendingRedraw()`，由构造保证 `inFlightFrames == 0 => !pendingRedraw`）与 `MetalFramePacer`（唯一 `NSCondition` 单锁所有者，提供 `acquireSlot(waitTimeout:)` 与 `releaseSlot()`）；`MetalTerminalRenderer` 仅持有 `private let framePacer = MetalFramePacer()` 与 `private var lastPresentedDrawableSize: CGSize = .zero`，撤销 `draw(in:)` 中的 `driver.pause()`。同时在端到端缩放测试中发现 `MTKView.setDrawableSize(_:)` 在 `draw(in:)` 内设置只标 `_sizeDirty`、不会立即更新 backing `CAMetalLayer.drawableSize`（导致当前 CA 事务仍拿到旧尺寸 drawable），因此在 `renderFrame` 获取 `view.currentDrawable` 前同步更新 `(view.layer as? CAMetalLayer)?.drawableSize`。
- **为什么更好**：`MetalFramePacingState` 让生产代码与确定性状态机测试直接共享同一份无锁纯转换逻辑（生产零测试分支、零重复逻辑）；`MetalFramePacer` 统一 `waitTimeout == 0` 立即失败与 `waitTimeout == 0.016` 固定截止时间循环等待，末尾统一走 `state.acquireOrMarkPending()` 消除超时边界的漏唤醒窗口；同步 `CAMetalLayer.drawableSize` 让缩放等待拿到槽位后在同一 CA 事务真正提交新尺寸纹理。
- **代价**：`MetalTerminalRenderer.swift` 增至 812 行、`TerminalRenderingAndMetalTests.swift` 增至 1184 行（两文件原已超 500 行，受本卡白名单不得新建文件限制未拆独立文件）。

### 改动文件清单（均在白名单内）
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift`
  - 新增内部纯值类型 `struct MetalFramePacingState: Equatable`（`maxInFlightFrames = 3`、`inFlightFrames`、`pendingRedraw`、`surfaceNeedsRecovery`、`tryAcquireSlot()`、`acquireOrMarkPending()`、`releaseSlot()`）与唯一锁所有者 `final class MetalFramePacer`（单把 `NSCondition`，`resizeSlotWaitTimeout = 0.016`，`acquireSlot(waitTimeout:)` 按固定 `deadline = Date(timeIntervalSinceNow: waitTimeout)` 循环等待并在退出锁前调用 `state.acquireOrMarkPending()`，`releaseSlot()` 在同一锁内递减计数、消费 `pendingRedraw` 并 `condition.signal()`）。
  - `MetalTerminalRenderer` 删除 fix2 的 `private struct FramePacingState`、`private let stateLock = NSLock()`、`private var framePacing` 与 `tryAcquireFrameSlot()`，改为单一 `private let framePacer = MetalFramePacer()`。
  - 恢复 `private var lastPresentedDrawableSize: CGSize = .zero` 与 `isDrawableResize` 判定（仅当 `externalDrawable == nil && view.presentsWithTransaction && (view.drawableSize != targetDrawableSize || (lastPresentedDrawableSize != .zero && lastPresentedDrawableSize != targetDrawableSize))` 时启用 16 ms 有界等待），在提交呈现后更新 `lastPresentedDrawableSize = CGSize(width: activeTex.width, height: activeTex.height)`，并在 `view.currentDrawable` 前同步更新 `metalLayer.drawableSize`。
  - 撤销 `draw(in:)` 入口的无条件 `driver.pause()`。
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift`
  - 新增 `testMetalFramePacingStateMachineEliminatesLostWakeup`：遍历全部交错 `k ∈ {0, 1, 2, 3}`（初始满槽检查失败后有 `k` 个在途帧完成、再执行最终决策、最后排空剩余在途帧），验证 `MetalFramePacingState.acquireOrMarkPending()` 在每一种交错下必满足 `acquired || redrawRequests >= 1` 且排空后 `pendingRedraw == false`；并附 200 轮 4 线程 `NSCondition` 屏障并发压力验证 `MetalFramePacer` 活性与线程安全。
  - 新增 `testMetalFramePacerBoundedWaitAcquiresReleasedSlotAndMarksPendingOnTimeout`：验证 `MetalFramePacer.acquireSlot(waitTimeout:)` 槽位提前释放时唤醒并取得槽位（无重复补画），超时时等待至固定截止时间并在锁内登记 `pendingRedraw`、释放后触发 1 次补画。
  - 新增 `testMetalResizeBoundedWaitAcquiresReleasedSlotAndCommits`：通过真实 `TerminalView.viewWillStartLiveResize()` + `setFrameSize` + `MTLSharedEvent` 占满三槽，在 16 ms 截止前释放 GPU 门控，验证 `mtkView.draw()` 同步取得槽位并提交与新尺寸一致的 drawable 纹理、`!pendingRedraw`、`metalDirtyRange == nil`。
  - 新增 `testMetalResizeBoundedWaitTimeoutRecordsPendingRedrawAndRecovers`：验证 live resize 下同尺寸满槽不等待 16 ms；尺寸变化且满槽持续不释放时等待 `>= 12 ms` 后超时并在锁内记录 `pendingRedraw`、保留 `metalDirtyRange`；随后不产生新输入释放 GPU 门控，自动补画并提交新尺寸 drawable。
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer+Encoding.swift`：fix3 无需修改（沿用 fix2 已删分离 `markPendingRedraw`/`consumePendingRedraw` 状态）。
- `docs/refactor/phase-2-evidence/flaky-metal-drawable.md`（本节）。

### 删除符号与零命中验证
- **fix3 新增删除的生产符号**（均位于 `MetalTerminalRenderer.swift`）：
  - `MetalTerminalRenderer.FramePacingState`（私有助手，统一替换为 `MetalFramePacingState`）
  - `MetalTerminalRenderer.stateLock`（`NSLock`，统一替换为 `MetalFramePacer` 唯一 `NSCondition`）
  - `MetalTerminalRenderer.framePacing`、`MetalTerminalRenderer.tryAcquireFrameSlot()`
  - `draw(in:)` 入口无条件 `driver.pause()` 调用
  - 延续 fix2 已删除且绝未恢复：`frameSemaphore`（`DispatchSemaphore`）、`markPendingRedraw()`、`consumePendingRedraw()`
- **验证命令**（沙箱内 `rg` 报 `operation not permitted`，实跑 `/usr/bin/grep`，等价 `rg` 见注释）：
  ```sh
  # 1. 渲染器实现中无信号量、无 NSLock、无旧符号：
  /usr/bin/grep -rnE --include="*.swift" --exclude-dir=".build" \
    "frameSemaphore|markPendingRedraw|consumePendingRedraw|tryAcquireFrameSlot|markPendingAfterFailedWaitForRedCheck|DispatchSemaphore|NSLock" \
    Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift \
    Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer+Encoding.swift
  # 等价 rg:
  # rg -n 'frameSemaphore|markPendingRedraw|consumePendingRedraw|tryAcquireFrameSlot|DispatchSemaphore|NSLock' \
  #   Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift \
  #   Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer+Encoding.swift

  # 2. 全仓生产代码与 App/SSHMonKit 零旧符号：
  /usr/bin/grep -rnE --include="*.swift" --exclude-dir=".build" \
    "frameSemaphore|markPendingRedraw|consumePendingRedraw|tryAcquireFrameSlot|markPendingAfterFailedWaitForRedCheck" \
    Packages/SwiftTerm/Sources App Packages/SSHMonKit
  # 等价 rg:
  # rg -n 'frameSemaphore|markPendingRedraw|consumePendingRedraw|tryAcquireFrameSlot' \
  #   Packages/SwiftTerm/Sources App Packages/SSHMonKit
  ```
  - **结果**：两条命令均返回退出码 `1`（**0 命中**）。注：`TerminalRenderingAndMetalTests.swift:729` 注释中有一处说明旧拆分顺序的文字提及 `markPendingRedraw`，全仓 Swift 代码实现 0 命中。

### RED / GREEN 命令与结果摘要

#### RED 1：缩放有界等待（直接在未改动的 fix2 生产代码上运行）
命令：
```sh
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
  swift test --package-path Packages/SwiftTerm --filter testMetalResizeBoundedWait
```
结果：**FAIL（2 tests, 7 failures）**：
- `testMetalResizeBoundedWaitAcquiresReleasedSlotAndCommits`：fix2 槽满立即返回，不等待 GPU 释放：
  - `XCTAssertEqual failed: ("0") is not equal to ("1") - Resize draw must wait for a slot release instead of returning immediately`
  - `XCTAssertEqual failed: ("3") is not equal to ("4") - Resize draw must acquire the freed slot before the 16 ms deadline and commit synchronously`
  - `XCTAssertEqual failed: ("Optional((640.0, 320.0))") is not equal to ("Optional((720.0, 360.0))")`
- `testMetalResizeBoundedWaitTimeoutRecordsPendingRedrawAndRecovers`：fix2 缩放帧耗时 `0.000833 ms` 即返回，未执行 16 ms 有界等待：
  - `XCTAssertGreaterThanOrEqual failed: ("0.000833") is less than ("12.0") - Live-resize draw with changed drawable size must perform bounded ~16 ms wait (elapsed=0.000833 ms)`

#### RED 2：漏唤醒回归（旧「先 wait 失败、后标记」分离顺序）
命令：在 `testMetalFramePacingStateMachineEliminatesLostWakeup` 的 `k ∈ {0, 1, 2, 3}` 状态转换测试中，先按旧实现分离步骤（`tryAcquireSlot()` 失败 → `k` 个在途帧释放 → 独立无条件写 `pendingRedraw = true` → 排空剩余在途帧）运行：
```sh
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
  swift test --package-path Packages/SwiftTerm --filter testMetalFramePacingStateMachineEliminatesLostWakeup
```
结果：**确定性 FAIL（1 test, 3 failures，稳定命中 `k = 3`）**：
- `XCTAssertTrue failed - Interleaving k=3: lost wakeup — neither acquired slot nor emitted redraw after last in-flight frame released`
- `XCTAssertFalse failed - Interleaving k=3: pendingRedraw must never remain stranded at 0 in-flight frames`
- `XCTAssertFalse failed`（`needsSurfaceRecovery` 在 `inFlightFrames == 0` 时永久残留）
切换为单锁原子转换 `MetalFramePacingState.acquireOrMarkPending()` + `MetalFramePacer`（单 `NSCondition`）并彻底移除临时 RED 步骤后，同用例在全部 `k ∈ {0, 1, 2, 3}` 与并发压测下转绿。

#### GREEN（最终代码实测，无后续代码改动）
1. **整类测试（全量 19 个用例）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
     swift test --package-path Packages/SwiftTerm --filter TerminalRenderingAndMetalTests
   ```
   - `Build complete! (2.05秒)`，零 Swift 编译告警。
   - `Executed 19 tests, with 0 failures (0 unexpected) in 0.489 (0.493) seconds`（0 skipped）：
     - `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`: `passed (0.053 seconds)`
     - `testMetalBackpressureRecoversLatestViewportWithoutNewInput`: `passed (0.049 seconds)`
     - `testMetalFramePacingStateMachineEliminatesLostWakeup`: `passed (0.005 seconds)`
     - `testMetalFramePacerBoundedWaitAcquiresReleasedSlotAndMarksPendingOnTimeout`: `passed (0.030 seconds)`
     - `testMetalResizeBoundedWaitAcquiresReleasedSlotAndCommits`: `passed (0.045 seconds)`
     - `testMetalResizeBoundedWaitTimeoutRecordsPendingRedrawAndRecovers`: `passed (0.070 seconds)`
2. **6 个相关用例空闲连续 20 次**：
   - 过滤器：`TerminalRenderingAndMetalTests/(testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll|testMetalBackpressureRecoversLatestViewportWithoutNewInput|testMetalFramePacingStateMachineEliminatesLostWakeup|testMetalFramePacerBoundedWaitAcquiresReleasedSlotAndMarksPendingOnTimeout|testMetalResizeBoundedWaitAcquiresReleasedSlotAndCommits|testMetalResizeBoundedWaitTimeoutRecordsPendingRedrawAndRecovers)`
   - 结果：`IDLE 6-test suite: 20/20 PASS (0 skipped, 120/120 test executions)`（耗时 25s）。
3. **6 个相关用例 6 进程 `python3` CPU 压力下连续 20 次**：
   - 结果：`CPU-STRESS (6 procs) 6-test suite: 20/20 PASS (0 skipped, 120/120 test executions)`（耗时 15m27s）。
4. **ThreadSanitizer（`--sanitize=thread`）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
     swift test --package-path Packages/SwiftTerm \
     --scratch-path /Users/y/data/ios/sshmon/.build/spm-swiftterm-tsan \
     --sanitize=thread --filter TerminalRenderingAndMetalTests
   ```
   - `Executed 19 tests, with 0 failures (0 unexpected) in 1.191 (1.197) seconds`（0 TSan warning / 0 skipped）。
5. **未接线钩子门禁**：
   ```sh
   bash scripts/check-unwired-hooks.sh
   ```
   - `PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).`

### 结论范围准确限定（对照 fix3 第 4 条）
- 在当前 headless `xctest` 环境中，窗口 `occlusionState.contains(.visible)` 恒为 `false`、`MTLDrawable.presentedTime` 恒为 `0.0`，`requestVSyncFrame()` 走 AppKit `setNeedsDisplay` 回退路径。
- 因此 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll` 证明的是：**每次平滑滚动触发 1 次 `MTKView.draw()` 提交、视口精确推进 `6.0 pt`、`metalDirtyRange` 被消费且不落入 surface recovery**；**不宣称**验证了每个真实硬件 VSync tick 触发或 WindowServer 实际合成上屏（`presentedTime > 0`）。
- 同样，缩放与背压测试证明的是单锁 `NSCondition` 有界等待、超时原子登记、释放自动补画以及提交给 Metal 的 drawable 纹理尺寸与最新视口状态正确，不宣称替代真机有屏 WindowServer 合成观测。

### 自查：逐条确认 `AGY-CODE-RULES.md` 第 2 节无命中
- **绕过所有权**：无命中（无关联对象、无全局单例/静态缓存、无扩展挂状态、无反射或 swizzle；帧节奏状态唯一归属于 `MetalTerminalRenderer.framePacer` 内的 `NSCondition` + `MetalFramePacingState`）。
- **豁免与特例**：无命中（无新增布尔开关、无环境/进程类型分支、无测试专用生产分支或测试钩子；`acquireSlot(waitTimeout:)` 是生产普通帧 `0` 与缩放帧 `0.016` 的统一接口；E2E 测试使用公开 `NSView.viewWillStartLiveResize()`、`setFrameSize(_:)` 与 Metal 公开 `MTLSharedEvent`）。
- **事后对账**：无命中（无 `didSet` 修补或二次对账；`pendingRedraw` 与 `needsSurfaceRecovery` 均直接由 `MetalFramePacer` 锁内状态派生）。
- **可选依赖 + 回退**：无命中（无新旧路径并存或信号量兼容桥；`frameSemaphore` 与独立 `markPendingRedraw`/`consumePendingRedraw` 保持彻底删除）。
- **吞错**：无命中（无 `try?`、空 `catch` 或吞错返回空结果；drawable / commandBuffer 获取失败时仍释放槽位并转入 `markSurfaceRecoveryNeeded`）。
- **暂态拼凑**：无命中（删除分离信号量与独立标记，以 `MetalFramePacingState` 单一原子转换维护不变量 `inFlightFrames == 0 => !pendingRedraw`）。
- **测试补丁**：无命中（零 `sleep`、零 `Task.yield()`、零逐帧 GPU 排空栅栏、零放宽断言；`testMetalFramePacingStateMachineEliminatesLostWakeup` 以纯状态转换确定性证明漏唤醒消除，并发段用 `NSCondition` 屏障同步，背压段用 `CFRunLoopObserver` 精确同步，缩放 E2E 段用 `MTLSharedEvent` 精确控槽）。

### 质询 / 未完成项
- **未完成项**：无（未读 `.git`、未运行 `git`、未改白名单外文件）。
- **文件行数说明**：`MetalTerminalRenderer.swift`（812 行）与 `TerminalRenderingAndMetalTests.swift`（1184 行）在改动前即超 500 行；因文件白名单限定仅改既有文件未新建文件，故 `MetalFramePacingState` / `MetalFramePacer` 暂放于 `MetalTerminalRenderer.swift` 顶部。若后续 Claude 放开新文件白名单，可零改动抽至独立 `MetalFramePacer.swift`。

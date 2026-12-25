# TERM-size-B 交付结果报告

- **任务卡**: `TERM-size-B`（Swift Connection + Core + SwiftTerm Metal/DECCOLM + macOS UI + 契约文档与 20th golden）
- **基线分支 / 合并点**: `refactor/p1-03` (`7a330ee3`) + `--no-ff` 合并 `refactor/term-size-a` (`b79f3165`) → 基准合并提交 `4b40f023`
- **工作分支**: `swarm-term-size-b-f908c1d7`（独立 `share` worktree，未合并至主分支、未推送远端）
- **代码实现提交**（基于 `4b40f023`）:
  1. `63a7c60b` — `feat(contract): add outputSize wire contract, 20th p2 golden, and WIRE.md spec`
  2. `e54034fc` — `feat(swiftterm): add TerminalViewportTransform, 32B Metal RowTransform, GPU scissor, and DECCOLM guard`
  3. `4a80c916` — `feat(core): enforce host-authoritative PTY size, single-owner admission/writer, and transport migration`
  4. `81b0a091` — `feat(macos): wire viewport panning, TUI mouse routing, SGR-Pixel insets, and size-mismatch banners`
  5. `4152c443` — `test(term-size-b): add authoritative size, viewport transform, and Mac panning suites; migrate tests`
  6. `b887e272` — `docs(refactor): add TERM-size-B Codex R1-R6 review logs and result report`
  7. `84a98bb1` — `fix(term-size-b): unify @Observable localViewportSize, clear overflow pendingSizes, map IME fallback, and remove Task.yield test loops`（解决 `@verifier` `#37` 审计全部 4 项：P1 #1、P1 #2、P2 #1、P2 #2）
  8. （本结果报告更新见随后的 `docs(refactor)` 提交）
- **Codex 只读对抗审查结论**: **R6 `VERDICT: APPROVE` (`P0: 0 | P1: 0 | P2: 0`)**
- **受保护 `TERM-size-A` 边界检查**: **0 修改**（`git diff 4b40f023..HEAD --exit-code` 对 `mesh/proto/`, `mesh/ptyhost/`, `mesh/connsvc/`, `mesh/conn/wire_pty.go`, `mesh/conn/testdata/contract/p2-{09,11}/hello*.json` 返回 `0`）

---

## 1. 做了什么

### 1.1 协议契约与 Golden 向量（Commit `63a7c60b`）
- 新增第 20 份 `p2` golden 向量 `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`，同步更新 `mesh/conn/WIRE.md`、`mesh/conn/pty_contract_test.go` 与 Swift 侧 `ConnectionContractRegistry.swift` / `ConnectionPTYContractGoldenTests.swift`。
- 严格校验 `outputSize` 控制帧：`cols >= 2`、`rows >= 1`、`atOffset` 必填（缺失、零值或负尺寸均按不可重试协议错误拒绝）；`presence_update` 仅作控制权信息通报，永不驱动本地网格尺寸。
- 接入 `pty.outputSize` 能力协商字段（`AirTTYControlProtocol.swift` / `ConnectionWireTypes.swift` / `PTYControlWireTypes.swift` / `AirTTYTerminalEvent.swift`）。

### 1.2 SwiftTerm Metal 缩放、平移、GPU Scissor 与 DECCOLM 守卫（Commit `e54034fc`）
- 新增 `TerminalViewportTransform`（单源只读几何变换模型）：网格小于视口时严格 1:1 左上角对齐；网格大于视口时按可读字号下限（macOS `8.0 pt`）等比缩放并在超出视口时提供二维平移。
- 扩展 Metal `TerminalGPURowTransform` 至 32 字节（`viewport`、`rowOffset`、`viewportTranslate`、`viewportScale`），更新 `Shaders.metal` 与 `TerminalMetalSceneEncoder.swift`：所有行/字形/DEC 双宽双高/图片/光标/IME 共享同一 GPU 变换与基于 `effectiveClipRect` 的 `MTLScissorRect` 裁剪，平移零 `shapeRow` 重排。
- 在 `TerminalLayoutSnapshot` 上集中实现唯一 SGR-Pixel（DECSET 1016）坐标换算 `sgrPixelCoordinates(forGridPoint:gridColumns:gridRows:)`，采用 `floor` 并严格钳位至半开区间 `0..<gridWidthPx × 0..<gridHeightPx`；`TerminalPresentedSnapshot.mouseCoordinates(atViewPoint:)` 与 `SSHShellView+MouseAndMenu.swift` 回退路径共同复用。
- 在 `TerminalOptions` 与 `Terminal.swift` 新增 `allowRemoteDECCOLMResize`（远端托管会话置 `false`），阻止远端转义序列绕过主机 `outputSize` 单方面改列数；在 `TerminalGuardResize.swift` 区分 `scrollbackChanged` 与纯主题切换，避免远端主题切换误标 checkpoint dirty。
- 在 `MacTerminalSurfaceView` 新增 `liveViewportTransform` 与 `adjustViewportPanOffset(deltaX:deltaY:)`，支持呈现前连续手势增量无丢失累加，并在 `clearSessionScopedState()` 清空平移/缩放状态。

### 1.3 SSHMonCore 主机权威尺寸与单源准入/写入器（Commit `4a80c916`）
- **`AirTTYPTYFrameSplitter` / `AirTTYClientPTY` / `AirTTYPTYActivity` / `AirTTYTerminalAttachment`**:
  - 按字节偏移有序投递 `outputSize` 事件，在 `applyOverflowReset` 与 `applyReplayBoundary` 中无条件清空 `currentOutputSize` 与旧待决边界；零输出直接退出不要求前置 `outputSize`。
  - 维护 Connection 单调签发的 `replayLeg` 与 `arbitrationEpoch`（初始 `1`，每次角色变化递增），并在 `claimControl` 与 `resize(_:token:)` 写入前的最终线缆闸门（`onBeforeWireWrite` 之后、`wire.write` 之前）二次校验。
  - 单一 `attachment.size` 所有者：仅 `AirTTYTerminalAttachment.resize(_:token:)` 在线缆确认 `sent == true` 且句柄/令牌仍当前时提交 `self.size`；未确认的 `claimControl` 绝不污染重连尺寸。
- **`TerminalSessionAdmissionTypes` / `TerminalSessionInputGate` / `TerminalSessionEventHandler+Size` / `TerminalSessionTransportWriter`**:
  - 远端会话本地 `resize(_:)` / `applyConfiguration(_:)` 永不直接改写远端终端网格；仅由主机 `.outputSize` 通过 `handleOutputSizeEvent` 更新 `stateGuard` 与 `state.gridSize`。仅 `.historyOnly` 本地重排。
  - `TerminalSessionInputGate` 同步记录 `latestLocalLayoutSize` 与 `localLayoutRevision`，使紧随 `resize` 之后的 `requestControl()` 无需等待 `parserQueue` 即携带最新本地尺寸；同时跟踪 `delivered`/`parsed` 双游标的 `role` 与 `arbitrationEpoch`。
  - `TerminalSessionTransportWriter.ResizeQueueState` 彻底消除双份状态：
    - `LiveConnectionTarget`（含 `online` + `connectionEpoch`）绑定显式在线共享写者缩放意图，离线或重连后的共享旁观者绝不自动提交离线修订；
    - `ControllerSyncObligation`（含 `ControllerTarget` + `arbitrationEpoch` + `layoutRevision`）为 `observer -> controller` 强制同步的唯一所有者，跨瞬时 `replayLeg` 失败保留、降级为共享旁观者时立即回收；
    - `lastConfirmedControllerSync` 消除升权路径下在途/已完成提交导致的重复强制同步；
    - `TerminalWriteToken.requiredControllerArbitrationEpoch` 将控制者归属权从入队贯穿至最终线缆发送，共享模式降级与 `controller -> shared observer -> controller` ABA 均零字节拦截。
  - 迁移仓库内全部 `TerminalPTYTransport` 实现与调用方（含 `DemoTerminalPTYTransport`、iOS 双轨测试替身与基准/夹具）。

### 1.4 macOS 交互、鼠标路由与横幅（Commit `81b0a091`）
- `SSHShellView+Viewport.swift` / `SSHShellView+MouseAndMenu.swift`:
  - 按 macOS `8.0 pt` 可读字号下限计算 `minViewportScale`。
  - 只读旁观者永不上报远端鼠标事件，滚轮/触控板始终本地平移或滚动；可写 TUI 开启鼠标上报时，横向主导滚动（`abs(deltaX) > abs(deltaY)`，不依赖是否横向溢出）与 `Option + 滚轮` 走本地平移，纵向滚轮上报远端。
  - 新手势开始（`.began` / `.mayBegin` / 离散滚轮）即在零增量延迟分类之前重置 `scrollAccumulator`，杜绝跨手势小数残差泄露；手势结束无条件清除 `.interactiveGesture(false)`；滚轮/拖拽/释放边界均实时复核 `isRemoteMouseReportingActive`。
- `TerminalSessionStatusBanner.swift` / `SSHTerminalSession+*.swift` / `LocalPTYSession.swift`:
  - 旁观者尺寸失配横幅展示 `"远端尺寸 \(cols)×\(rows)（由 \(holder) 控制）"` / `"远端尺寸 \(cols)×\(rows)（只读旁观）"` 并接线 `"接管控制"`（`performTakeoverAction()` → `session.requestControl()`）；受限可写横幅展示 `"实际尺寸 \(cols)×\(rows)"`。
  - `DemoTerminalPTYTransport`（远端预览与本地预览）接入实际初始布局尺寸（`currentPTYSize` / `currentTerminalSize`），不再以硬编码 `80×24` 覆盖真实初始布局。

---

## 2. 删除与移除的旧实现 / 符号

- 删除 `TerminalRowMaterializer.swift` 中的 CPU 行内容裁剪逻辑（改为统一 GPU `MTLScissorRect` 裁剪，保证缩放与 Find Bar 裁剪下平移零重排）。
- 删除 `AirTTYTerminalAttachment+Input.swift` 中 `claimControl` 未经确认即提前改写 `self.size` 的逻辑（统一收敛至确认后的 `resize(_:token:)` 路径）。
- 删除 `TerminalSessionConfiguration.swift` / `TerminalSessionEventHandler.swift` 中远端会话本地 `resize` 直接调用 `stateGuard.resize` 改写远端网格的旧路径。
- 删除 `TerminalSessionTransportWriter.swift` 中旧的 `PendingLocalSync` / `forceSync` 重复状态与 `armControllerReconciliation` 补丁路径，改为单一 `ControllerSyncObligation` + `LiveConnectionTarget` 状态机。
- 删除 `SSHTerminalSession+NotificationsAndViewport.swift` 中与统一投影助手竞争的 `sizeChanged` 尺寸覆写，以及 `SSHShellView+MouseAndMenu.swift` 中重复的 SGR-Pixel 钳位公式。
- （Commit `84a98bb1`，响应 `@verifier` `#37`）删除 `ViewportDimensionsState.localColumns`、`ViewportDimensionsState.localRows`（改为 `MacTerminalHostBinding.localViewportSize` 单一 `@Observable` 所有者，由 `SSHShellView.currentLayout` `didSet` 同步驱动，覆盖 `setFrameSize` / `didChangeLayout` / 字体缩放全路径）、删除 `AirTTYPTYFrameSplitter.dropPendingSizes(through:)`（`applyOverflowReset` 改为与 `applyReplayBoundary` 一致全量清空 `pendingSizes`）、删除 `#if DEBUG` 测试钩子 `TerminalSessionInputGate.highestSubmittedConfigRevision`（`TerminalSessionConfigurationQueue.highestValidRevision` 恢复 `private var`）。

---

## 3. 新增与扩展修改文件清单

### 3.1 新增文件（8 个代码/契约/测试文件 + 审查/结果文档）
- `mesh/conn/testdata/contract/p2/pty.control.outputSize.json`
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift`
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalViewportTransformTests.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionAdmissionTypes.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler+Size.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeTests.swift`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalAuthoritativeSizeAdmissionTests.swift`
- `App/Tests/SSHMonAppTests/MacTerminalViewportPanningTests.swift`
- `docs/refactor/dispatch/TERM-size-B-review{,-r2,-r3,-r4,-r5,-r6}-codex.{md,last.md}`
- `docs/refactor/cards/TERM-size-B.result.md`

### 3.2 超出原草稿最小白名单的必要扩展修改（全数处于 B 归属或契约签名迁移范围，0 个 `TERM-size-A` 保护文件）
- **核心/连接契约签名迁移**: `TerminalSessionPlugin.swift`、`TerminalSessionParserDriver.swift`、`TerminalSessionAdmissionTypes.swift`（自 `TerminalSessionInputGate.swift` 拆分以保持 `<= 500` 行）、`TerminalSessionEventHandler+Size.swift`（自 `TerminalSessionEventHandler.swift` 拆分以保持 `<= 500` 行）、`TerminalGuardResize.swift`、`LocalPTYSession.swift`、`DemoTerminalPTYTransport.swift`、`AppModel+SessionManagement.swift`、`App/iOS/Stores/TerminalStore+ColdRestore.swift`、`App/iOS/Testing/MobileTerminalSessionControllerTests+Doubles.swift`、`Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift`、`Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/main.swift`。
- **现有测试套件适配与行数合规**（迁移 `TerminalPTYTransport.resize(_:token:)` / `claimControl` 新签名与主机权威 `outputSize` 行为，全部保持 `<= 500` 行）:
  - `App/Tests/SSHMonAppTests/{DemoTerminalPTYTransportTests,MacTerminalHostContractsTests,MacTerminalInputTestSupport,MacTerminalInputTestSupport+Fixtures,TerminalCoreEmulationTests}.swift`
  - `Packages/SwiftTerm/Tests/SwiftTermTests/{MacTerminalHostContractsAndFocusTests,TerminalRowModelReworkTests,TerminalRowModelTests}.swift`
  - `Packages/SSHMonKit/Tests/SSHMonCoreTests/` 与 `SSHMonSSHMacTests/` 下相关测试与夹具（共 36 处适配）。
- **行数检查**: 全部 116 个非上游修改/新增 `.swift` 文件严格 `<= 500` 行（仅预存上游 `Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift` 因规范要求 DECCOLM 守卫变动 `+6/-2` 行为 7,519 行，`apple-standards` 门禁 PASS）。

---

## 4. Codex 只读对抗审查收敛记录

| 轮次 | 报告路径 | 结论 | P0 / P1 / P2 | 关键关闭项 |
| --- | --- | --- | --- | --- |
| R1 | `docs/refactor/dispatch/TERM-size-B-review-codex.last.md` | `REQUEST_CHANGES` | `0 / 7 / 7` | 移除未确认 `claimControl` 改 `size`；overflow 无条件清空 `outputSize`；实时复核鼠标授权；零增量 `.began` 延迟分类；呈现前连续平移累加；SGR-Pixel 扣减 padding；初始仲裁 epoch `1`；主题切换不脏 checkpoint |
| R2 | `docs/refactor/dispatch/TERM-size-B-review-r2-codex.last.md` | `REQUEST_CHANGES` | `0 / 4 / 5` | 区分控制者自动对账与共享旁观者；保留失败的强制升权同步义务；`.began` 先清 `scrollAccumulator`；Demo 预览接入实际初始尺寸；SGR-Pixel 半开上界集中化；确定性配置交错屏障；4 倍率 GPU 捕获 |
| R3 | `docs/refactor/dispatch/TERM-size-B-review-r3-codex.last.md` | `REQUEST_CHANGES` | `0 / 2 / 3` | 引入 `LiveConnectionTarget` 封堵同句柄重连离线修订提交；移除重复 `forceSync` 位；`FakePTYHandle.resize` 完整身份与 `.active` 复核；4 倍率 2D 平移下 `<= 1px` 独立像素包围盒（DECDWL 2× 宽、DECDHL 2× 高、Kitty/Sixel、精确 scissor）；全量测试文件压至 `<= 500` 行 |
| R4 | `docs/refactor/dispatch/TERM-size-B-review-r4-codex.last.md` | `REQUEST_CHANGES` | `0 / 1 / 0` | `TerminalWriteToken.requiredControllerArbitrationEpoch` 将控制者仲裁 epoch 贯穿至 `AirTTYPTYActivity.canSendResize` 最终线缆闸门；新增真实 socket `onBeforeWireWrite` 共享降级与 ABA 回归 |
| R5 | `docs/refactor/dispatch/TERM-size-B-review-r5-codex.last.md` | `REQUEST_CHANGES` | `0 / 0 / 1` | 引入 `lastConfirmedControllerSync` 与在途 `(controllerTarget, layoutRevision)` 匹配，结构性消除升权重复同步窗口 |
| **R6** | **`docs/refactor/dispatch/TERM-size-B-review-r6-codex.last.md`** | **`APPROVE`** | **`0 / 0 / 0`** | **全部 P0/P1/P2 清零，0 保护文件修改，116/116 非上游 Swift 文件 `<= 500` 行** |

---

## 5. 测试命令与完整验证摘要

### 5.1 提交后全量集成验证（`direct` 轨道，排除 iOS 构建/模拟器按协调指令）
- **命令**: `./scripts/test-all.sh --only standards,go,swift,netd-fixture,macos-app`
- **Summary 路径**: `.build/test-all/20261225-225303-15621/summary.txt`
- **被测 HEAD**: `4152c44311b72d40050327929c93fe0ce86c7d8f`
- **源码一致性**: **`一致`**（开始/结束工作区源码范围均为 `0 项`）
- **退出码**: **`0`**（所选 12 步全部 `PASS`，总耗时 `7m45s`，`失败用例: 0`；因按 `#25` 指令未运行 `ios-build`/`ios-tests`，总标记为 `PARTIAL`）

| 步骤 | 结果 | 耗时 | 计数摘要 |
| --- | --- | --- | --- |
| `apple-standards` | **PASS** | `0m07s` | `Localizable.xcstrings` 合法，Swift 源码 `<= 500` 行、View `<= 350` 行、`@Observable` 全绿 |
| `data-isolation` | **PASS** | `0m01s` | 严格遵守 `TEST_RUNNER_AIRTTY_DATA_ROOT` |
| `unwired-hooks` | **PASS** | `0m01s` | 0 个未接线 UI 按钮/钩子 |
| `go-file-size` | **PASS** | `0m00s` | Go 文件行数合规 |
| `go-vet` | **PASS** | `0m01s` | `go vet ./...` 0 告警 |
| `go-test` | **PASS** | `1m04s` | **2,156 通过 / 0 失败**（含 20th `pty.control.outputSize.json` golden 与全部 `TERM-size-A` Go 用例） |
| `go-race` | **PASS** | `0m52s` | **1,253 通过 / 0 失败** |
| `swift-sshmonkit` | **PASS** | `1m52s` | **1,256 通过 / 0 失败**（含 `TerminalAuthoritativeSizeTests` 8/8、`TerminalAuthoritativeSizeAdmissionTests` 6/6 及真实 `netd` 集成测试） |
| `swift-swiftterm` | **PASS** | `0m16s` | **306 通过 / 0 失败**（含 `TerminalViewportTransformTests` 6/6，含 1.0×/1.5×/2.0×/3.0× 真实 Metal 离屏像素包围盒与 scissor 断言） |
| `netd-fixture` | **PASS** | `0m03s` | 从当前源码全新构建 `sshmon-netd`（`sha256 d5dd7c34...`）与 `connection-ssh`（`sha256 74b7446e...`） |
| `macos-app` | **PASS** | `3m23s` | **622 通过 / 0 失败 / 0 跳过**（含 `MacTerminalViewportPanningTests` 5/5、`DemoTerminalPTYTransportTests`、`TerminalCoreEmulationTests` 与全部真实 `netd` 杀进程/控制面测试） |
| `required-tests` | **PASS** | `0m00s` | **`direct` 轨道 9/9 必跑真实进程用例全部 PASS**（3 Go + 1 SSHMonKit + 5 macOS App） |

### 5.2 `@verifier` `#37` 审计修复（Commit `84a98bb1`）与复测证据
- **4 项修复闭环**：
  - **P1 #1**（macOS 失配横幅响应窗口/窗格/字体缩放）：在 `MacTerminalHostBinding` 建立单一 `@Observable private(set) var localViewportSize`，由 `SSHShellView.currentLayout` `didSet`（覆盖 `setFrameSize`、`terminalView(_:didChangeLayout:)`、`recomputeLayoutAndCommitIfNeeded`）同步推送；`SSHTerminalSession.localViewportCapacity` 与 `LocalPTYSession.currentTerminalSize` 共用同一 `@Observable` 源。新增 `MacTerminalViewportPanningTests.testBannerAndMismatchReactImmediatelyToShellFrameResizeWithoutCoreProjection` 验证不触发 Core 投影时，窗口 frame 变化与字体缩放均立即触发 `@Observable` `hasViewportSizeMismatch` 失效与横幅更新。
  - **P1 #2**（测试零 `Task.yield()` / `sleep` 忙等）：彻底移除 `TerminalAuthoritativeSizeTests`、`TerminalAuthoritativeSizeAdmissionTests`、`TerminalCoreEmulationTests` 中的全部 `Task.yield()` 循环，改用 `withObservationTracking` `waitUntil`、`@MainActor` 有序提交、`ConnectionScriptGate`、`driver.writer.drain()` 与 `FakePTYHandle.setResizeAction` 回调。`git diff 4b40f023..84a98bb1 -- '*Tests*.swift' | grep -E "^\+.*(Task\.yield|Task\.sleep|usleep|sleep\()"` 返回 **0 匹配**。
  - **P2 #1**（`AirTTYPTYFrameSplitter.applyOverflowReset`）：改为全量清空 `pendingSizes`（与 `applyReplayBoundary` 语义一致），防止流水线中尚未投递的旧 `outputSize` 残留在 overflow 之后；已在 `TerminalAuthoritativeSizeTests` 增加回归断言。
  - **P2 #2**（`SSHShellView+IME.swift:147` 末级回退）：对 `snapshot.layout.cellRectPoints(...)` 经 `snapshot.layout.viewportTransform.gridToView(...)` 映射后再转视图/屏幕坐标；已在 `MacTerminalViewportPanningTests` 增加缩放+平移下的 `firstRect(forCharacterRange:)` 回退断言。
- **提交后综合验证（HEAD `84a98bb1`）**:
  - **命令**: `./scripts/test-all.sh --only standards,go,swift,netd-fixture`
  - **Summary 路径**: `.build/test-all/20261225-234451-88125/summary.txt`
  - **源码一致性**: **`一致`**，退出码 **`0`**，所选 11 步全部 **PASS**（总耗时 `4m03s`，`失败用例: 0`）：
    - `apple-standards` PASS、`data-isolation` PASS、`unwired-hooks` PASS（151 扫描 / 139 已接线 / 12 白名单）、`go-file-size` PASS、`go-vet` PASS
    - `go-test`: **2,156 通过 / 0 失败**；`go-race`: **1,253 通过 / 0 失败**
    - `swift-sshmonkit`: **1,256 通过 / 0 失败**（含 `TerminalAuthoritativeSizeTests` + `TerminalAuthoritativeSizeAdmissionTests` + 真实 `netd` 集成测试）；`swift-swiftterm`: **306 通过 / 0 失败**
    - `netd-fixture` PASS；`required-tests`（已评估 4/4 真实进程用例）PASS
  - **macOS App 目标套件复测（HEAD `84a98bb1`，隔离 `TEST_RUNNER_AIRTTY_DATA_ROOT`）**:
    - 10 个核心终端/宿主/IME/LocalPTY 测试套（`MacTerminalViewportPanningTests` 6/6、`TerminalCoreEmulationTests`、`MacLocalHostBindingTests`、`MacTerminalInputIMEAccessibilityTests`、`MacTerminalBroadcastTargetAndViewportTests`、`WorkbenchBrokerAndLocalPTYTests`、`TerminalWorkspacePresentationTests`、`SSHTerminalConversationAndStatusBarTests`、`DemoTerminalPTYTransportTests`、`AirTTYTerminalConnectionTests`）：**84 通过 / 0 失败（7.100s）**。
    - 注：完整 `./scripts/test-all.sh --only netd-fixture,macos-app` 因本机当前锁屏触发脚本前置保护退出码 2（`.build/test-all/20261225-234933-9814/summary.txt`），需解锁屏幕后补跑窗口渲染节拍类全量 `macos-app` 门禁（修复前基线 `4152c443` 已 622/622 PASS）。

---

## 6. 未完成项 / 后续协调

- `TERM-size-C`（iOS 视口缩放/双指平移/命中测试/IME/横幅）归属独立任务卡，不在本卡范围。
- 完整双轨验收门禁（`./scripts/test-all.sh` 含 `ios-build`/`ios-tests` 以及 `--track mas`）待协调者合并 `TERM-size-A` + `TERM-size-B` + `TERM-size-C` 后统一执行。

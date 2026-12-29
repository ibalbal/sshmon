# SHARED-host-ui-and-floating-controls 交付结果

## 基线与范围
- 干净合入基线：`626f5f76b65c1b5dcff7f068ca671eece46d41f2`（`0f8f3bb7` + `--no-ff` 合入 `00609dfb` `SHARED-host-attach-go` + `--no-ff` 合入 `eca6f621` `LOCAL-restore-auto-control`）。
- Go / `mesh/**` 改动：`0` 个文件（`git diff --name-only 626f5f76 -- mesh/` 为空）。

## 完成了什么

### Part 1：共享访客会话宿主旁观 / 直接接管 / 授权中断（Swift 目录与全生命周期隔离）
1. **目录与归属严格隔离 (`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDirectory*.swift`, `App/macOS/App/AppModel+SessionDirectory.swift`)**：
   - 在 `TerminalOpenTab` 新增 `isSharedGuestWatch: Bool`，目录内部彻底分离 `Sources.tab`（owner 窗格）与 `Sources.watchTab`（临时旁观窗格），即便同 `TerminalSessionKey` 存在断线/失败的 owner 窗格、owner checkpoint 或 owner `pendingRemovals`，访客行也绝不绑定或污染 owner 状态。
   - 访客行（`host?.role == .owner && opener.kind == .share`）与孤儿旁观页（`isOrphanWatch`：宿主列表删除已退出访客后仍打开的 watch tab）均维持访客隔离：未打开/断线暴露 `.attach` + `.terminate`（本地含 `.revokeShare`），已打开暴露 `.focus` + `.closeDisplay` + `.terminate`（宿主删记录后自动收敛为 `[.focus, .closeDisplay]`，绝不退化回 owner `.forgetHistory` / `.reconnectNew`）。
2. **附着、接管、关闭与终止全链路闭环 (`AppModel+SessionManagement.swift`, `AppModel+WorkbenchSessions.swift`, `AppModel+TerminalTabLifecycle.swift`, `AppModel+TerminalFeatures.swift`, `LocalPTYSession.swift`, `SSHTerminalSession*.swift`, `TerminalSplitContainer+SSH.swift`)**：
   - 宿主打开 `.share` 访客会话强制以 `.observe` / `initialControlClaim: .never` / `checkpointRead: nil` / `checkpointing: nil` 打开（绝不自动抢占访客控制权、绝不读/写 owner 存档），复用分支强校验 `paneIsSharedGuest == isSharedGuest` 禁止复用碰撞 owner 窗格。
   - 浮层 **`接管控制`** 调用真实 `requestControl()`（`claim_control`），仅在正向收到 `controlState?.role == .controller`（`isControllerAttached`）后显示 `共享访客 · 本机已接管 [中断]`，`controlState == nil` 时显示 `共享访客 · 正在确认控制状态…`。
   - 浮层 **`中断`** 由 `onTerminateSharedGuest` + `canTerminateSharedGuest` 统一绑定到权威 `AppModel.requestManagement(.terminate)`（`DELETE /v1/conn/pty-sessions/{id}`）；访客终止仅释放已确认 watch attachment 并移除 watch 显示，严禁进入 owner `removeSessionHistory` 或消费 `sessionCatalog.pending[key]`；失效或错误均弹出可见 Toast（零假按钮）。
   - 关闭 watch tab（Tab X / `⌘W` / `.closeDisplay` / 混合分屏关窗格，即便接管后处于 `.controller`）仅 `detach` 宿主旁观连接，绝不终止访客 PTY。
3. **冷恢复与布局清单单一序列化 (`MacTerminalColdRestoreCoordinator.swift`, `AppModel+TerminalColdRestore.swift`, `WorkbenchLocalTab.swift`, `AppModel+WorkspaceSessions.swift`)**：
   - 冷恢复在解析 checkpoint / `controlLease` 之前拉取本机及 manifest 引用 Peer 的 `ptySessions.list` 并判定 `.share` 归属，强制无存档、无租约、`.observe`、`initialControlClaim: .never`、`isSharedGuestSession: true`，并贯穿本机、远端主窗格及跨服/同服 companion 工厂。
   - 收敛为唯一可持久化布局生成器 `MacWorkspaceLayoutManifest.TabRecord.persisting(tabID:splitTree:leaves:)`，先剔除临时 watch 叶节点与空 tab，再从有效持久化 ID 集合解析 Workbench 与 Workspace 窗口的 `selectedTabID`。

### Part 2：终端交互控制与状态条右上角 Liquid Glass 浮层化（零布局抖动 / 零 `SIGWINCH`）
1. **彻底移除撑高布局的 `topChrome`**：
   - `TerminalStageLeafHost` 简化为单一不变式 `ZStack`（`TerminalEmulatorSurface` + `canvasOverlay()`），终端画布全状态 100% 满高、分屏严格像素对齐、零 `SIGWINCH`、零 transport resize。
   - 同步移除本地与远端 stage 顶部 `VStack` 占位容器。
2. **统一 Liquid Glass 浮层胶囊与窄分屏自适应 (`TerminalFloatingCapsuleChrome.swift`, `WorkbenchLocalTerminalPane.swift`, `WorkbenchLocalTerminalOverlays.swift`, `TerminalSessionStatusBanner.swift`, `TerminalStageLeafHost.swift`, `TerminalMultilinePasteSlot.swift`, `MacTerminalHostChrome.swift`, `TerminalStickyAndActionBars.swift`)**：
   - 所有状态/控制胶囊（`.observer` + `接管控制`、共享访客 `本机已接管 [中断]`、`.loading` / `.reconnecting` / 失败与断开、`.historyOnly`、`.lifecycle`、存档失败 pill、一次性通知、广播安全提示、多行粘贴确认、OSC 52 剪贴板确认）统一浮于 `.topTrailing`（`.padding(.top, 10).padding(.trailing, 16)` 避让右侧滚动条）。
   - `TerminalTopFloatingOverlayLayout` 保持透明背板 `Color.clear.allowsHitTesting(false)` 点击透传至终端画布；宽屏（`>= 560pt`）采用 `<= 40%` / `<= 56%` 左右分区留白，窄分屏（`< 560pt`，含 `220pt` 极窄分屏）自动转为右上垂直堆叠（控制/安全胶囊置顶、sticky 置下），并配合 `MacTerminalOSC52PromptSlot`、`TerminalMultilinePasteSlot`、`TerminalStickyCommandBannerSlot` 的 `ViewThatFits(in: .horizontal)` 自适应折行实现零重叠零溢出。
   - 完整遵循 Apple HIG（`apple-design` 5-Lens）：Liquid Glass 仅用于浮层功能层 + `WorkbenchGlassGroup` 容器归组、支持 `accessibilityReduceTransparency` 不透明回退、`colorSchemeContrast == .increased` 强化描边、`accessibilityReduceMotion` 静态替代、深浅色自适应及全部按钮 `>= 28×28pt` 命中区。

## 删除了什么
- 删除 `TerminalStageLeafHost.topChrome` 泛型参数、属性及外层 `VStack` 布局分支（`App/macOS/Terminal/Views/TerminalStageLeafHost.swift`）。
- 删除 `SSHLeafTopChrome` 顶栏视图类型（`App/macOS/Terminal/Views/TerminalStageLeafHost.swift`）。
- 删除 `LocalTerminalHostChrome` 与 `WorkbenchLocalTerminalTopChrome` 顶栏视图类型（`App/macOS/Terminal/Views/MacTerminalHostChrome.swift`、`App/macOS/Workbench/WorkbenchLocalTerminalOverlays.swift`、`App/macOS/Workbench/WorkbenchLocalTerminalPane.swift`）。
- 删除 `TerminalStageView` 与 `WorkbenchTerminalStageHost` 中已废弃的顶栏占位包装与 `VStack` 分层。
- 删除重复布局序列化路径（收敛至 `MacWorkspaceLayoutManifest.TabRecord.persisting(tabID:splitTree:leaves:)`，无新旧并存）。

## 测试与门禁验证摘要
1. **SSHMonKit 单元测试**：
   - 命令：`swift test --package-path Packages/SSHMonKit --filter "TerminalSessionDirectoryTests|LocalPTYInitialControlClaimTests"`
   - 结果：**PASS — 25/25 通过，0 失败**（含访客目录动作矩阵、孤儿 watch tab、同 key owner/checkpoint/pending 隔离与本地 `.never`/`.ifUncontrolled` 策略）。
2. **macOS App 回归 + 新增对抗验证套件（11 个测试类）**：
   - 覆盖：`MacColdRestoreAndLifecycleTests`（含 `MacSessionDirectoryTests`、`MacSharedGuestAndFloatingControlsTests`、`MacSharedGuestAndFloatingControlsTests+Adversarial`、`WorkbenchSessionListTests`、`WorkbenchSessionReplacementTests`）、`MacTerminalFlickerStructuralTests`、`MacTerminalLatencyAndReadinessRegressionTests`、`MacTerminalP205CDScreenshotTests`、`MacP205CDFix1RegressionTests`、`MacP205CDFix2RegressionTests`、`MacP205CDFix3RegressionTests`、`MacP205CDFix4RegressionTests`、`MacLocalHostBindingTests`、`MacTerminalViewportPanningTests`、`AirTTYLocalPTYLaunchClientTests`、`TerminalSplitTreeMigrationTests`（17/17）。
   - 结果：**PASS — 111/111 全部通过，0 失败**（实测画布 `0.0pt` 高度差、`0` 行变化、`0` 次 transport resize、`220pt` 窄分屏 AX 按钮零越界零重叠 + `>= 28pt` 尺寸 + `performPress()` 真实触发、画布点击透传、同 key 碰撞隔离、带租约 owner 存档冷恢复、宿主删记录退出态、`controlState == nil` 等待态及混合分屏关闭）。
3. **静态门禁与规范检查**：
   - `./scripts/check-unwired-hooks.sh`：**PASS**（`153 scanned, 141 wired, 12 allowlisted across 815 files`）。
   - `bash scripts/check-apple-standards.sh`：**PASS**（0 failures；修改/新增 Swift 文件最大 `493` 行 `<= 500`，`App/macOS/Terminal/Views/*.swift` 最大 `303` 行 `<= 350`）。
   - `git diff --check 626f5f76`：**PASS**；`git diff --name-only 626f5f76 -- mesh/`：**空（0 文件）**。

## 审查证据
- **R1 Codex 6.3 只读对抗审查**：`docs/refactor/dispatch/SHARED-host-ui-and-floating-controls-review-codex.last.md`（`VERDICT: REJECT`，`P0: 3 | P1: 4 | P2: 3`，全部 10 项已结构化修复闭环）。
- **R2 只读对抗复审（`verifier-shared-r2` / Gemini Carbon High）**：`docs/refactor/dispatch/SHARED-host-ui-and-floating-controls-review-r2-carbon.last.md`（**`VERDICT: APPROVE`**，**`P0: 0 | P1: 0 | P2: 2`**，R1 #1–#10 全部 CLOSED）。

## 非阻断 P2 后续可选项（不阻断验收）
1. `TerminalStickyAndActionBars.swift:157-225` 的远端 `pendingLocalhostForward` 浮层后续可复用三档 `ViewThatFits(in: .horizontal)` 以适配 `220pt` 极窄分屏（当前已有 leaf `.clipped()` 保护，无画布抖动或越界）。
2. `SSHTerminalSession+StateForwarding.swift:228-241` 的远端侧栏 `statusText` 后续可与本机观察页对齐为 `"共享访客 · …"` 前缀（画布右上胶囊已准确区分等待/只读/已接管）。

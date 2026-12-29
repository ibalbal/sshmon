VERDICT: APPROVE
P0: 0 | P1: 0 | P2: 2

Reviewer: `verifier-shared-r2` (Gemini Carbon High, read-only adversarial R2 review)
Base: `626f5f76b65c1b5dcff7f068ca671eece46d41f2`

共享访客身份（`isSharedGuestSession` / `isSharedGuestWatch`）已结构化贯穿目录投影、附着与面板复用、冷恢复（本机与 Peer）、授权终止清理、窗口持久化选择与顶部自适应 Liquid Glass 浮层；旧 `topChrome` 与重复布局序列化路径已完整删除，R1 全部 10 项问题均已闭环。

## P0 Findings
无（0）。

## P1 Findings
无（0）。

## P2 Findings（非阻断改进建议）

1. **[P2] 远端 localhost 端口一键转发浮层缺少 `220pt` 极窄分屏的 `ViewThatFits` 折行分支**
   - **位置**：`App/macOS/Terminal/Views/TerminalStickyAndActionBars.swift:157-225`
   - **说明**：`MacTerminalOSC52PromptSlot`（`MacTerminalHostChrome.swift:15-43`）与 `TerminalMultilinePasteSlot`（`TerminalMultilinePasteSlot.swift:20-48`）均已提供三档 `ViewThatFits(in: .horizontal)` 自适应折行，可在 `220pt` 窄分屏（`192pt` 内容净宽）内完整排布；而 `pendingLocalhostForward` 仍保持单行 `HStack`（3 个按钮最小总宽约 `206pt`），在 `220pt` 极窄分屏触发本地端口提示时尾端按钮可能被轻度裁切（已被 leaf `.clipped()` 限制，不影响画布高度或相邻分屏）。后续可复用同款 `ViewThatFits` 折行布局。

2. **[P2] 远端 Peer 共享访客观察页在侧栏 `statusText` 副标题未与本机观察页保持文案对齐**
   - **位置**：`App/macOS/Terminal/Session/SSHTerminalSession+StateForwarding.swift:228-241`（对比 `App/macOS/Workbench/LocalPTYSession.swift:225-232`）
   - **说明**：画布右上浮层胶囊（`TerminalSessionStatusBanner.swift:61-64`）已准确区分 `正在确认控制状态…` / `只读` / `本机已接管`，但远端侧栏条目读取的 `SSHTerminalSession.statusText` 仍返回通用 `"旁观 · 只读"` / `"已连接"`（不会误报 `"本机已接管"`，仅侧栏副标题语义不如本机 `"共享访客 · …"` 明确）。

## R1 #1–#10 闭环核验清单

| R1 编号 | 核验结论 | 关键实现与证据位置 |
|---|---|---|
| **P0 #1** 同 key 断线/失败 owner pane 禁止复用为访客 | **CLOSED** | `TerminalSessionDirectory.swift:9-15,58-66` 独立分离 `Sources.tab` 与 `Sources.watchTab`；`AppModel+SessionDirectory.swift:198,205` 隔离 `pending`/`removals`；`AppModel+SessionManagement.swift:222-225,236,254` 严格校验 `paneIsSharedGuest == isSharedGuest` 且重附着禁用 confirmed control。 |
| **P0 #2** 冷恢复先判定 `.share` 归属再解析存档与租约 | **CLOSED** | `MacTerminalColdRestoreCoordinator.swift:138-156,287-315` 同时拉取本机与 manifest 引用 Peer 的 `ptySessions.list`，在 `resolveLeafIntentAndMode` 之前判定 `.share`，强制 `archive: nil` / `.observe` / `initialControlClaim: .never` / `checkpointRead: nil`，并贯穿本机、远端主窗格及跨服/同服分屏 companion 工厂（`AppModel+TerminalColdRestore.swift:168-259`、`AppModel+TerminalFeatures.swift:46-50,75-107`、`SSHTerminalSession+SplitPanes.swift:33-56`）。 |
| **P0 #3** 访客 `.terminate` 严禁进入 owner `removeSessionHistory` | **CLOSED** | `AppModel+SessionManagement.swift:159-173` 对 `.share` 仅释放当前已确认的 watch attachment 并移除 watch 显示，不触碰 `removeSessionHistory` 或 `sessionCatalog.pending[key]`。 |
| **P1 #4** 宿主列表移除访客记录后目录与中断按钮能力同步 | **CLOSED** | `TerminalSessionDirectory.swift:59-66,131` 通过 `isOrphanWatch` 保持 `[.focus, .closeDisplay]` 访客隔离投影；`canTerminateSharedGuestPane`（`AppModel+SessionManagement.swift:301-319`）与浮层 `isTerminateSharedGuestAvailable` 共享同一目录能力源，失效点击与异步失败均弹出可见 Toast（`AppModel+SessionManagement.swift:49,311-315`）。 |
| **P1 #5** 顶部自适应浮层、`220pt`/`360pt` 零重叠零溢出、零 `SIGWINCH`、点击透传 | **CLOSED** | `TerminalTopFloatingOverlayLayout`（`TerminalFloatingCapsuleChrome.swift:238-301`）在 `< 560pt` 自动转为右上垂直堆叠（安全/控制胶囊置顶，sticky 置下），`>= 560pt` 保证 `<=40%` / `<=56%` 宽度分区与中心留白；旧 `topChrome` 全量删除（0 残留）；挂载测试验证 `0.0pt` 高度变化、`0` 行变化、`0` 次 transport resize、`220pt` AX 按钮无越界无重叠及画布点击透传。 |
| **P1 #6** Manifest 先过滤临时 watch tab 再解析 `selectedTabID` | **CLOSED** | `AppModel+TerminalColdRestore.swift:276-320` 先构造过滤后的 `workbenchTabs` 与 Workspace `tabs`，再校验 `window.selectedTabID`（Workspace 选中 watch tab 时回退至存活的 `tabs.first?.tabID`）。 |
| **P1 #7** 「本机已接管」以正向 `.controller` 为唯一依据 | **CLOSED** | `SSHTerminalSession+StateForwarding.swift:120-123`、`TerminalSessionStatusBanner.swift:61-64`、`LocalPTYSession.swift:169-171,225-232`、`WorkbenchLocalTerminalPane.swift:78-81` 均要求 `controlState?.role == .controller`；`controlState == nil` 时显示 `共享访客 · 正在确认控制状态…`。 |
| **P2 #8** 多行粘贴与浮层按钮统一 `>= 28×28pt` 命中区 | **CLOSED** | 全部浮层交互按钮统一采用 `TerminalFloatingCapsuleButton` / `WorkbenchPressableStyle(minWidth: 28, minHeight: 28)`，并在挂载窗口中实测按钮尺寸达标。 |
| **P2 #9** 收敛唯一布局序列化器并删除旧重复实现 | **CLOSED** | 本机与远端统一收敛至 `MacWorkspaceLayoutManifest.TabRecord.persisting(tabID:splitTree:leaves:)`（`WorkbenchLocalTab.swift:46-79`、`AppModel+TerminalColdRestore.swift:344-363`），`persistentLayoutRecord` 旧分支已彻底移除。 |
| **P2 #10** 补齐反例与真实挂载行为测试 | **CLOSED** | `MacSharedGuestAndFloatingControlsTests.swift`（434 行）与 `MacSharedGuestAndFloatingControlsTests+Adversarial.swift`（437 行）完整覆盖同 key 碰撞、带租约存档冷恢复、宿主删记录退出态、`controlState == nil`、混合分屏关闭、`220pt` AX 几何/点击接线与 `0` resize 断言。 |

## 静态红线与 HIG 核验摘要
- **`mesh/` 改动**：`0` 个文件（`git diff --name-only 626f5f76 -- mesh/` 为空）。
- **格式与空白检查**：`git diff --check 626f5f76` 干净通过。
- **文件行数门禁**：全部 37 个修改/新增 Swift 文件最大 `493` 行（`<= 500`）；`App/macOS/Terminal/Views/*.swift` 最大 `303` 行（`<= 350`）。
- **反补丁与 Apple HIG**：无 `try?` / 空 `catch` 吞错，无新旧路径并存，无假按钮；Liquid Glass 严格限定于浮层功能层并通过 `WorkbenchGlassGroup` 容器归组，完整适配 `accessibilityReduceTransparency`、`colorSchemeContrast == .increased`、`accessibilityReduceMotion` 与深浅色对比度（`>= 5.7:1`）。

**验证边界**：全程只读审查（未修改任何仓库或 worktree 文件），逐行审阅了 `626f5f76` 基线下的全部 34 个修改文件与 3 个新增文件；按指令未重复运行 `xcodebuild` 或 `codex`（采信 coordinator 已验证的 `SSHMonAppTests` 111/111 PASS、`SSHMonKit` 25/25 PASS、`check-unwired-hooks.sh` 153/141/12 PASS 与 `check-apple-standards.sh` 0 failures）。

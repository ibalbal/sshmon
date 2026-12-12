你是 Codex，执行 AirTTY 重构任务 **P1-06 阶段二：路由徽标接真实数据 + 删除旧的通道和层级类型**。

**执行方说明**
- HEAD 为本卡的派发提交，工作区干净。不要 commit。
- 允许修改：
  - `App/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`；
  - `mesh/netd/peer_route_kind*.go`（只限下文 C 组第 1 条）；
  - `scripts/unwired-allowlist.txt` 和行数豁免表，只允许减少；
  - `docs/refactor/design/route-badge/**`（只限更新受影响的 PNG）；
  - `docs/refactor/phase-1-evidence/p1-06s2-*`；
  - `docs/refactor/cards/P1-06.progress.md`、`docs/refactor/cards/P1-06.result.md`。
- 不得修改 P1-00。
- 构建目录统一放在 `.build/p1-06s2*`，测试结束后删掉用完的 xcresult。
- 按 iOS、macOS、Go 三组拆给子代理并行执行，文件集互不重叠。

## 先读
1. `docs/refactor/cards/P1-06.progress.md` 中的「阶段二调用点清单」「阶段二接线时的空值核对」「质询」，以及「Claude 审查 P1-06 阶段一」（含用户裁定）。这份清单就是本卡的工作清单。
2. `docs/refactor/design/route-badge/route-badge.md`。
3. P1-00 中的 Q47（同一主机共用一条连接）、Q42（重连状态）、Q52。

## 统一规则
- **数据来源只有两种**：
  - 有活动会话：取会话事件中的路由；
  - Mesh 节点、没有会话：取 Q52 的对端路由；
  - 普通 SSH 主机、没有会话：不显示徽标。
  - 任何地方都不得按主机名、地址或后缀推断路由。
- **一台主机有多个会话时**：按 Q47，同一主机的所有会话共用一条连接，路由相同。主机行取该主机最近一次收到路由事件的会话的路由，不需要选择逻辑。不得为了「挑选会话」另写规则。
- **空值**：
  - 路由为空时，按来源显示「等待路由」（有会话）或「已断开」（Mesh 节点）；
  - RTT 未知（−1）时不显示数值。
  - 删除所有 `max(1, rtt)` 这类把未知显示成 1 ms 的写法。
- **详情中的「选择原因」**：路由事件和 Q52 都不含原因，没有原因时**省略这一行**，不显示「未报告」。

## A · 组件定稿（用户裁定 2026-12-12）
1. `RouteBadgeView` 从 `App/Shared/InProcess/Prototypes/` 移到正式位置，例如 `App/Shared/Route/`；原型、预览和快照宿主改为引用正式组件。
2. **「已绕过代理」改为徽标内的一个小图标**，不再在旁边单独占一段文字；详情弹窗里写全，VoiceOver 文案也要包含它。
3. **删除** iPhone Fleet 的副标题「3 routes available」。
4. 原型中的「Switch route」演示按钮，只能出现在原型和预览里，不得进入正式界面。
5. 重新导出受影响的 PNG（徽标、标题、iPhone Fleet），设计审查 Critical 和 High 必须为 0。

## B · 接线与删除（按清单逐项处理）
1. **iOS**：
   - 删除 `MobileChannelTransport`。
   - 新建会话表单需要一个「连接方式」选择（直连、跳板、Mesh 节点、Mesh 节点上的 SSH）。它是表单自己的界面状态，只在 `NewSessionSheet` 内部使用：不持久化，不跨文件传递，不提供徽标、标题等路由展示。提交时构造 `AirTTYTarget`。
   - 其他地方一律传递 `AirTTYTarget`；持久会话的判断改用目标的 `peerService == .peer` 和 `peerNodeID`。
   - 会话页、标签栏、启动列表、Live Activity 中显示路径的地方，统一用 `RouteBadgeView` 或会话路由的文字摘要。
2. **iOS Fleet**：
   - 删除 `FleetNodeConnectionTier`、`FleetNodeTierPill`、`isLANRemoteAddress`，以及 Fleet 行里单独拼接的 RTT；
   - 两种行布局都改用 `RouteBadgeView`；
   - `isMacNode` 和「这台 Mac」标识只用于识别设备，不作为路由来源，可以保留。
3. **macOS**：
   - 删除 `workbenchTier(for:)` 和 `.local` 后缀判断；
   - 会话标题、侧边栏位置行（含工作台节点行）、Fleet 列表、Mesh 节点列表都改用 `RouteBadgeView`；
   - 工作台快速启动、创建 Bot 和重连页中的 `node.tier.badgeLabel` 和 `landingSubtitle` 里的路由文字一并删除。
   - Autopilot 和 Worktree 中的 `WorkbenchNodeTier` 字段，以及 `WorkspaceNodeTier`，**不动**，留给 P4-00。为此 `WorkbenchNodeTier` 类型暂时保留；但工作台节点行和上面列出的展示位置不得再读取它。
4. **测试**：
   - 删除或改写验证主机名推断、私网判断的 Swift 测试；
   - 新增测试：有会话用会话路由；Mesh 节点没有会话用 Q52；普通 SSH 主机没有会话时隐藏徽标；路由为空时显示「等待路由」或「已断开」；RTT 未知时不显示数值；同一主机多个会话时取最近一次路由事件。

## C · 小修
1. Go `classifyPeerRoute`：链路本地地址（169.254.0.0/16、fe80::/10）也判为 `lan`，并加进决策表测试。
2. 「阶段二接线时的空值核对」中列出的三处（`FleetStore.swift:320`、`TerminalLauncherRows.swift:132`、`MeshDaemonController.swift:307–308`），随接线一起修正。

## 硬性要求
- Swift 文件不超过 500 行（豁免表只允许减少）。Swift 6 严格并发，不新增依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 由事件驱动：不得轮询、用 `sleep` 等待或计数重试，不得用 `try?` 吞掉决定结局的错误。
- 不得用改名、包一层或挪文件的方式绕过删除。`scripts/check-unwired-hooks.sh` 必须通过。

## 验收（写进 `P1-06.progress.md` 的「阶段二（Codex）」一节，并写 `P1-06.result.md`）
1. `git grep -w` 检查：
   - `MobileChannelTransport`、`FleetNodeConnectionTier`、`FleetNodeTierPill`、`isLANRemoteAddress`、`workbenchTier` 在 `App/` 和 `Packages/` 下为 0；
   - `WorkbenchNodeTier` 只允许出现在 Autopilot、Worktree 目录和类型定义中，逐条列出。
2. 逐项对照「阶段二调用点清单」，写明每一行的处理结果。
3. 实现后的截图与原型并排，放进 `docs/refactor/phase-1-evidence/route-badge/`：macOS 会话标题、侧边栏、Fleet、Mesh 节点列表，iPhone 会话页、Fleet。再做一次设计审查，Critical 和 High 必须为 0。
4. 测试：
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿；
   - `cd mesh && go vet ./... && go test ./...` 通过。
5. 质询。

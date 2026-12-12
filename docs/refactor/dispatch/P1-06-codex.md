你是 Codex，执行 AirTTY 重构任务 **P1-06 阶段一：统一路由（Go 对外只出 RouteInfo）+ 路由徽标设计与原型**。
阶段二（接线与删除旧枚举）等用户和 Claude 审批原型后另行派发。

**执行方说明**
- HEAD 为本卡的派发提交，工作区干净。不要 commit。
- 允许修改：
  - `mesh/proto/**`、`mesh/netd/**`、`mesh/conn/**`（golden）；
  - `Packages/SSHMonKit/**`（只限 Mesh 状态模型的解码）；
  - `App/**`（只限原型代码 `App/macOS/Prototypes/`、`App/iOS/Prototypes/`、快照测试，以及因模型改名而必须跟改的调用点）；
  - `docs/refactor/design/route-badge/**`；
  - `docs/refactor/phase-1-evidence/p1-06-*`；
  - `docs/refactor/cards/P1-06.progress.md`。
- 不得修改 P1-00，Q52 已由 Claude 写入。
- 构建目录统一放在 `.build/p1-06*`，测试结束后删掉用完的 xcresult。
- A、B 两组的文件集不重叠，可以拆给子代理并行执行。

## 先读
1. `docs/refactor/PLAN.md` §1.1（唯一路由模型）、§5.2 第 4 条（路由可见、网络无感）、§5.3（页面产出流程）。
2. `docs/refactor/cards/P1-06.md`（原卡：设计要求和 DoD）。
3. `docs/refactor/cards/P1-00-interface.md` §7 #5（6 种 RouteKind）和 Q52。
4. `.claude/skills/apple-design/SKILL.md`。

## A · Go：对外状态只用 RouteInfo（Q52）
1. `proto.PeerRuntimeStatus` 删除 `linkType`、`rttMillis`、`rttUpdatedAt`，改为 `route *RouteInfo`；没有可用链路时为 `null`。`remoteAddr`、`lastError` 是节点的诊断信息，照旧作为独立字段保留，**不得**塞进 `RouteInfo.Via`（`Via` 只用于跳板链）。
   - `Kind` 只能是 `lan`、`meshDirect`、`meshRelay`。
   - **是否局域网只由 Go 判定**：命中 magicsock 的 `lan` 端点，或直连地址是私网地址时，为 `lan`；其余直连为 `meshDirect`；中继为 `meshRelay`。判定只写在一个函数里，并给出决策表测试。
   - RTT 和观测时间放进 `RouteInfo.RTTms` 与 `ObservedAt`。
2. 本机端口转发状态中的 `linkType` 同样改为 `route`。
3. 节点之间的开流协议 `stream_open.go` 中的 `LinkType`：改为 `RouteKind`，或删除该字段，二选一，在进度文件里说明选择和理由。没有已发布用户，不做兼容。
4. `proto.LinkType` 不再出现在任何对外的 JSON 结构中；netd 和 magicsock 内部的路径分级可以保留为私有类型。
   - 对外符号改名为未导出，或移入 netd 内部；
   - `git grep -n "proto.LinkType\|proto.Link\(Direct\|Relay\|Disconnected\)" mesh` 只允许命中 netd 内部私有用法，并逐条列出。
5. golden 契约：
   - 更新 Go 和 Swift 两侧的状态与转发样例；
   - Swift 的 `MeshPeerRuntimeStatus` 和本机转发模型改为解码 `route: AirTTYRoute?`；
   - 删除 `MeshLinkType`。原来读取 `linkType`、`rttMillis` 的 App 调用点，改为读取 `route`，只做机械替换，不改界面。
6. Q51 不受影响：`SetPeerRTT` 等 setter 仍然按字段比较。

## B · 路由徽标设计与原型（只做原型，不接线）
按原卡第 1 步执行，并补充以下内容：

1. **数据来源只有两种**，流程说明中写清楚每个出现位置取哪一种：
   - 有活动会话：取会话的实时路由，即 `events.session(id)` 中的 `route`；
   - Mesh 节点、没有会话：取 Q52 的对端路由。

   普通 SSH 主机没有会话时**不显示徽标**，不做「预计」路由（用户 2026-12-12 裁定）。不得在 App 内按主机名、地址或后缀推断路由。

2. **原型覆盖的状态**：
   - 6 种 RouteKind；
   - 未知（有会话但还没收到路由）；
   - 断线、重连中（Q42：显示已等待时长和「立即重连」）；
   - 已绕过 TUN；
   - 切换路由时的动效（遵循「减弱动效」设置）；
   - 详情弹窗：路由链、引擎、网卡、RTT、选择这条路由的原因。

3. **出现位置**：
   - macOS：会话标题、侧边栏位置行（含工作台节点行）、Fleet 列表、Mesh 节点列表；
   - iOS：会话页、Fleet 列表。

   原型中按这些位置各给一张示意。

4. **原型就是最终组件**：`RouteBadgeView` 放在 macOS 与 iOS 共用的位置，输入为 `AirTTYRoute?` 加显示状态。审批后直接接数据，不重写。

5. **导出 PNG**：
   - 组合：macOS 与 iPhone × 浅色和深色 × 默认字号和大字号；
   - 详情弹窗另出快照；
   - 输出到 `docs/refactor/design/route-badge/`；
   - 设计审查报告写进 `route-badge.review.md`，Critical 和 High 必须为 0。

6. **阶段二会处理的旧代码**（本阶段只列清单，不删除）：
   - 逐一列出下面这些在阶段二要删除的符号和判断的每个调用点，以及要换成的数据来源：
     - `MobileChannelTransport`、`FleetNodeConnectionTier`；
     - `AppModel+Workbench.swift` 中 `workbenchTier` 的 `.local` 后缀判断（工作台节点行改用 `RouteBadgeView`）；
     - `FleetNodeTierBadge.swift` 中的私网判断。
   - **不在 P1-06 范围内**：`WorkbenchNodeTier` 在 Autopilot、Worktree 中的字段，以及 `WorkspaceNodeTier` 和它在 SQLite 中的列，随 P4-00 删除半成品时一起删除（用户 2026-12-12 裁定）。清单中只标明它们的去向，不替换数据来源。

## 硬性要求
- Swift 文件不超过 500 行，Go 文件的行数豁免只允许减少。Swift 6 严格并发，不新增依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 由事件驱动：不得轮询、用 `sleep` 等待或计数重试，不得用 `try?` 吞掉决定结局的错误。
- `scripts/check-unwired-hooks.sh` 必须通过。原型不接任何真实动作。

## 验收（写进 `docs/refactor/cards/P1-06.progress.md` 的「阶段一（Codex）」一节）
1. Q52 的 golden 变更，以及 Go 局域网判定的决策表测试输出。
2. `proto.LinkType` 的剩余用法清单（只允许 netd 内部私有用法）；`git grep -w MeshLinkType` 的结果为 0。
3. 原型 PNG 路径、流程说明路径、设计审查结果。
4. 阶段二的旧代码调用点清单和替换方案。
5. 测试：
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿；
   - `cd mesh && go vet ./... && go test ./...` 通过。
6. 质询。

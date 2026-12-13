# P3-00-interface · Agent 层接口契约

> 状态：**草案（Codex 起草，Claude 审查中），Q1–Q9 已裁定（2026-12-13），Claude 逐节复核后冻结。**
>
> Claude 审查备注（2026-12-13）：项目没有正式用户（见 memory「no released users」），附录 B8 的旧 `resume_scheduler` JSON、quota store 不做迁移，直接删除重建；冻结前逐节复核。
>
> 起草日期：2026-12-13。源码核对基线：`3d456fd`。
>
> 依据：[PLAN.md](../PLAN.md) §0.1、§1、§3.0–3.4、§4.1、§5.2 与故障验收矩阵，[TASKS.md](../TASKS.md) P3-00–P3-08，[P3-00 前置审阅](../dispatch/P3-00-discuss-codex.last.md)，[P2-00 终端契约](P2-00-interface.md)，[P2-11 握手与凭据契约](P2-11-interface.md)。
>
> 冻结后，本文是阶段 3 的 Go 接口、IPC、Agent 事件、审批 wire、Swift protocol 和跨语言 golden 的唯一接口依据。执行方不得自行增加另一套启动、审批、连接、版本协商或恢复机制。需要增补时，由 Claude 先裁定并更新契约。
>
> 本文只做契约设计与源码核对，未修改仓库、运行 CLI 或执行测试。文中的性能指标、版本支持范围和故障验收均为拟定要求，不能当作已有验收结果。

---

## 0. 裁定

### 0.1 已有裁定，直接继承

| 编号 | 裁定 | 依据 |
|---|---|---|
| A1 | claude、codex、gemini、agy、opencode 全部一等支持。首个纵向闭环使用 Claude Code。 | `PLAN.md:24–28、307–314`，`TASKS.md:59–66` |
| A2 | Go 持有 Agent 运行、审批、配额和续跑的权威状态。Swift 消费版本化接口。 | `PLAN.md:52–63、286–305` |
| A3 | 交互 PTY 与结构化进程/RPC 都经过 SessionManager。 | `PLAN.md:309–310、316–320` |
| A4 | 每项审批只有一个 `brokerNodeID`。服务端负责持久化提交、可靠投递和状态同步，最终结果由 Broker 确认。 | `PLAN.md:311` |
| A5 | 远端已有 netd、零安装 SSH、远端托管程序分别验收。远端托管程序并入 P3-03，接入 `ptyhost.Handle`，按主机可关闭。 | `P2-00-interface.md:20、728–734`，`TASKS.md:169–171` |
| A6 | 控制面继续使用 P2-11 的唯一握手、能力表和 `upgradeRequired`。不得根据字段存在与否判断能力。 | `P2-11-interface.md:11–51、53–93` |
| A7 | 禁止修改系统网络配置，禁止启动时修改用户全局或仓库中的 CLI 配置。 | `PLAN.md:28、296、317` |
| A8 | 全部实现由 agy 执行，Claude 定义接口、审查并确认通过。 | `TASKS.md:3–14` |

### 0.2 用户裁定（2026-12-13，Q1–Q9 全部按推荐）

以下正文暂按推荐项编写。若用户选择其他方案，Claude 须同步修订受影响的状态机、接口、测试与验收条件。

| 编号 | 问题与选项 | 推荐及理由 | 状态 |
|---|---|---|---|
| Q1 | 普通目录能否启动受管 Agent。① 允许，`workspaceId` 可空。② 必须先建立正式 Workspace。 | **①**。用户应能直接在任意有权限的目录启动 Agent。没有正式 Workspace 时只允许单次审批，不能创建工作区永久授权。 | **用户 2026-12-13 选推荐** |
| Q2 | 服务端不可达时，Broker 所在 Mac 能否继续本地审批。① 允许。② 一律等待服务端恢复。 | **①**。本机 Agent 在断网时仍应可用。通过已认证本地 IPC 进入同一个 Broker，恢复联网后补交终态。远端跨设备决定仍须验证有效授权。 | **用户 2026-12-13 选推荐** |
| Q3 | 零安装 SSH 是否承诺断网或 Mac 合盖后仍继续运行。① 不承诺。② 必须承诺。 | **①**。仅有 sshd 与临时反向隧道无法保证独立进程托管和审批。启动前明确提示依赖发起 Mac 和 SSH 连接。需要持续运行时使用托管模式。 | **用户 2026-12-13 选推荐** |
| Q4 | 远端托管程序是否必须在 Mac 关机后仍能接受手机审批。① 首版保证进程、回放和重新接管，独立审批要求远端具备已授权节点身份。② 所有托管程序必须具备独立审批。 | **①**。复用远端 netd 的进程管理组件。只有 SSH 通道的托管程序没有独立设备授权和服务端投递通道。完整能力仍须在已有 netd 的远端验收。 | **用户 2026-12-13 选推荐** |
| Q5 | CLI 无法保证审批桥故障时阻止执行，能否作为受管 Agent 无人值守运行。① 禁止。② 允许并提示风险。 | **①**。审批是用户授予的执行边界。无法证明拒绝、超时和桥失联时动作未执行的组合，只开放明确标注的普通交互终端。 | **用户 2026-12-13 选推荐** |
| Q6 | 「本工作区总是允许」的范围与期限。① 当前账号、Workspace 实例、引擎、具体工具及完整动作范围，持续到撤销或上下文失效。② 整类工具。③ 仅当前 Session。 | **①**。不把一次允许扩大成整类权限。工作区重建、账号切换、授权撤销、策略收紧立即重新校验。Tier C 和高风险操作只允许单次决定。 | **用户 2026-12-13 选推荐** |
| Q7 | Watch 首版审批方式。① 使用配对 iPhone 的镜像通知动作。② 恢复独立 watchOS App。 | **①**。仓库现有门禁明确禁止重新引入已移除的 watchOS 目标。首版要求真实手表完成低风险允许和拒绝，高风险转入手机查看。若镜像通知无法达到目标，再由用户裁定是否恢复独立目标。 | **用户 2026-12-13 选推荐** |
| Q8 | 锁屏允许的范围。① 经系统认证后允许低风险单次决定，高风险必须打开 App。② 所有审批均可在锁屏直接允许。 | **①**。锁屏看不到完整命令上下文，且通知不能携带敏感数据。工作区授权必须在完整审批卡中确认。 | **用户 2026-12-13 选推荐** |
| Q9 | 跨设备是否同步完整命令和绝对目录。① 服务端只存脱敏投影，原文由获授权设备向 Broker 按需读取。② 服务端持久化完整上下文。 | **①**。保留 Mac 完整审批上下文，减少命令、仓库路径及秘密进入服务端和通知的机会。无法查看必要原文时不允许高风险操作。 | **用户 2026-12-13 选推荐** |

Q7 的现状证据为 `scripts/check-apple-standards.sh:360–362、380–381、406–414`。Q8 沿用 `App/iOS/PushNotificationCoordinator.swift:61–96` 已有的普通审批和高风险审批分类。

### 0.3 全阶段不可破坏的约束

1. 一个受管 Agent 只有一个 SessionManager 启动入口。
2. 一次实际执行只有一个 `attemptId`，一次明确的启动意图只有一个 `launchRequestId`。
3. 每项审批只能由创建它的 Broker 对对应执行实例作出最终裁定。
4. 所有重要业务状态先持久化，再发布事件。
5. 允许审批、投递成功、CLI 收到决定、工具执行成功是四件不同的事。
6. 恢复原进程、恢复厂商对话、新建进程必须分别表达。
7. 登录、SSH 认证、主机信任、连接池、重连与控制权继续由 P1/P2 负责。
8. 任何一次降级都不得静默缩小用户原先要求的安全保证。
9. 服务端只使用现有 `mesh/server` 与已有 APNs 通道，不引入其他云服务。

**实现与验收**：agy 在各责任卡落实，Claude 在 P3-00 审查接口，在 P3-08 逐项复核。

---

## 1. 最小领域模型

**实现：P3-02，Go netd。审批表由 P3-04 补齐，配额与调度表由 P3-05 补齐。验收：各责任卡及 P3-08。**

### 1.1 关系

```text
Account / LocalProfile
 ├─ Location
 │   └─ Workspace
 │       └─ Session
 │           └─ ExecutionAttempt
 │               ├─ PTY binding
 │               ├─ Structured process / RPC binding
 │               ├─ AgentEvent
 │               └─ Approval
 │
 └─ Run
     └─ Task                         P4
         └─ TaskAttempt              P4
             └─ Workspace + Session + ExecutionAttempt
```

普通目录会话直接归属 Location，按 Q1 允许没有 Workspace。

### 1.2 实体与权威归属

| 实体 | 必需字段 | 生命周期与归属 |
|---|---|---|
| Owner | `ownerId`、`ownerKind` | `account` 或 `localProfile`。账号由现有身份系统提供，本地身份首次建立后持久保留。 |
| Location | `locationId`、`ownerId`、`kind`、`hostRef?`、`nodeId?` | `local / ssh / mesh`。定位信息引用已有主机或 Mesh 节点记录，不复制认证材料。 |
| Workspace | `workspaceId`、`ownerId`、`locationId`、`rootPath`、`revision`、`state`、`projectId?` | 正式 Workspace 对应可验证的 Git worktree。管理该位置的 netd 持有业务身份。 |
| Session | `sessionId`、`ownerId`、`ownerNodeId`、`locationId`、`workspaceId?`、`workingDirectory`、`agentKind`、`executionMode`、`deploymentMode`、`state`、`revision`、`currentAttemptId?`、`runId?` | 用户可重新打开的逻辑会话。由管理该会话的 netd 持有。 |
| ExecutionAttempt | `attemptId`、`sessionId`、`launchRequestId`、`executionLocationId`、`brokerNodeId`、`processGeneration`、`state`、`startedAtUnixMs?`、`endedAtUnixMs?`、`exitCode?` | 一次实际启动的 CLI 进程、RPC 实例或托管执行。结束后保留记录。 |
| Run | `runId`、`ownerId`、`coordinatorNodeId`、`state`、`createdAtUnixMs`、`revision` | 一次明确的工作目标。协调节点持有。普通交互会话可无 Run。 |
| Approval | 见 §6 | 绑定一个 ExecutionAttempt 中一次具体动作。唯一权威为 `brokerNodeId`。 |
| AgentEvent | 见 §5 | 由对应 Session 的管理节点分配序号、写入日志。 |
| ResumePlan | 见 §8 | 对已有 Session 的明确续跑计划。由运行该 Session 的 SessionManager 管理。 |

所有可变实体包含 `createdAtUnixMs`、`updatedAtUnixMs`。有并发修改的对象使用单调递增的 `revision`。

### 1.3 必须分开的身份

| 身份 | 重新附着原进程 | 原 CLI 退出后恢复对话 |
|---|---|---|
| `sessionId` | 保持 | 同一逻辑会话保持 |
| `attemptId` | 保持 | 新建 |
| `launchRequestId` | 保持 | 新建，重试同一启动请求时保持 |
| `ptySessionId` | 保持 | 新进程通常新建 |
| `shellGeneration` | 原 shell 保持 | 由 P2 托管层决定 |
| `processGeneration` | 保持 | 递增 |
| `vendorSessionRef` | 保持 | 由 Adapter 验证并恢复 |
| `runId` | 保持 | 同一工作目标可以保持 |
| `taskAttemptId` | 保持 | P4 由实际重试或重新派发语义决定 |

另有 P1 connection session ID、`TerminalSessionCore.id`、SwiftUI 标签页 ID、Bot ID 和设备 ID，均不属于上表中的 Agent 执行身份。

**现状冲突**：`App/macOS/Workbench/Bots/WorkbenchBotStore+Execution.swift:110、139–146、217、239` 分别使用终端会话、Swift 临时 Run、厂商恢复引用及 Bot ID。`App/macOS/Workbench/WorkbenchBrokerCoordinator.swift:171、189、212–221` 还把任意字符串转换为 UUID。上述转换不得进入新模型。

### 1.4 ID 规则

- 新生成的 AirTTY 业务 ID 使用小写、有连字符的 UUID v4。复用 `mesh/go.mod:8` 已有 UUID 依赖。
- 现有账号 ID、节点 ID、主机 ID、PTY ID 原样使用。禁止截断或重新哈希成另一个业务身份。
- JSON 延续现有 `sessionId`、`workspaceId`、`brokerNodeId` 拼写。Go/Swift 内部使用 `SessionID`、`workspaceID` 等语言惯例。
- 厂商会话引用、RPC ID、工具调用 ID 视为不透明值。只由 Adapter 解析，设定长度上限并拒绝控制字符。
- `vendorSessionRef` 仅保存在执行节点受保护的内部记录，公开 Session 返回 `canResume` 与 `resumeUnavailableReason`。
- 不使用路径哈希、PID、当前时间、标签页 UUID 或厂商 ID 生成审批身份。
- 所有查询和唯一性检查必须包含身份边界。即使 ID 全局唯一，也不能省略账号归属验证。

现有 `mesh/connsvc/tickets.go:25–36` 已使用随机 UUID。`mesh/worktree/manager.go:208–212、228` 的短路径哈希可继续作为内部 worktree 定位信息，不能作为永久 Workspace 身份。服务端字段长度见 `mesh/server/handlers_inbox.go:245–256`。

### 1.5 Workspace 与普通目录

1. 提供 `workspaceId` 时，由管理节点读取记录，验证账号、Location、根目录及生命周期。
2. `workingDirectory` 必须由执行位置验证，处理符号链接、路径规范化及工作区边界。
3. 不提供 Workspace 时，必须提供有效工作目录。此时审批只允许 `once`。
4. 目录改名不自动改变 Workspace 身份。目录删除后在同一路径新建 worktree 必须分配新身份。
5. 当前 Workspace 失效、归属变化或被替换时，旧授权失效。无法验证时暂停自动授权。
6. 不由 Agent 启动隐式创建 Git worktree、分支或 Project。

### 1.6 状态机

```text
Session

created → active ⇄ suspended → ended
    │         │          │
    └─────────┴──────────┴──→ failed
```

`ended` 表示明确结束。`failed` 表示当前执行失败，只有具备明确恢复条件时才允许显式 Resume。

```text
ExecutionAttempt

starting → running ⇄ waitingApproval
    │          │          │
    │          ├──→ stopping ──→ exited
    │          ├──→ exited
    │          ├──→ failed
    └──────────┴──────────┴──→ lost
```

- `waitingApproval` 由未决审批集合派生。并发两个工具时，解决一项不能解除另一项等待。
- `suspended` 必须有 `suspensionReason`，至少包括 `quotaExhausted`、`authRequired`、`manual`、`executionUnknown`。
- `lost` 表示无法证明原执行状态，不等于已退出。
- 连接暂时中断属于正交的连接状态，不直接把 Session 改成失败。
- `Run.state` 在 P3 支持 `pending / running / waiting / completed / failed / cancelled`。有未确认执行时不能宣告成功。
- 一个 Session 同时最多一个可能产生业务副作用的活跃 Attempt。旧 Attempt 为 `lost` 时禁止自动启动替代进程。

**验收**：P3-02 覆盖创建、附着、退出、停止、失联与崩溃恢复竞态。P3-05 覆盖暂停和续跑。P3-08 检查无跨会话输入、无迟到审批复活。

### 1.7 持久化位置

netd 在现有受保护的 `StateDir` 下建立阶段 3 SQLite 数据库，建议文件名 `airtty.db`。复用 `mesh/go.mod:10–11` 已有 SQLite 依赖和 `mesh/netd/daemon_startup.go:76–81` 的安全目录。

| 数据 | 权威存储 | 服务端职责 |
|---|---|---|
| Workspace、Session、ExecutionAttempt | 管理 netd SQLite | 经授权的脱敏索引 |
| Run | 协调 netd SQLite | 必要的投递信息 |
| 审批及最终决定 | Broker 所在 netd SQLite | 脱敏投影、提交、命令、回执 |
| Agent 日志与快照 | 管理 netd SQLite | 仅跨设备需要的脱敏事件 |
| PTY 输出与偏移 | 既有 `ptyhost` 与 P2 存档 | 不新增同步 |
| 厂商恢复引用 | 执行节点受保护存储 | 不同步 |
| 配额与续跑计划 | 管理 netd SQLite | 默认不同步原始来源 |
| 手机未确认的决定 | iOS 受保护本地待发送记录 | 接收后可靠持久化 |

最少逻辑表：

```text
workspaces
agent_sessions
execution_attempts
runs
launch_requests
agent_events
approval_requests
approval_submissions
approval_receipts
workspace_grants
delivery_outbox
quota_snapshots
resume_plans
```

表名可由执行方按现有数据库惯例调整，以下约束不可调整：

- `UNIQUE(owner_id, session_id, seq)`
- `UNIQUE(event_id)`
- `UNIQUE(owner_id, launch_request_id)`
- `UNIQUE(owner_id, submission_id)`
- 每个 `approval_id` 最多一个最终回执。
- 同一 Session 的活跃执行必须有数据库约束或等效的事务互斥。
- 状态变更、业务事件、必要的 outbox 同一事务提交。
- 版本化迁移必须可重复执行。迁移失败时保持旧数据可恢复，禁止以删除数据库作为正常恢复手段。
- 不把原始 credential、hook token、环境变量、完整命令正文或厂商原始消息写入通用事件表。
- 账号切换立即关闭旧订阅、清除内存投影并切换存储命名空间。禁止把本地匿名身份自动合并到登录账号。

### 1.8 P4-01 边界

P3 提前冻结 Workspace、Session、Run 和 ExecutionAttempt 身份。

P4-01 在同一数据库迁移链上增加 Project、Bot、Automation、Task、TaskAttempt、工作树事务及编排决策门。

一个 TaskAttempt 可以关联多次 ExecutionAttempt，例如同一任务因配额暂停后恢复。重新派发到另一机器、新一轮任务重试、同题竞赛的多个候选必须有独立 TaskAttempt。

P3 不实现 DAG、长期 Bot 调度、Git worktree 创建、PR、CI 或编排页面。

以下现有模块在 P4-01 给出迁移方案前不整体删除：

- `mesh/worktree/manager.go:54–87`
- `mesh/dispatch/dag.go:148–169、208–226、239–262`
- `mesh/server/orchestration_models.go:27–65`
- `Packages/SSHMonKit/Sources/SSHMonPersistence/WorkspaceStore/WorkspaceStoreModels.swift:57、122、165、240`
- `Packages/SSHMonKit/Sources/SSHMonCore/Bot/WorkbenchBotPersistence.swift:40`

---

## 2. 五引擎能力矩阵

**实现：P3-01 负责统一 Catalog、能力探测和 Claude Code。P3-01b 负责其余四个引擎。P3-05 负责配额与恢复能力最终验证。验收：P3-08。**

### 2.1 版本证据与支持范围

当前版本证据来自 `docs/refactor/phase-0-evidence/cli-help/`，各引擎文件第 4–6 行。

| 引擎 | Manifest 声明最低版本 | 已采集版本 | P3 首轮验证区间 | 当前证据边界 |
|---|---:|---:|---|---|
| Claude Code | 2.1.0 | 2.1.337 | `[2.1.337, 2.1.337]` | PLAN 已记录本机版本，完整审批仍待实测 |
| Codex | 0.169.0 | 0.169.0 | `[0.169.0, 0.169.0]` | 已采集 exec 参数，RPC 与审批仍待实测 |
| Gemini CLI | 0.60.0 | 0.68.0 | `[0.68.0, 0.68.0]` | 已采集参数，存在重复确认和超时风险 |
| agy | 1.5.0 | 1.5.26 | `[1.5.26, 1.5.26]` | 已有 help，仍须补充真实运行验证 |
| OpenCode | 1.0.0 | 1.18.15 | `[1.18.15, 1.18.15]` | 已有 help，仍须补充真实运行验证 |

Manifest 证据为 `mesh/agent/adapters/{claude,codex,gemini,agy,opencode}/manifest.json:6–19`。

表中区间是首轮验证目标。只有相应模式经过真实进程测试，才能登记进 `verifiedRanges`。不得把一个已验证版本扩展成整个 minor 或所有更高版本。

每项能力独立记录验证范围。版本满足最低要求只说明可以继续探测。

### 2.2 按维度声明的能力矩阵

下表描述目标路径。标有「待验」的部分在取得证据前返回 `unknown`。

| 引擎 | 交互 PTY | Headless / RPC | Hook 或权限入口 | 阻塞审批 | 结构化事件 | 恢复引用 | 配额来源 |
|---|---|---|---|---|---|---|---|
| Claude Code | `claude` + 临时 `--settings` | `-p --verbose --output-format stream-json` | `PreToolUse`、必要时关联 `PermissionRequest` | 命令桥优先，真实失败关闭待验 | Hook + NDJSON | 明确 `session_id`，`--resume <id>` | Hook/statusLine、结构化 usage、限额提示 |
| Codex | `codex` + 已验证的会话级配置 | `exec --json`；优先验证 `app-server` 双向 RPC | `PreToolUse`、`PermissionRequest`、RPC approval | PTY 与 RPC 分别验证 | exec JSONL、app-server JSON-RPC | `resume <id>`、`exec resume`、thread 引用 | 对应 CLI profile 的 sessions JSONL |
| Gemini CLI | `gemini` + 临时 settings | `--output-format stream-json`、`--acp` | `BeforeTool`、ACP permission | Hook 拒绝与二次确认分开验证 | NDJSON、ACP | `--resume` 或明确 session file，精确恢复待验 | 结构化来源待验，终端提示 |
| agy | `agy` + 会话级 `--settings`，隔离能力待验 | `-p --output-format stream-json`、`agy acp` | `PreToolUse` 或 ACP permission | 两种方式分别验证 | NDJSON、ACP | `--conversation <id>` / `--resume <id>` 待验 | `agy usage` 输出探测、结构化流、终端提示 |
| OpenCode | `opencode` + 受保护的 loopback server | `run --format json`、ACP 或 HTTP API | `permission.asked` + reply API | 待验证许可请求、回复和失联行为 | JSON、HTTP SSE、ACP | `--session <id>` | 引擎或供应商可验证来源，终端提示 |

不得把结构化输出能力等同于阻塞审批能力，也不得把恢复对话能力等同于恢复原进程。

### 2.3 逐引擎必须解决的差异

#### Claude Code

源码证据：

- `mesh/agent/adapters/claude/adapter.go:344–398` 生成原生 HTTP hook 或命令桥配置。
- `mesh/netd/agent_broker_control.go:127–134` 当前 listener 只注册 `/v1/events` 和 `/v1/approvals/wait`。
- `mesh/cmd/airtty-hook-bridge/adapter_dispatch.go:105–138` 将显式 `PreToolUse` 识别为阻塞请求，但 `turn.working` 下的同名 hook 会被识别为普通事件。
- `mesh/agent/adapters/claude/adapter.go:554–567、786–838` 已有审批构造与决定翻译。
- `mesh/agent/adapters/claude/manifest.json:9–19` 当前声明超时 `fail_open`。
- `mesh/agent/transport/claude_stream.go:15–30、47–51、371–398` 当前解析器有意忽略厂商会话引用和部分 usage，属于只读事件来源。

P3-01 必须：

1. 首先打通实际发行包中的 `airtty-hook-bridge` 命令路径。
2. 对交互与 headless 显式配置阻塞式 `PreToolUse`，禁止使用普通事件的短超时。
3. 对 `PermissionRequest` 与 `PreToolUse` 关联去重，同一工具调用最多生成一张审批卡。
4. 从真实初始化或结果记录提取明确厂商会话引用。
5. 补齐增量 NDJSON、未知观察事件和 usage 的处理。
6. 验证拒绝、超时、桥进程退出、Broker 不可用、无效响应和用户已有宽松权限配置。
7. 只有实际工具未执行的证据才能证明失败关闭。

原生 HTTP 路径只有在 P3-03 实现对应翻译 handler 并验证失败语义后，才可在零安装模式使用。

#### Codex

`mesh/agent/adapters/codex/adapter.go:396–405` 已记录会话 hook 信任、超时行为和权限响应差异。

`mesh/agent/transport/codex_rpc.go:94–131、272–329` 已有 RPC 解析和决定构造。

P3-01b 必须：

- 分开处理 `exec --json` 与 app-server JSON-RPC。
- 驱动 initialize、thread、turn、取消与请求关联。
- 不绕过 hook 信任，不替用户修改持久信任设置。
- 验证 CLI 版本是否真正执行失败关闭配置。
- 禁止将 AirTTY 的精确 Workspace 授权无条件转换为 `acceptForSession`。目前映射见 `codex_rpc.go:103–110`。

#### Gemini CLI

`mesh/agent/adapters/gemini/adapter.go:13–48` 已记录毫秒超时、临时系统设置、默认权限模式可能二次确认等差异。

`docs/refactor/phase-0-evidence/cli-help/gemini.txt:35–52` 中的 `--resume` 支持最近会话或索引。`--session-id` 用于创建新会话。

P3-01b 必须：

- 统一内部使用时长类型，由 Adapter 唯一负责转换毫秒。
- 分别验证允许、拒绝和是否还会出现 CLI 本地确认。
- 无法证明精确恢复时令 `resumeByExactID = unsupported`。
- 禁止自动注入放开全部权限的参数来消除重复确认。

#### agy

`mesh/agent/adapters/agy/adapter.go:256–261、382–423、777、1373` 的现有隔离方式会创建仓库插件目录并修改 Git exclude。

`docs/refactor/phase-0-evidence/cli-help/agy.txt:15、26–38、55` 已有会话级 `--settings`、恢复及 usage 参数。

P3-01b 必须删除写入用户仓库的配置安装路径，优先实测会话级 settings 和 ACP。若当前版本无法隔离，按 §2.5 降级。不得以「退出时恢复」为理由继续修改用户仓库。

#### OpenCode

`mesh/agent/adapters/opencode/adapter.go:302、488、550` 与 `sse_client.go:121、198、372、612、694` 已有 loopback 校验、事件接收、权限回复和路径探测。

P3-01b 必须：

- 复用该 SSE 与 reply 实现。
- 每个执行实例独立授权，避免其他本机进程控制会话。
- 分开验证 `run --format json`、ACP、HTTP SSE。
- 未确认权限通道绑定到目标 Session 前，禁止宣告受管审批可用。

### 2.4 能力类型与探测

每条能力返回：

```text
CapabilityResult
  state             supported | unsupported | unknown
  reasonCode?
  verifiedRanges[]  {minVersion, maxVersion}
  evidence          manifest | help | runtimeProbe | verifiedFixture
  checkedAtUnixMs
```

冻结能力维度：

```text
interactivePTY
headlessStream
bidirectionalRPC
isolatedHooks
structuredEvents
blockingApproval
explicitDeny
failClosedOnBridgeFailure
singlePromptApproval
workspaceGrant
resumeByExactID
reattachLiveProcess
quotaWindows
quotaResetTime
quotaLimitDetection
```

`Discover` 还必须独立返回：

```text
installed           true | false
binaryPath?
version?
loginState          signedIn | signedOut | unknown
loginReason?
selectedTier        adapter_l1 | adapter_l2 | probe_l3
availableModes[]
capabilities
quotaSourceKinds[]
```

以下四项独立判断：

- 已安装。
- 已登录。
- 可以运行指定模式。
- 可以提供指定审批保证。

探测规则：

1. 在实际执行位置运行 `--version`、`--help` 及必要的子命令 help。
2. 登录状态由 CLI 提供的状态接口或可信配置元数据判断。仅存在配置目录时返回 `unknown`。
3. 只读探测不启动 Agent 工作轮次、不产生付费请求、不修改用户设置。
4. 缓存键至少包含 `ownerId + locationId + agentKind + executableFingerprint + version + executionMode + credentialProfileId`。
5. CLI 路径、版本、登录身份、模式、临时配置能力变化后使缓存失效。
6. 并发探测使用已有受限 runner 和超时。单引擎失败不阻塞其他引擎返回。
7. 普通版本探测沿用 `mesh/agent/transport/catalog.go:14–16` 的 2.5 秒上限。需要额外认证或远端拨号时使用 P1 的时限和提示机制。
8. 能力声明必须有运行时证据。Manifest 声明只能作为候选。
9. UI 展示所有五个引擎。未安装、未登录、不可验证、受管能力不足分别显示原因。

### 2.5 降级规则

| 条件 | 处理 |
|---|---|
| 未安装 | 返回 `engineNotInstalled`，不创建进程 |
| 已安装但未登录 | 返回 `engineLoginRequired`，保留目标位置和工作目录 |
| 版本不在对应能力验证范围 | 尝试只读能力探测，未取得运行证据的高风险能力保持不可用 |
| 交互运行缺少受管能力 | 允许用户明确选择「普通终端」，不注入受管身份，不显示受管审批保证 |
| 只支持结构化观察 | 可显示只读时间线，不提供审批按钮 |
| 无法阻塞、拒绝或保证桥故障时停止动作 | 禁止受管无人值守运行 |
| CLI 允许后仍需本地确认 | `singlePromptApproval = unsupported`，明确提示不可独立手机接管 |
| 不支持精确恢复 | 禁止自动恢复原对话，允许用户明确创建新会话 |
| 配额不可读取 | 显示「额度未知」，禁止构造剩余百分比或自动重置时间 |
| 控制面版本或必需能力缺失 | P2-11 `upgradeRequired`，不进入 CLI 降级路径 |

`mesh/agent/adapter.go:286–329、494–519` 的 `SelectFallbackTier`、`Registry.SelectTier` 继续使用。

L1、L2、L3 表示集成层级。业务调用必须另外检查请求要求的最小能力，不能因自动降为 L2/L3 就继续启动无人值守任务。

---

## 3. Adapter Go 接口

**实现：P3-01、P3-01b。共享类型由 P3-00 冻结。验收：对应引擎卡、P3-08。**

### 3.1 唯一 Catalog

复用现有：

- `mesh/agent/adapter.go:353–399` 的 Registry。
- `mesh/agent/adapters/builtins.go:17–66` 的五引擎注册。
- `mesh/agent/manifest.go:56–61、93–102` 的描述符及能力声明。
- `mesh/agent/path_resolver.go:47–67` 的 PATH 增强和二进制查找。
- `mesh/agent/path_resolver_shell.go:76–109` 的受限登录 shell 探测。

`mesh/agent/transport/catalog.go:41–92、117–172` 当前独立维护 transport 清单及版本探测。迁移后由 Registry 的 Manifest 派生 transport 信息，删除重复引擎清单与第二次独立探测。

固定展示顺序：

```text
claude → codex → gemini → agy → opencode
```

`auto` 可以作为选择策略输入，不能作为实际 `agentKind` 写入执行记录。

### 3.2 接口

以下沿用已有 `AgentAdapter` 类型名，在原接口上扩展。`Adapter` 为本文简称，不建立两个生产接口。

```go
type AgentAdapter interface {
    Manifest() AdapterManifest

    Probe(
        ctx context.Context,
        runner CommandRunner,
    ) ProbeResult

    Discover(
        ctx context.Context,
        target AirTTYAgentTarget,
        runner CommandRunner,
    ) (AirTTYAgentDiscovery, error)

    PrepareSession(
        spec SessionLaunchSpec,
    ) (SessionLaunchPatch, error)

    LaunchInteractive(
        spec AirTTYAgentLaunchSpec,
        patch SessionLaunchPatch,
    ) (AirTTYAgentLaunchPlan, error)

    LaunchHeadless(
        spec AirTTYAgentLaunchSpec,
        patch SessionLaunchPatch,
    ) (AirTTYAgentLaunchPlan, error)

    ParseStream(
        line []byte,
        ctx AirTTYAgentEventContext,
    ) (AirTTYAgentTranslation, error)

    TranslateInbound(
        raw []byte,
        kind InboundKind,
    ) (*proto.AgentEvent, error)

    TranslateDecision(
        envelope proto.ApprovalEnvelope,
        decision proto.ApprovalDecision,
    ) (body []byte, statusOrExit int, err error)

    ApprovalModeArgs(
        mode ApprovalMode,
        executionMode AirTTYAgentExecutionMode,
    ) ([]string, error)

    PrepareResume(
        spec AirTTYAgentResumeSpec,
    ) (AirTTYAgentLaunchSpec, error)

    ReadQuota(
        ctx context.Context,
        target AirTTYAgentTarget,
        runner CommandRunner,
    ) (AirTTYAgentQuotaResult, error)
}
```

已有接口证据为 `mesh/agent/adapter.go:167–176`。已有 `Probe`、`PrepareSession`、`TranslateInbound`、`TranslateDecision` 保留语义并收紧校验。

`PrepareSession` 为唯一临时配置准备入口。`LaunchInteractive` 和 `LaunchHeadless` 接收已准备好的 patch，不再次生成临时文件或重复添加参数。

### 3.3 输入输出

```text
AirTTYAgentTarget
  ownerId
  locationId
  deploymentMode
  executionMode
  credentialProfileId
  workingDirectory
  workspaceId?
  executableFingerprint?

AirTTYAgentLaunchSpec
  sessionId
  attemptId
  runId?
  launchRequestId
  target
  agentKind
  approvalMode
  resolvedExecutable
  transport
  initialPrompt?
  vendorSessionRef?
  processGeneration

AirTTYAgentLaunchPlan                 Go 内部，不可直接序列化
  executionMode
  transport
  executable
  argv[]
  env
  workingDirectory
  stdinMode
  hookBinding?
  cleanup

AirTTYAgentEventContext
  sessionId
  attemptId
  workspaceId?
  runId?
  agentKind
  processGeneration
  observedAtUnixMs

AirTTYAgentTranslation
  events[]
  entries[]
  approvalCandidate?
  replyContext?
  vendorSessionRef?
  quotaObservation?
```

`SessionLaunchSpec` 在已有字段之外补充 `attemptId`、`brokerNodeId`、`processGeneration` 和执行模式。保留现有字段的内部用途。

`SessionLaunchPatch` 继续复用 `Env`、`PreArgs`、`PostArgs`、`TempPaths`、`Tier`、`Cleanup`、`ValidateNoProxyMutation`、`ComposeCleanup`。见 `mesh/agent/adapter.go:99–165`。

### 3.4 职责边界

Adapter 负责：

- 厂商配置、参数和权限模式映射。
- 真实协议解析与回复翻译。
- 厂商会话引用提取及验证。
- 厂商配额来源读取。
- 声明当前组合的能力限制。

SessionManager 负责：

- 所有权、身份、执行生命周期、启动幂等。
- 调用 Registry、Adapter、Broker、执行宿主。
- 正式事件分配和持久化。
- 清理临时资源、进程回收、取消、重启对账。

Adapter 不直接启动独立的后台进程，不创建正式 Session、Run 或 Approval 身份，不自行向服务端发送事件。

### 3.5 transport 复用与依赖方向

`mesh/agent/transport` 已依赖 `mesh/agent`，见 `transport/catalog.go:10`、`transport/transcript.go:26–27`。

因此：

```text
mesh/proto
    ↑
mesh/agent
    ↑
mesh/agent/transport
    ↑
mesh/agent/adapters/<engine>
    ↑
mesh/agent/adapters
    ↑
mesh/netd
```

- 公共 wire DTO 放在 `mesh/proto`。
- Adapter 的内部执行类型放在 `mesh/agent`。
- 具体引擎 Adapter 可以调用 `transport` 解析器。
- `mesh/agent` 不反向 import `mesh/agent/transport`。
- `transport.TranslationResult`、`SessionContext` 的公共部分提取至低层类型或作内部适配，不复制一套同义 DTO。

复用：

| 能力 | 现有实现 |
|---|---|
| Claude NDJSON | `mesh/agent/transport/claude_stream.go:47–51` |
| Codex RPC | `mesh/agent/transport/codex_rpc.go:94、131` |
| ACP | `mesh/agent/transport/acp.go:111、146、174、234` |
| 统一 transcript | `mesh/agent/transport/transcript.go:120–187、227–236、281、310` |
| OpenCode SSE | `mesh/agent/adapters/opencode/sse_client.go:372、612` |

运行时必须逐行处理输入。复用 `transport/transcript.go:30–45` 的单行 1 MiB、正文 4 KiB、标题 256 B 和 transcript 单会话 500 条上限。整流收集函数只用于受限测试或离线样本。

### 3.6 配置隔离与清理

- 临时目录权限 `0700`，临时配置文件权限 `0600`，Windows 使用等价的仅当前用户访问权限。
- 配置只作用于该 Attempt。
- 不写用户仓库、Git exclude、全局 settings 或 shell 初始化文件。
- 不改变系统路由、DNS、代理、防火墙，不覆盖已有代理环境变量。
- `AIRTTY_HOOK_TOKEN` 每个 Attempt 独立生成，只交给该进程所需的 hook 通道。
- Hook token 不得具有读取其他会话、列出审批、提交决定、控制 PTY 的权限。
- 不经 Swift 返回原始 hook 环境、token 或审批令牌。
- 启动准备失败、启动取消、运行结束、进程退出、宿主重启均有清理路径。
- 临时资源使用自身归属记录清理，不能根据用户提供的任意路径递归删除。
- 清理动作幂等。未清理成功的记录在下次启动时重新检查。

---

## 4. SessionManager API

**实现：P3-02 本机执行与 EventBus，P3-03 远端执行，P3-05 Resume，P3-06a Swift 客户端。验收：对应卡及 P3-08。**

### 4.1 Go 接口

```go
type AirTTYSessionManager interface {
    Discover(context.Context, AirTTYDiscoverRequest) (
        AirTTYDiscoverResponse, error,
    )

    Create(context.Context, AirTTYCreateSessionRequest) (
        AirTTYSessionSnapshot, error,
    )

    List(context.Context, AirTTYListSessionsRequest) (
        AirTTYListSessionsResponse, error,
    )

    Get(context.Context, AirTTYSessionRef) (
        AirTTYSessionSnapshot, error,
    )

    Attach(context.Context, AirTTYAttachRequest) (
        AirTTYAttachment, error,
    )

    Detach(context.Context, AirTTYDetachRequest) error

    Send(context.Context, AirTTYSendRequest) (
        AirTTYSendReceipt, error,
    )

    CancelTurn(context.Context, AirTTYCancelTurnRequest) error

    Stop(context.Context, AirTTYStopRequest) (
        AirTTYSessionSnapshot, error,
    )

    Resume(context.Context, AirTTYResumeRequest) (
        AirTTYSessionSnapshot, error,
    )

    Reconcile(context.Context) error
}
```

`Reconcile` 为 netd 内部接口。不得在 App 中实现一次独立的进程对账。

### 4.2 IPC 路由

统一前缀 `/v1/agent`。本表所有路由遵守 §5.5。

| 方法与路径 | 请求 | 成功响应 | 责任卡 |
|---|---|---|---|
| `POST /discover` | `DiscoverRequest` | 200 `DiscoverResponse` | 01、01b |
| `GET /transports` | 无 body | 200 Catalog 的 transport 投影 | 01、02 |
| `POST /sessions` | `CreateSessionRequest` | 201 新建，200 幂等重取 | 02 |
| `GET /sessions` | 过滤、游标、limit | 200 `ListSessionsResponse` | 02 |
| `GET /sessions/{id}` | 无 body | 200 `SessionSnapshot` | 02 |
| `POST /sessions/{id}/attach` | `AttachRequest` | 200 `Attachment` | 02、03 |
| `POST /sessions/{id}/detach` | `DetachRequest` | 204 | 02 |
| `POST /sessions/{id}/send` | `SendRequest` | 200 `SendReceipt` | 02 |
| `POST /sessions/{id}/cancel-turn` | `CancelTurnRequest` | 202 | 02 |
| `POST /sessions/{id}/stop` | `StopRequest` | 200 或 202 `SessionSnapshot` | 02 |
| `POST /sessions/{id}/resume` | `ResumeRequest` | 201 或 200 `SessionSnapshot` | 02、05 |
| `GET /sessions/{id}/transcript` | `sinceSeq?`、`limit?` | 200 `TranscriptSlice` | 02 |
| `GET /events` | SSE，见 §5 | 200 `text/event-stream` | 02 |
| `GET /status` | 无 body | 200 `AgentRuntimeStatus` | 02 |
| `GET /audit` | 过滤、游标、limit | 200 脱敏审计记录 | 04 |
| `GET /approvals/{id}` | 无 body | 200 当前审批与授权范围内的详情 | 04 |
| `POST /approvals/resolve` | `DecisionSubmission` | 200 最终回执或 202 已提交 | 04 |
| `GET /workspaces/{id}/grants` | 无 body | 200 当前授权列表 | 04 |
| `DELETE /workspaces/{id}/grants/{grantId}` | 无 body | 204 | 04 |
| `GET /quotas` | 身份范围内过滤 | 200 `QuotasResponse` | 05 |

保留现有自治设置和续跑计划管理路由，语义见 §8。

`GET /v1/conn/agents` 是 SSH agent socket 查询，见 `mesh/connsvc/http_maint.go:97–101`。不得挪作 Agent CLI 发现接口。

现有 `/v1/agent/events` 的 JSON 轮询由同一路由的 SSE 替换。禁止长期保留两种响应方式。

### 4.3 Create

```json
{
  "clientRequestId": "96fa24ab-fcc2-417a-875f-c532ec76a8b0",
  "locationId": "a5108175-839f-4baa-9f95-75adf04368bb",
  "workspaceId": "01266c18-e6bf-4cb9-b5f7-09c77372539c",
  "workingDirectory": "/work/project",
  "agentKind": "claude",
  "executionMode": "interactive",
  "deploymentMode": "local",
  "approvalMode": "balanced",
  "requiredCapabilities": [
    "blockingApproval",
    "explicitDeny",
    "failClosedOnBridgeFailure"
  ]
}
```

| 字段 | 规则 |
|---|---|
| `clientRequestId` | 必填，由调用方为一次用户意图产生，重试不变 |
| `locationId` | 必填，使用已有位置引用 |
| `workspaceId` | 按 Q1 可选 |
| `workingDirectory` | 无 Workspace 时必填，有 Workspace 时默认根目录 |
| `agentKind` | 选择明确引擎，或请求 `auto` 由 Go 决定实际引擎 |
| `executionMode` | `interactive / headless` |
| `deploymentMode` | `local / peerNetd / ssh / sshHosted` |
| `approvalMode` | `balanced / strict / autonomous`，默认继承 Go 策略 |
| `requiredCapabilities` | 调用方追加的要求，不能削弱 Go 强制要求 |
| `initialPrompt` | headless 可提供，当次业务输入，禁止进入诊断和通用事件 |
| `runId` | 引用已有授权 Run，或由 Go 为独立工作目标创建 |
| `credentialProfileId` | 可选的 CLI 账号配置引用，不含秘密 |

禁止从 Create 直接传入 `ownerId`、`brokerNodeId`、`attemptId`、任意 `argv`、`env`、shell 脚本、hook token、SSH 密码或私钥。

执行顺序：

```text
校验账号、位置、工作目录与权限
 → 检查控制面及执行模式能力
 → 检查 clientRequestId
 → Discover / Registry.SelectTier
 → 校验要求的最小能力
 → 事务写入 Session、Attempt、启动意图
 → 分配 Attempt 专属 hook 授权
 → PrepareSession
 → LaunchInteractive 或 LaunchHeadless
 → 执行宿主启动或取回同一实例
 → 持久化实际进程绑定
 → 发布 attempt.started
```

返回 `starting` 时只表示持久化启动意图已建立。UI 必须等到实际进程就绪才显示「运行中」。

### 4.4 幂等启动

```text
LaunchRequest
  launchRequestId
  clientRequestId
  ownerId
  operation            create | resume
  specDigest
  sessionId
  attemptId
  state                prepared | starting | running |
                       failed | unknown
  hostBinding?
  createdAtUnixMs
  updatedAtUnixMs
```

1. 对同一账号、操作和 `clientRequestId` 建立唯一约束。
2. 同一请求 ID、同一规范化参数重复调用，返回原身份和当前结果。
3. 同一请求 ID、不同参数返回 `idempotencyConflict`。
4. 并发相同请求由同一启动记录合并。
5. 启动前落盘 `launchRequestId` 和预分配宿主绑定。
6. 执行宿主按同一 `launchRequestId` 返回已有实例或完成一次启动。
7. 进程启动成功后、数据库尚未记录成功时发生崩溃，恢复时先查询原宿主。
8. 能证明未启动时才可继续执行同一启动意图。
9. 无法证明是否已启动时进入 `unknown`，禁止以新 ID 自动重试。
10. 已停止或已失败的旧请求重放不得创建新执行。

`mesh/ptyhost/create.go:25–118、152–209` 的 `GetOrCreate` 可作为 PTY 宿主复用基础，但内存查找本身不足以提供跨崩溃幂等。

不能声称普通操作系统进程创建和 SQLite 提交具有跨系统原子性。验收标准为不重复启动，并且无法确认的状态可见、可对账。

### 4.5 交互 PTY

复用 P2 的：

- `ptyhost.Host`、`ptyhost.Handle`。
- `/v1/conn/ticket`、`/v1/conn/stream/pty`。
- `ptySessionId`、`shellGeneration`、回放偏移、控制权与多端附着。

证据为 `mesh/connsvc/stream_pty_hosted.go:141–195`、`mesh/proto/pty_info.go:10–28`、`mesh/ptyhost/route.go:17–39`。

SessionManager 在 Go 内部按 Adapter 的计划创建 PTY，返回 `ptySessionId` 和受管 Session 绑定。Swift 使用已有恢复接口附着该 PTY，不能据此再次启动 CLI。

新增 labels 仅作展示和关联：

```text
airtty.agentSessionId
airtty.attemptId
airtty.workspaceId
airtty.agentKind
```

禁止把 labels 作为权限依据。保留 P2 的 `airtty.sessionId` 对 `TerminalSessionCore.id` 的原有含义。

对于受管 Session：

- 原 PTY 不存在时，不自动向新 shell 重发旧 CLI 命令。
- 若 P2 恢复流程建立了替代普通终端，该终端不继承原 Agent Attempt、审批或自动输入。
- 收到 `shellReplaced` 时，原执行必须重新核验。无法证明仍为原进程时，终止旧审批并隔离旧输入。
- 用户在普通 shell 手动输入 CLI 命令不自动成为受管会话。

### 4.6 Headless 与 RPC

执行宿主使用独立进程组、受限 stdio、明确的 stderr 排空和退出回收。

复用 `mesh/connsvc/remote_process.go:13–25、48–83` 的进程抽象、连接池及远端通道能力。

不得直接把长期 headless 任务实现成一次已有的普通 exec 请求。现有 exec 存在超时与累计输出边界，见 `mesh/connsvc/http_plan_ticket.go:78–87`、`mesh/conn/WIRE.md:374`。

Headless 要求：

- App 关闭不取消受管进程。
- stdout 增量解析，stderr 有界排空。
- 每个 RPC 请求按原始请求 ID 与 Attempt 关联。
- 授权请求、取消、退出、重复回复均有明确状态。
- `CancelTurn` 只取消指定工作轮次。
- `Stop` 停止实际执行实例并完成回收。
- 不能将单纯的 NDJSON 读取能力宣告为可双向控制的 RPC。

### 4.7 List、Get、Attach、Send、Stop、Resume

`List` 按账号强制过滤，支持 `locationId`、`workspaceId`、`state`、`agentKind`、`cursor`、`limit`。默认 50 条，上限 200 条。使用稳定排序和不透明分页游标。

`SessionSnapshot` 至少包含：

```text
session
currentAttempt?
pendingApprovals[]
quota?
resumePlan?
lastSeq
updatedAtUnixMs
```

所有针对已有执行的写操作包含：

```text
clientRequestId
expectedAttemptId
expectedProcessGeneration
```

有 PTY 写入语义的操作还必须验证 `shellGeneration` 和 P2 控制权。

| 操作 | 约束 |
|---|---|
| Attach | 核验身份、执行实例与代次。PTY 返回已有 PTY 绑定，headless 返回当前快照和事件订阅位置。不创建进程。 |
| Detach | 只释放当前附着。PTY 连接释放仍调用 P2 detach。 |
| Send | 明确指定 Session 与 Attempt。目标不存在、已替换或无控制权时拒绝，保留调用方草稿。 |
| CancelTurn | 必须指定当前 `turnId`。协议不支持时返回能力不足，不能假装取消成功。 |
| Stop | 先阻止新审批和新输入，关闭未决审批，取消续跑，再终止进程。重复 Stop 幂等。 |
| Resume | 核验原执行已经结束或可安全续跑，使用明确厂商引用创建新 Attempt。 |
| Reconcile | 重新检查持久化记录、宿主绑定、进程代次、待投递决定和续跑意图。 |

`SendReceipt`：

```text
requestId
sessionId
attemptId
acceptance          transportAccepted | hostAccepted | agentConfirmed
turnId?
```

PTY 写入成功不能显示「Agent 已确认收到」。

### 4.8 认证与连接复用

远端发现、启动、hook 隧道、文件传输和配额读取统一使用 P1 连接模型。

- 复用已建立的 SSH 连接和现有认证提示。
- `ConnectionTarget`、`DialCredentials`、`RoutePlan` 严格按 P2-11 B 部分拆分。
- Agent 控制请求不新增 `credentials` 字段。
- 需要首次认证时，通过现有获准认证的 ticket/连接入口完成，再使用对应的已认证连接上下文执行 Agent 请求。
- 缺少可复用连接或所需身份材料时，交回现有 PromptBroker。无附着方时进入 `authRequired`。
- 不缓存 SSH 密码、私钥、passphrase、证书原文。
- Mesh 对端调用不传递 SSH 凭据。
- 禁止为发现、启动、配额、隧道各自建立认证循环。

验收为同一 SSH 身份、同一已认证连接有效期间，依次执行发现、启动、附着、配额读取各一次，新增密码提示为 0，新增主机信任提示为 0。需要重新认证的真实连接失效场景单独验收。

### 4.9 错误语义

连接、信任与版本错误直接复用 `conn.APIError` 和现有枚举。

Agent 业务错误沿用相同错误结构 `{code,message,retryable,stage?,reason?,upgrade?}`。以下为 Agent 域新增错误，统一由契约定义 Go 与 Swift 枚举。

| `code` | HTTP | 自动重试 | 含义 |
|---|---:|---|---|
| `invalidRequest` | 400 | 否 | 参数、身份格式或字段不合法 |
| `policyDenied` | 403 | 否 | 当前身份无权限 |
| `sessionNotFound` | 404 | 否 | 无可访问的目标 Session |
| `attemptMismatch` | 409 | 否 | 执行已替换 |
| `generationMismatch` | 409 | 否 | 原进程或 shell 代次不符 |
| `idempotencyConflict` | 409 | 否 | 同一请求 ID 对应不同操作内容 |
| `executionUnknown` | 409 | 否 | 原执行状态无法证实 |
| `alreadyDecided` | 409 | 否 | 其他决定已生效，附原回执 |
| `approvalExpired` | 410 | 否 | 审批已过期 |
| `upgradeRequired` | 412 | 否 | P2-11 控制面不兼容 |
| `engineNotInstalled` | 422 | 否 | 目标位置没有该引擎 |
| `engineLoginRequired` | 422 | 否 | CLI 需要登录 |
| `capabilityUnavailable` | 422 | 否 | 当前引擎或运行模式不具备要求的业务能力 |
| `resumeUnavailable` | 422 | 否 | 缺少可验证恢复引用或恢复条件 |
| `agentStorageUnavailable` | 503 | 条件允许 | 无法可靠提交业务状态 |
| `agentRuntimeUnavailable` | 503 | 条件允许 | Agent 子系统暂不可用 |

`retryable` 只表示允许按原操作身份恢复。非幂等写入不得由通用 HTTP 客户端自动重放。

### 4.10 netd 生命周期与升级

落实 `PLAN.md:63`、`BACKLOG.md:66` 的故障隔离要求。

```text
netd
 ├─ ConnectionRuntime
 │   └─ connsvc / sshcore / trust / prompts
 ├─ ProcessHostRuntime
 │   └─ ptyhost / headless process / RPC / replay
 └─ AgentRuntime
     ├─ Catalog / SessionManager
     ├─ Broker / PolicyEngine
     ├─ EventStore / EventBus
     └─ ResumeScheduler
```

保持单进程部署。

- Scheduler 初始化失败不得关闭 Broker。
- 单引擎 Adapter 初始化失败不得关闭全部连接和 PTY。
- Broker 或事件存储失败必须停止新的受管审批与启动，禁止失败后默认允许。
- 进程宿主负责实际进程生命周期，Agent 子模块重建不得误杀其他正常终端。
- 关键 worker 有独立 context、停止顺序与故障状态。明确无法在同一进程内隔离所有致命崩溃。
- 升级前检查所有活跃 PTY、headless、RPC、待审批、正在裁定、未完成启动、进行中的续跑，以及尚未可靠持久化的数据。
- 有活动任务时默认延后自动升级。用户明确选择立即重启时说明受影响任务和可恢复程度。
- 状态通过已有 daemon 状态变化入口公布，禁止 Swift 自建进程扫描。

现状证据：

- `mesh/netd/agent_broker_control.go:462–473` 中调度器初始化失败会关闭 Broker。
- `mesh/netd/daemon_startup.go:217–221` 中 Broker 初始化失败会导致网络启动失败。
- `App/macOS/Mesh/MeshDaemonController+HotUpgrade.swift:163–205` 的升级判断以活动 PTY 为主。

**验收**：P3-02 完成生命周期隔离，P3-05 补续跑排空，P3-08 注入真实故障。

---

## 5. AgentEvent 与 EventBus

**实现：P3-02 Go，P3-06a Swift。P3-04、P3-05 分别补审批和配额生产者。验收：各责任卡及 P3-08。**

### 5.1 统一事件格式

扩展现有 `mesh/proto/agent_protocol.go:188–225、438–519` 的 `AgentEvent`。

```go
type AgentEvent struct {
    ProtocolVersion     string          `json:"protocolVersion"`
    EventID             string          `json:"eventId"`
    SessionID           string          `json:"sessionId"`
    WorkspaceID         string          `json:"workspaceId,omitempty"`
    RunID               string          `json:"runId,omitempty"`
    TaskAttemptID       string          `json:"taskAttemptId,omitempty"`
    AttemptID           string          `json:"attemptId"`
    OwnerNodeID         string          `json:"ownerNodeId"`
    ExecutionLocationID string          `json:"executionLocationId"`
    BrokerNodeID        string          `json:"brokerNodeId"`
    ProcessGeneration   uint64          `json:"processGeneration"`
    Seq                 int64           `json:"seq"`
    Kind                AgentEventKind  `json:"kind"`
    AgentKind           AgentKind       `json:"agentKind"`
    Source              IntegrationTier `json:"source"`
    TurnState           TurnState       `json:"turnState"`
    TurnID              string          `json:"turnId,omitempty"`
    OccurredAtUnixMs    int64           `json:"occurredAtUnixMs"`
    SummaryRedacted     string          `json:"summaryRedacted,omitempty"`

    Session             *AirTTYSessionDelta       `json:"session,omitempty"`
    Attempt             *AirTTYAttemptDelta       `json:"attempt,omitempty"`
    Approval            *ApprovalEnvelope         `json:"approval,omitempty"`
    Receipt             *AirTTYBrokerReceipt      `json:"receipt,omitempty"`
    Tool                *AirTTYToolDelta           `json:"tool,omitempty"`
    Quota               *AirTTYQuotaDelta          `json:"quota,omitempty"`
    Resume              *AirTTYResumeDelta         `json:"resume,omitempty"`
    Transcript          *AirTTYTranscriptDelta     `json:"transcript,omitempty"`
}
```

审批、配额等业务字段采用类型化联合。禁止使用任意厂商 JSON、`map[string]any` 或未经验证的 `json.RawMessage` 作为公开 payload。

Agent 事件版本拟升为 `2.0`，最低可读版本 `2.0`。理由见 §5.5。

已存在的 `source` 枚举继续用于表示集成方式。SessionManager 自身产生的生命周期事件增加 `runtime` 来源，禁止假称来自 L1 hook。

### 5.2 事件种类

| `kind` | 必需 payload | 含义 |
|---|---|---|
| `session.started` | `session` | 逻辑 Session 首次建立 |
| `session.stateChanged` | `session` | 生命周期或暂停原因变化 |
| `attempt.started` | `attempt` | 实际执行宿主已确认运行 |
| `attempt.exited` | `attempt` | 真实退出，含退出码 |
| `attempt.failed` | `attempt` | 启动或执行失败 |
| `attempt.lost` | `attempt` | 无法确认原执行 |
| `turn.working` | `turnId` | 真实开始或继续工作 |
| `turn.completed` | `turnId` | 工作轮次完成 |
| `turn.failed` | `turnId` | 工作轮次失败 |
| `approval.requested` | `approval` | Broker 已建立真实等待项 |
| `approval.submitted` | `approval` | 有已持久化的候选决定 |
| `approval.resolved` | `approval`、`receipt` | Broker 最终裁定 |
| `tool.started` | `tool` | 真实工具开始事件 |
| `tool.completed` | `tool` | 真实工具成功事件 |
| `tool.failed` | `tool` | 真实工具失败事件 |
| `transcript.appended` | `transcript` | 新增脱敏结构化记录 |
| `quota.updated` | `quota` | 新配额观察或有效快照更新 |
| `resume.scheduled` | `resume` | 已持久化续跑计划 |
| `resume.started` | `resume` | 新 Attempt 实际启动成功 |
| `resume.failed` | `resume` | 续跑失败或无法安全继续 |
| `resume.cancelled` | `resume` | 续跑计划取消 |

`approval.*` 只能由 Broker 创建。Adapter 和 hook 只能提交观察事件或审批候选。

厂商重复记录按其来源关联键去重。由多个来源观察同一工具调用时，统一为同一个 `toolCallId`。

### 5.3 持久化与游标

必须区分：

| 标识 | 用途 |
|---|---|
| `eventId` | 全局稳定的业务事件 ID，重投去重 |
| `seq` | 单 Session 持久化序号，跨 Attempt 递增 |
| `streamCursor` | 当前事件流的恢复位置 |
| `shellGeneration` | P2 shell 身份 |
| `resumeOffset` | P2 输出字节偏移 |
| 厂商 RPC ID | 对应厂商请求和回复 |

`seq` 从 1 开始，只有 SessionManager 所属的事件存储分配。厂商传入序号、时间戳、PTY 偏移不得作为 AirTTY 的正式会话序号。

变更事务：

```text
BEGIN
  检查实体 revision 与 Attempt 身份
  更新业务状态
  分配 Session.seq 和日志位置
  插入 agent_events
  按需要插入 delivery_outbox
COMMIT
  唤醒 EventBus 订阅者
```

当前 `mesh/agent/broker.go:399–410` 的订阅发送可能因队列满而丢弃。`mesh/netd/agent_broker_control.go:25–28、205–235、258–345` 又维护独立内存 ring 和游标。

新实现用数据库日志提供恢复依据。内存通道只能承担有界通知或缓存，丢失通知后仍可从持久化位置追赶。

`BACKLOG.md:33` 记录的 512 槽溢出问题必须在本卡关闭。

### 5.4 SSE schema

```http
GET /v1/agent/events HTTP/1.1
Accept: text/event-stream
AirTTY-Protocol: 1.0
Last-Event-ID: <epoch>:<cursor>
```

成功响应：

```http
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache
AirTTY-Instance: <epoch>
AirTTY-Event-Epoch: <epoch>
```

帧格式沿用 P1：

```text
id: <epoch>:<cursor>
event: agent
data: <单行 UTF-8 AgentEvent JSON>

```

事件流控制帧：

| `event` | `data` | 游标 |
|---|---|---|
| `snapshotRequired` | `{reason,historyGap}` | `epoch:0` |
| `snapshot` | `{snapshotId,watermark,protocolVersion}` | `epoch:0` |
| `session` | `SessionSnapshot` 的会话和执行部分 | `epoch:0` |
| `approval` | `ApprovalEnvelope` | `epoch:0` |
| `receipt` | `BrokerReceipt` | `epoch:0` |
| `quota` | `QuotaSnapshot` | `epoch:0` |
| `resume` | `ResumePlan` | `epoch:0` |
| `snapshotEnd` | `{snapshotId,watermark,historyGap}` | `epoch:watermark` |
| `agent` | `AgentEvent` | `epoch:cursor` |

心跳使用 `: keepalive`，继承 P1 15 秒间隔、10 秒写超时和空行分帧。

证据为 `mesh/connsvc/http_events.go:12–52、70–111`、`mesh/connsvc/events.go:191–225`。

公共 EventBus 模式：

```go
type AirTTYAgentEventBus interface {
    Subscribe(
        context.Context,
        AirTTYAgentSubscription,
    ) (AirTTYAgentEventStream, error)

    Snapshot(
        context.Context,
        AirTTYAgentScope,
    ) (AirTTYAgentSnapshot, error)
}
```

`Snapshot` 为内部接口，公开客户端通过同一 SSE 获取快照。

#### 恢复规则

1. 同一账号、同一节点、同一实例、有效游标时，只发送游标之后的事件。
2. 首次订阅、游标不存在、过旧、超前、实例变化或投影被清除时使用完整快照。
3. 无法恢复时先发 `snapshotRequired`，`reason` 为 `initial / cursorExpired / cursorInvalid / instanceChanged / scopeChanged / historyCompacted`。
4. 快照必须覆盖活跃 Session、当前执行、所有未决审批、已提交未裁定项、必要的终态回执、配额和待续跑计划。
5. 快照读取和后续增量必须共享明确水位。快照期间发生的事件在 `snapshotEnd` 后按顺序发送。
6. 客户端先建立暂存投影，收到完整 `snapshotEnd` 后一次替换。中途断开必须放弃该快照。
7. 客户端只有在事件已应用到对应投影后才提交游标。落盘游标时必须同时持久化对应投影，否则下次启动重新拉取快照。
8. 接收重复事件按 `eventId` 幂等去重。发现同一 Session 的序号不连续、内容冲突或未知必需 payload 时停止应用并重同步。
9. 不允许把某 Session 的 `seq` 作为全部 Session 的恢复游标。
10. App 正常情况下每个授权事件来源只保持一条 Agent SSE。页面订阅共享状态，不各自连流。

远端按管理节点区分订阅来源。经本机 netd 代理时，控制响应仍使用本机实例头，对端原始实例和游标由代理内部维护。对端更换实例必须触发对应来源重同步，不把远端 epoch 当成本机 daemon epoch。

### 5.5 版本与能力登记

#### 控制面

严格继承 P2-11。

- `ControlProtocolVersion = "1.0"`。
- `ControlMinProtocolVersion = "1.0"`。
- 唯一 hello 为 `GET /v1/conn/hello`。
- 每个控制面请求包含 `AirTTY-Protocol`。
- 每个控制面响应包含 `AirTTY-Instance`。
- `AirTTY-Instance` 与对应控制面的 SSE epoch 相同。
- 版本比较使用 `proto.EvaluateHandshake`、`proto.CompareProtocolVersions`。
- 不建立 `/v1/agent/hello`。

复用点：

- `mesh/proto/control_protocol.go:10–59、74–87`
- `mesh/connsvc/control_protocol.go:12–36、39–83`
- `mesh/netd/connsvc_hooks.go:27–31`
- `mesh/netd/control_routes.go:5–17、46–56`

`AgentCapabilities` hook 目前只返回两个已有 PTY 能力。P3 将其改为从已实现的 Agent 协议支持表产生能力名称。

#### Agent 业务格式

`mesh/proto/agent_protocol.go:16–22` 的 `AgentProtocolVersion` 与 `ClientMinProtocolVersion` 继续只表示 Agent 事件格式。

由于身份、审批终态、签名与恢复语义均发生不兼容变化，拟将两者升至 `2.0`。

控制协议版本、Agent 事件版本、审批签名版本和厂商协议版本分别管理。

新客户端从同一控制 hello 确认 Agent 能力。`/v1/agent/status` 提供当前事件格式和最低版本作诊断，不能充当第二个握手。

#### 能力表增量

下列名称由 Claude 冻结后登记进入 `mesh/conn/WIRE.md:19–29` 的同一张能力表。

| 能力 | 范围 | 缺失时 | 登记卡 |
|---|---|---|---|
| `agent.catalog` | 发现、版本、登录、引擎能力 | Agent 发现操作要求升级 | 01 |
| `agent.sessions` | 受管 Session 生命周期与执行身份 | 禁止创建、附着和修改受管会话 | 02 |
| `agent.headless` | 结构化进程/RPC 宿主 | 禁止 headless | 02 |
| `agent.events.v2` | AgentEvent 2.0 编解码 | 禁止消费 Agent 业务事件 | 02 |
| `agent.events.resume` | 持久化日志、快照和游标 | 禁止启用受管实时状态 | 02 |
| `agent.approval.v2` | 唯一 Broker、签名决定和回执 | 禁止受管审批和授权 | 04 |
| `agent.remote` | Mesh 远端 SessionManager | 禁止远端 Agent RPC | 03 |
| `agent.sshHook` | 零安装 SSH 审批回传 | 禁止宣告该模式具备受管审批 | 03 |
| `agent.remoteHosted` | SSH 托管程序、原进程重新接管 | 禁止承诺远端持续托管 | 03 |
| `agent.quota` | 统一配额查询和事件 | 禁止使用配额功能 | 05 |
| `agent.resume` | 真实续跑与启动对账 | 禁止自动续跑 | 05 |

这些能力属于相应 Agent 操作的必需能力。原有 P1/P2 基线不受影响。

- 不把本机不具备执行资格的 cbridge 强制声明为本机 Agent 宿主。
- 控制端支持某协议，与目标 CLI 实际安装、授权可用是两个不同条件。
- 协议能力缺失返回 `upgradeRequired`。
- 协议已支持但目标引擎版本、运行位置或权限条件不满足时，返回对应业务错误。
- 已声明能力而缺必填字段，或未协商能力却出现其专属字段，按协议错误处理。

```json
{
  "code": "upgradeRequired",
  "message": "目标节点需要升级",
  "retryable": false,
  "stage": "peer",
  "upgrade": {
    "target": "peerNetd",
    "requiredVersion": "1.0",
    "missingCapabilities": [
      "agent.approval.v2"
    ]
  }
}
```

HTTP 412。`target` 只使用 P2-11 的 `app / localNetd / peerNetd`。

#### cbridge

现状 `mesh/mobile/runtime.go:47–59` 通过 `service.Handler()` 提供进程内控制面。`mesh/mobile/mesh_client.go:150–169` 的 `meshControl` 有独立白名单。

P3 必须通过已有 `SMConn_Connect` 承载的 handler 暴露允许的 Agent 控制接口，并经过同一个 `ControlMiddleware`。不把 SSE 或受保护的 Agent 操作塞进缺少握手的 `meshControl`。

保留 `mesh/netd/agent_broker_control.go:458–460` 的 sandbox 本机进程限制。iOS/MAS 可以作为受授权客户端使用远端服务，不能借此开放受限本机进程启动。

#### 对端

新增一个 Agent 业务流类型 `PEER_AGENT`，复用现有 `StreamOpenRequest`、`StreamOpenResponse`、`PEER_HELLO` 与 `BindPeerControl`。

- 先完成现有身份、授权和撤销校验。
- 在当前连接上确认对端能力，再执行任何创建、附着、决定、停止、续跑操作。
- `controlProtocol` 必须存在。
- 业务操作使用固定枚举和 §4.2 的同一请求/响应类型，禁止通用 URL 代理、任意命令或任意 HTTP 转发。
- 连接替换、对端实例变化立即使能力失效。
- 缺少 Agent 能力时按 `peerNetd` 返回升级提示。
- 共享 PTY 的授权不能自动升级成启动 Agent 或审批资格。

现状 `mesh/connsvc/peer_control.go:175–216` 仅区分 PTY 与 PTY 控制所需能力，必须改成按业务流类型解析。入站校验复用 `mesh/netd/inbound_streams.go:88–126` 的授权边界。

### 5.6 背压、保留与故障

- 订阅队列默认 256 条，另设总字节预算 4 MiB。
- 单个 SSE 业务帧上限 1 MiB。快照分项发送，不返回无限数组。
- 队列溢出时关闭慢订阅，客户端从最后确认游标恢复。不能静默跳过事件。
- 日志保留建议为普通观察事件 7 天或每账号 100,000 条，先达到者触发压缩。
- 未决审批、未投递决定、未确认回执、活跃运行及尚未完成对账的记录不得因普通事件配额被删除。
- 已结束审批与执行结果默认保留至少 30 天。清理后保持足以防止迟到请求复活的终态去重记录。
- 历史压缩导致过程记录不完整时返回 `historyGap = true`。
- 磁盘满、事务失败时，禁止向 CLI 返回未经持久化的允许。已运行的无关终端仍应可使用。
- 订阅恢复、快照、回放不得再次发起通知、写入 CLI、建立授权或调度续跑。

上述保留量为 P3 建议默认值，由 Claude 在冻结前结合既有数据保留规范复核。

---

## 6. 审批状态机与跨设备可靠投递

**实现：P3-04 负责 Broker、PolicyEngine、netd、mesh/server、签名与投递。P3-07 负责三端审批体验。P3-03 负责远端绑定。验收：P3-04、P3-07、P3-08。**

### 6.1 唯一审批链

```text
CLI Hook / RPC / Permission API
              │
              ▼
          Adapter
              │
              ▼
       Broker.WaitApproval
              │
         PolicyEngine
         ┌────┴──────────┐
         │               │
      自动决定          挂起
         │               │
         │          持久化 + EventBus
         │               │
         │        ┌──────┴────────────┐
         │        │                   │
         │    本机授权 UI       delivery_outbox
         │        │                   │
         │        │             mesh/server inbox
         │        │                   │
         │        │             APNs / iPhone / Watch
         │        │                   │
         │        │             签名决定 + WS / pull
         │        │                   │
         └────────┴─────────┬─────────┘
                            ▼
                     Broker.Resolve
                            │
                     持久化最终回执
                     ┌──────┴──────┐
                     ▼             ▼
              TranslateDecision   EventBus / 服务端同步
                     │
                     ▼
                   原 CLI
```

保留 `mesh/agent/broker.go:465–606、640–717` 的等待和单次裁定语义，升级为持久化实现。

`brokerNodeId` 由管理节点在 Attempt 建立时确定，所有审批继承该值。它不从手机提交的参数、CLI 进程环境、任意 `nodeId` 或当前选中主机推导。

普通本机和已有远端 netd 场景中，执行节点通常也是 Broker。零安装 SSH 场景必须使用管理 Mac 的 Broker。

### 6.2 状态与含义

| 领域状态 | wire | 是否终态 | 权威含义 |
|---|---|---|---|
| Pending | `pending` | 否 | Broker 存在真实等待中的工具请求 |
| DecisionSubmitted | `decisionSubmitted` | 否 | 至少一个候选决定已可靠保存，等待 Broker 裁定 |
| Applied | `applied` | 是 | Broker 已接受有效决定并完成该项审批裁定 |
| Rejected | `rejected` | 是 | 审批上下文不可恢复地失效，决定无法应用 |
| Expired | `expired` | 是 | 截止前未取得有效裁定 |
| SessionEnded | `sessionEnded` | 是 | 原执行实例或审批等待上下文已结束 |

用户点击拒绝并成功生效：

```json
{
  "status": "applied",
  "allow": false,
  "effectiveScope": "once"
}
```

原执行已经结束：

```json
{
  "status": "sessionEnded",
  "reasonCode": "attemptEnded"
}
```

`Rejected` 不用来表示用户主动拒绝。无效签名、无权限、篡改请求等普通提交错误只拒绝该次提交，不允许恶意客户端借此终结合法审批。

### 6.3 转移表

| 当前状态 | 输入 | 前置条件 | 下一状态 | 负责人 |
|---|---|---|---|---|
| 无 | 正式阻塞请求 | Attempt、工具上下文有效 | Pending | Broker |
| Pending | 自动策略允许或拒绝 | 策略允许自动处理 | Applied | Broker |
| Pending | 可靠保存候选决定 | 身份和请求格式有效 | DecisionSubmitted | Broker 或服务端投影 |
| Pending / DecisionSubmitted | 有效决定 | CAS 成功且未过期 | Applied | Broker |
| Pending / DecisionSubmitted | 截止时间到达 | 无已提交的有效终态 | Expired | Broker |
| Pending / DecisionSubmitted | 原进程退出、等待丢失或 Session 停止 | 上下文不可继续 | SessionEnded | Broker |
| Pending / DecisionSubmitted | 权限撤销、目标已改变等 | 上下文不可恢复 | Rejected | Broker |
| DecisionSubmitted | 单个候选失效 | 原等待仍有效且无其他候选 | Pending | Broker，服务端同步 |
| 任意终态 | 同一提交重放 | 内容一致 | 原终态 | Broker |
| 任意终态 | 新的相反决定 | 已有裁定 | 原终态，返回 `alreadyDecided` | Broker |

`DecisionSubmitted` 可以先出现在服务端投影。服务端不得因收到提交而自行推进 Broker 权威 `revision`。

Broker 尚未收到跨设备提交时，仍可以接受本机有效决定。最终顺序以 Broker 事务成功提交为准。

### 6.4 ApprovalEnvelope

扩充 `mesh/proto/agent_protocol.go:521–590` 的现有 `ApprovalEnvelope`。

```text
ApprovalEnvelope
  protocolVersion       "2.0"
  approvalId
  ownerId
  ownerNodeId
  brokerNodeId
  brokerEpoch
  executionLocationId
  sessionId
  attemptId
  processGeneration
  workspaceId?
  workspaceRevision?
  runId?
  taskAttemptId?
  agentKind
  turnId?
  toolCallId
  toolName
  actionKind
  actionDigest
  commandPreviewRedacted?
  targetPathRedacted?
  riskLevel
  policyTier
  policyRuleId?
  allowedScopes[]
  nonce
  createdAtUnixMs
  expiresAtUnixMs
  revision
  status
  decisionSource?
  toolExecution
```

规则：

- `brokerEpoch` 使用产生审批时对应 Broker 的运行实例标识。netd 部署下复用该节点的控制实例 ID。
- Broker 子模块单独重建时，只有确认原等待上下文可绑定才恢复该审批。不能仅因 daemon 实例未变化就接受旧决定。
- 原 `nodeId` 的歧义在 v2 契约中删除。执行位置与裁定节点明确分开。
- `toolCallId` 对一次真实工具调用稳定。同一 Session 并发两个工具必须生成不同审批。
- 审批关联键至少包含 `ownerId + attemptId + processGeneration + toolCallId`。
- 厂商同一动作重复发出 Hook 时返回同一审批上下文。相同调用 ID 但动作内容变化时拒绝并重新验证。
- `revision` 初始为 1。所有可影响审批有效性的权威变化递增。
- `riskLevel` 沿用 `low / medium / high / critical`。
- `policyTier` 沿用 `tier_a_auto / tier_b_ask / tier_c_escalate`。
- `allowedScopes` 只允许 `once`、`workspace`。
- `toolExecution` 为 `unknown / started / succeeded / failed / blocked`。

`toolExecution` 仅由真实工具事件和可证明的拦截结果推进。`Applied + allow=true` 时初始仍为 `unknown`。

### 6.5 完整动作与摘要

Broker 在受信边界内对完整动作计算 `actionDigest`。

完整动作至少包括：

```text
agentKind
toolName
actionKind
完整结构化参数或原始命令
规范化工作目录
目标资源
执行位置
Workspace 身份和版本
受影响的权限范围
```

规范化方式：

1. 按固定字段集合编码。
2. 对象键有序，数组顺序保留。
3. 字符串按 UTF-8 原值编码，不自行修剪影响命令含义的空白。
4. 使用受保护的 Broker 密钥进行 HMAC-SHA256，结果使用无填充 base64url。
5. 当前审批的摘要绑定随机 nonce，避免服务端根据低熵命令猜测原文。
6. 工作区授权使用独立域的稳定动作指纹，不直接使用带随机 nonce 的审批摘要。

禁止根据预览文本、截断后的命令、工具展示名或路径末尾进行授权匹配。

现状 `mesh/cmd/airtty-hook-bridge/adapter_dispatch.go:254–268` 将 `CommandPreviewRedacted` 用作 Broker 的 `Command`。P3-04 必须改为受保护的完整动作输入，并保留 `mesh/agent/broker.go:506–529` 的风险只能提高、不能降低约束。

完整动作在等待期仅保存在确有需要的受保护上下文。通用日志、普通 SSE、APNs 与服务端数据库只持有脱敏字段。

### 6.6 DecisionSubmission

复用 `mesh/proto/agent_protocol.go:592–624` 的决定语义以及 `mesh/server/handlers_inbox.go:83–93` 的现有请求入口。

```text
DecisionSubmission
  protocolVersion       "2.0"
  signatureVersion      2
  submissionId
  approvalId
  ownerId
  brokerNodeId
  brokerEpoch
  sessionId
  attemptId
  processGeneration
  actionDigest
  expectedRevision
  nonce
  expiresAtUnixMs
  allow
  scope                 once | workspace
  source                user_mac | user_mobile
  actorDeviceId
  decidedAtUnixMs
  signature
```

- `submissionId` 由决定发起方为一次操作生成，网络重试保持不变。
- 请求中的 `allow` 必须明确存在。缺失不得自动解释为任何决定。
- `allow=false` 只允许 `scope=once`。
- `scope=workspace` 必须由当前审批明确允许。
- 不能伪造 `auto_policy` 或 `timeout_deny` 来源。
- 拒绝原因如需记录，仅允许单独的脱敏文本。不得根据备注改变授权范围。
- 设备身份与账号身份必须匹配实际认证上下文。

### 6.7 签名

现有实现：

- `mesh/server/inbox_models.go:18–25、328–362、385–414`
- `App/iOS/Cockpit/ApprovalDecisionSigner.swift:54–82、100–118、147–163`

继续采用已注册节点的 Ed25519 身份和无填充 base64url，复用现有签名与验签算法。

v1 只覆盖审批 ID、允许、scope、nonce 和时间戳。v2 必须绑定执行与动作身份。

#### 决定签名的规范字节

按下列顺序连接字段，每行以单个 LF 分隔，最后一行无换行。UTF-8 编码，不带 BOM。

```text
airtty-approval-v2:
<submissionId>
<approvalId>
<ownerId>
<brokerNodeId>
<brokerEpoch>
<sessionId>
<attemptId>
<processGeneration>
<actionDigest>
<expectedRevision>
<nonce>
<expiresAtUnixMs>
<true|false>
<scope>
<source>
<actorDeviceId>
<decidedAtUnixMs>
```

- 整数用十进制，无前导零。
- 布尔值仅允许小写 `true`、`false`。
- ID、nonce、摘要不得含换行或其他控制字符。
- nonce 至少 128 位随机值，由 Broker 在审批创建时生成。
- 继续使用现有 ±5 分钟签名时钟偏差约束，首次接收时验证。
- 设备撤销、账号变化、节点替换后不可继续接受旧授权。
- 同一已持久化提交重投时按原接收时间与当前审批有效期处理，不因重投重新生成签名。
- v2 工具审批绝不接受 v1 字节作为兼容回退。

本机 Mac 通过认证控制 IPC 到达 Broker 时，可由同一 netd 使用自身节点身份完成签名记录。未登录 `localProfile` 只允许本机认证 IPC，不进入跨设备投递。

原有编排 Decision Gate 对签名代码的依赖需保留到 P4-01 完成迁移，不得因 Agent v2 直接破坏现有调用。

### 6.8 BrokerReceipt

```text
BrokerReceipt
  protocolVersion       "2.0"
  receiptId
  approvalId
  submissionId?
  ownerId
  brokerNodeId
  brokerEpoch
  sessionId
  attemptId
  processGeneration
  actionDigest
  finalStatus
  allow?
  effectiveScope?
  decisionSource
  actorDeviceId?
  reasonCode?
  resolvedAtUnixMs
  revision
  signature
```

`receiptId` 对一次最终裁定稳定。

`submissionId` 在自动决定、超时或 Session 结束时可以省略。`allow` 只在 `applied` 时必需。

回执签名使用 Broker 已注册节点身份。签名域为 `airtty-approval-receipt-v2:`，按上表从 `receiptId` 到 `revision` 的顺序逐行编码，缺失可选字段写空行，其他编码规则同 §6.7。

服务端必须验证回执来自审批绑定的 Broker，不能只验证同账号 bearer token。

### 6.9 单次裁定与竞态

`Broker.Resolve` 语义升级为：

```text
BEGIN
  查找 submissionId，已处理则返回原结果
  校验账号、设备、公钥和授权
  校验 brokerNodeId、brokerEpoch
  校验 sessionId、attemptId、processGeneration
  校验 actionDigest、nonce、expectedRevision
  校验截止时间与实际等待上下文
  依据当前策略重新检查 scope
  CAS 更新未终结的审批
  写入决定、唯一最终回执、审计事件
  按需要写入工作区授权与 outbox
COMMIT
  向原来的唯一等待上下文交付决定
```

同一提交 ID 携带不同内容必须返回冲突。

两个不同设备同时决定时：

```text
T0  Broker 建立 A，revision=1
T1  iPhone 提交允许 M，服务端可靠保存
T2  Mac 提交拒绝 D，Broker 事务先成功
T3  A = applied，allow=false，revision=2
T4  M 到达 Broker，得到 alreadyDecided 和原回执
T5  Mac、iPhone、Watch 显示同一结果
```

- 不按客户端时间戳选择赢家。
- 不按 APNs 到达顺序选择赢家。
- 不按服务端首先收到哪份决定选择赢家。
- 业务终态最多一次。
- CLI 中同一个真实阻塞请求不得收到两个相互冲突的有效答复。
- Broker 已落盘后发生 CLI 回复中断，恢复时只允许重新绑定可证明相同的等待上下文。无法确认时不重放允许，不重复执行工具，工具结果保持未知。
- 如果一个决定已生效，另一个失败提交不得复活审批或新建重复待办。

### 6.10 策略与 Workspace 授权

保留 `mesh/agent/policy.go:191–279` 的既有优先级：

1. 硬编码 Tier C。
2. Workspace `AlwaysEscalate`。
3. Workspace `Ask`。
4. 内置分类。
5. 受信的 Allow 规则和符合范围的 Workspace 授权。

保留 `ApprovalMode` 的 `balanced / strict / autonomous`，见 `mesh/agent/resume_scheduler.go:55–73`。具体厂商参数只能由 Adapter 映射。

`autonomous` 不得越过强制审批、撤销或 Tier C 限制。

工作区授权键至少包含：

```text
ownerId
workspaceId
workspaceRevision
executionLocationId
agentKind
credentialProfileId
toolName
actionFingerprint
resourceScope
```

现有 `mesh/agent/policy.go:113–155` 已有按工作区的字面量授权。`mesh/agent/broker.go:694–707` 对非 shell 工具可能只按工具名匹配，必须收紧到完整动作与资源范围。

规则：

- 没有正式 Workspace 不得建立授权。
- Tier C、`high`、`critical` 不提供 Workspace 授权。
- 不能以通配符扩大用户实际允许的动作。
- 签名覆盖用户实际请求的 scope。
- 若提交后风险等级提高，允许降为单次时须明确返回 `effectiveScope` 和原因。需要重新确认的场景拒绝旧提交。
- 只在 Broker 成功裁定事务中创建授权。
- 授权撤销后下一项动作必须重新审批。
- 已生效的审批不承诺撤回工具已经产生的副作用。

### 6.11 服务端 inbox 与可靠投递

只使用已有 `mesh/server`。

现有路由已经注册在 `mesh/server/server.go:536–540`。保留这些路由，调整处理语义。

| 路由 | 新语义 |
|---|---|
| `POST /api/v1/events/ingest` | 幂等接收脱敏 `approval.requested`、`approval.submitted`、`approval.resolved` 及回执。验证 Broker 身份与账号。 |
| `GET /api/v1/inbox/pending` | 分页返回待审批、已提交待裁定和必要终态增量。支持按 `approvalId` 查询。 |
| `POST /api/v1/approvals/{id}/decide` | 可靠保存签名提交和同事务写入持久命令。返回 202，或已有终态回执。 |
| `GET /api/v1/nodes/{id}/inbox` | 已批准目标节点分页获取未完成投递。 |
| `POST /api/v1/nodes/{id}/inbox/{cmdId}/ack` | 表示接收节点已经可靠持久化命令。 |

复用 `approval.resolved` 事件的 `receipt` 字段作为业务回执上报，不另建一套回执服务。

#### 事件上报

P3-04 在 netd 增加持久化投递 worker，复用 `mesh/netd/daemon.go:2984–2996` 的认证请求与一次 token 刷新。

- 只选择跨设备需要的事件。
- 原提交账号和刷新后的账号必须一致。
- 断网时保留本地 outbox。
- 每次重试保持 `eventId`、`approvalId`、`receiptId`。
- 重投同一事件必须比较不可变内容。
- `eventId` 相同但内容改变，或 `(ownerId,sessionId,seq)` 相同而事件不同，返回冲突。

当前 `mesh/server/inbox_models.go:102–108` 已建立双唯一索引。`handlers_inbox.go:309–356、383–488` 具备事件、审批和通知 outbox 同事务写入基础。

#### 服务端授权

- Broker 必须是已存在、同账号、已批准且未撤销的节点。
- `brokerNodeId` 缺失时拒绝跨设备事件。
- 消息来源必须与声明的 Broker 匹配。
- 账号来自认证上下文，不信任客户端自行声明。
- 如果提供 `workspaceId`，校验其同步记录或来自可信 Broker 的正式关联。
- 禁止将未知节点作为可选节点放行。

`mesh/server/handlers_inbox.go:95–129` 当前允许找不到的可选节点或工作区通过，审批路径必须单独收紧。

#### 服务端提交

```json
{
  "submissionId": "bf59c80a-f1bf-43c5-956e-d5d55ca12551",
  "approvalId": "2e9a9592-32cb-4dec-96f7-c45b62f55220",
  "status": "decisionSubmitted",
  "acceptedAtUnixMs": 1797130800000
}
```

202 只表示提交已被可靠保存。

服务端不得在收到决定时：

- 把审批直接改为已批准或已拒绝。
- 提前删除其他设备的审批卡。
- 声明工具已执行。
- 替 Broker 选择竞争中的最终赢家。

必须替换 `mesh/server/handlers_inbox.go:761–805、846–934` 当前的提前终态与撤卡逻辑。

#### WS 与补发

延用 `mesh/server/signal.go:30–36` 的 `approval_decision` envelope。

```text
type              approval_decision
toNodeId          brokerNodeId
commandId
decision          DecisionSubmission
timestamp
```

`NodeInboxCommandModel.TargetNodeID` 必须是 `brokerNodeId`。

`commandId` 为投递命令身份。`submissionId` 为业务提交身份。两者不得混用。

`queued → delivered → acked` 只表达传输进度。最终裁定通过 `BrokerReceipt` 表达。

规则：

1. 服务端保存提交与命令后立即尝试 WS 投递。
2. netd 连接建立、重连、发送失败恢复时拉取未确认命令。
3. 在线期间持续补发未 ACK 命令，建议从 1 秒开始指数退避，最大 30 秒，包含抖动。
4. 每批最多 64 条，按稳定游标持续翻页，直到追平。
5. 发送进入 WS 队列不算接收成功。
6. Broker 将命令持久化后才 ACK。
7. ACK 后未收到业务回执的命令仍须对账。
8. Broker 重启后首先处理已持久化但尚未完成的决定。
9. 未收到终态时，服务端不得删除唯一一份可对账记录。

现状证据：

- `mesh/server/handlers_inbox.go:1018–1064、1067–1121、1123–1175`
- `mesh/server/signal.go:382–408`
- `mesh/netd/daemon.go:3237–3246、3337–3403`

当前 netd 缺少完整的审批命令消费链。P3-04 必须证明消息真实到达 `Broker.Resolve`。

### 6.12 截止时间与时钟

- 默认审批期限沿用 `proto.DefaultApprovalTTLMs = 300000`，见 `mesh/proto/agent_protocol.go:20–22`。
- 只有 Broker 在创建时决定最终截止时间。
- 实际截止时间取业务默认、CLI 等待预算、Adapter 缓存期限和授权期限中的最早有效值，并预留回复时间。
- 当前默认 5 分钟审批建议使用不少于 5 秒的内部回复余量。外层 CLI 超时、bridge 超时、Broker 截止须严格分层。
- 时间预算不足时缩短审批期限，并同步给 App，禁止继续显示虚假的 5 分钟倒计时。
- SSH 反向隧道空闲上限应覆盖实际等待及回复预算，见 `mesh/sshcore/reverse_hook_tunnel.go:22–23、374–398`。
- 服务端 HTTP、WS 重连补发、定时任务、通知处理统一使用已有 `s.nowUTC()`。
- Broker 使用注入时钟并在运行期使用单调时间限制等待，休眠唤醒后重新核验绝对截止时间。
- 客户端时间仅用于签名有效性和展示。
- `now >= expiresAtUnixMs` 时不允许再产生新批准。
- 服务端超过提交期限后拒绝新提交，可以标记 `submissionClosed`，不得自行覆盖尚未同步的 Broker 终态。
- 已经过期的决定不能执行，原结果和回执仍可查询。

现状 `mesh/server/handlers_inbox.go:560–572` 在查询时直接改写过期状态，`mesh/server/signal.go:382、408` 使用墙钟，`mesh/server/server.go:163–174` 已有可注入时钟。P3-04 同时关闭 `BACKLOG.md:7`。

当前 NodeInbox 默认 15 分钟 TTL 见 `mesh/server/inbox_models.go:21–25`。实际可执行期限必须受审批截止时间限制。

### 6.13 离线、过期与撤销

| 情况 | 行为 |
|---|---|
| 手机离线、Broker 本机在线 | Mac 可继续处理。手机恢复后从 inbox 对账并移除已处理项。 |
| 服务端不可达、Broker 所在 Mac 在线 | 按 Q2 允许通过认证本机 IPC 处理，终态写本地 outbox。 |
| Broker 离线、手机提交 | 服务端可靠保存，显示「已提交，等待执行设备确认」。不显示已允许。 |
| 手机离线点击 | 有受保护存储能力时保存同一签名提交，显示未发送。恢复时重新验证期限和状态，不能静默放行过期请求。 |
| App 在提交期间被杀 | 从持久化提交记录恢复，按相同 `submissionId` 查询或重投。 |
| Session 停止或 Attempt 替换 | 原未决审批进入 `sessionEnded`，使旧 hook 授权失效。 |
| 账号切换、设备撤销、主机授权撤销 | 禁止新的未授权决定，清除旧账号可见投影，Broker 重新检查尚未处理的决定。 |
| 工作区授权撤销 | 后续未裁定动作重新执行策略判断。 |
| 决定已提交但用户要求撤回 | 只有 Broker 在原 revision 上确认撤销成功后才生效。已裁定时返回原结果。 |
| 两端相反决定 | 按 §6.9 收敛到同一回执。 |

首版若提供「撤回提交」动作，必须通过原有命令投递链增加签名撤回操作并完成 CAS 验证。没有完成这条链前不显示撤回按钮。

### 6.14 隐私与 APNs

复用 `mesh/server/server.go:133–137` 的 APNs notifier 和 notification outbox。

`mesh/server/apns.go:246–301` 当前可能把命令预览、nonce、工具名和工作区信息带入推送。P3-04 改为严格白名单。

允许的 APNs 内容：

```text
aps.alert.title              通用提示
aps.alert.body               通用提示
aps.category
aps.sound?
aps.thread-id?               不透明分组值
approvalId
expiresAtUnixMs
riskLevel
revision
deepLink                     仅引用 approvalId
```

禁止：

- 完整命令、截断命令、命令预览。
- 绝对路径、工作区真实名称、主机地址、仓库 URL。
- 原始 prompt、输出片段、工具参数。
- nonce、签名、设备密钥、hook token、SSH credential。
- 任意可直接用于提交决定的完整授权数据。

通知动作处理后必须先鉴权读取当前审批，核验状态、期限、账号与允许范围，再签名提交。

同一审批使用已有 collapse ID 与 dismiss 通道。终态事务取消尚未发送的旧提醒，发送撤卡通知。复用 `mesh/server/apns.go:438–460`、`mesh/server/outbox.go:194–196、258–286`。

APNs 送达、通知移除或系统后台唤醒均不能代替业务回执。通知未送达时，用户重新打开 App 仍必须看到完整待办。

---

## 7. 远端运行模式

**实现：P3-02 本机，P3-03 三种远端模式，P3-04 审批投递。验收：P3-03 独立故障矩阵及 P3-08。**

### 7.1 四种模式与保证

| 项目 | 本机 `local` | 已有 netd `peerNetd` | 零安装 SSH `ssh` | 远端托管 `sshHosted` |
|---|---|---|---|---|
| 实际运行位置 | 本机 | 远端节点 | SSH 主机 | SSH 主机 |
| Session 权威 | 本机 netd | 远端 netd | 管理 Mac netd | 管理 netd 与远端进程宿主按职责持有 |
| Broker | 本机 netd | 远端 netd | 管理 Mac netd | 默认管理 Mac，独立审批须有已授权远端身份 |
| App 强退 | 原进程继续 | 原进程继续 | 管理 netd 和 SSH 存活时继续 | 远端原进程继续 |
| SSH 断线 | 不适用 | 不依赖发起端 SSH | 不保证进程存活 | 远端原进程继续 |
| Mac 睡眠 | 本机执行暂停或受系统调度影响 | 远端继续 | 不保证 | 远端继续 |
| iPhone 被杀 | 不影响 Mac | 不影响远端 | 不承诺由 iPhone 单独维持 | 远端进程保留，可重新接管 |
| 审批等待 | 本机 Broker 有效期间可处理 | 远端 Broker 独立处理 | 依赖 SSH、隧道和 Mac | 依 Q4 的托管能力决定 |
| 重新接管 | 绑定原 PTY/进程 | Mesh 附着原节点 | 先核验，无法确认显示失联 | SSH exec 接回原托管实例 |
| 管理节点不可用时手机审批 | 等待恢复 | 远端在线可处理 | 等待或过期 | 只有独立审批能力可处理 |

任何模式都不能把无法确认的进程显示为「已恢复」。

### 7.2 本机

- 交互由 `ptyhost` 托管。
- Headless/RPC 由 netd 进程宿主管理。
- Mac App 退出、崩溃或重新打开，原执行身份保持。
- Mac 睡眠后重新验证实际进程、审批期限和配额重置时间。
- netd 被杀后按真实宿主能力恢复。无法证明原进程存活时不得新建进程并冒充续接。

### 7.3 已有 netd 的远端

通过 §5.5 的 `PEER_AGENT` 调用远端 SessionManager。

- 远端完成 CLI 发现、登录判断、配置隔离、进程启动和配额读取。
- 远端 netd 是 Session 与 Broker 权威。
- 发起 Mac 只缓存授权范围内的状态。
- 唯一执行位置和 Broker 必须由真实远端节点响应确认。
- 手机提交路径直接投递远端 Broker，不经发起 Mac 中转。
- PTY 附着仍走原有 `PEER_PTY`，沿用控制权、回放、代次与撤销机制。
- Mac 关机时，只要远端 netd 和服务端链路可用，手机仍可完成审批。
- 原连接替换后先握手、再附着，不自动重新 Create。

### 7.4 零安装 SSH

复用 `mesh/sshcore/reverse_hook_tunnel.go:40–62、133–147、247–262、351–398` 的反向隧道。

```text
远端 CLI
    │
    │ 原生 HTTP Hook
    ▼
远端 loopback 临时端口
    │
    │ SSH ReverseHookTunnel
    ▼
本机 netd Hook listener
    │
    ▼
Adapter → Broker → EventBus → mesh/server
```

严格零安装模式：

1. 远端只有 sshd 和用户已有 CLI。
2. 不依赖远端预装 `airtty-hook-bridge`。
3. 不安装服务、后台自启动程序或持久插件。
4. 首个 Claude 路径优先使用其原生 HTTP hook，经反向隧道由本机 Adapter 翻译。
5. 本机 listener 只增加完整校验的厂商 hook 翻译入口，最终进入既有 `Broker.WaitApproval`。
6. 远端只使用临时、会话级配置。结束后清理。
7. 远端监听严格限制为 loopback，禁止公开绑定。
8. 反向隧道与 Agent 使用同一已认证 SSH 连接及受限授权。
9. SSH 服务端不允许反向端口转发时，受管审批能力不可用。
10. 原生 HTTP hook 的失败行为不能保证安全时，拒绝受管启动。

如果需要上传临时 bridge 才能完成某引擎的真实审批，应在能力描述中明确存在远端临时执行依赖，由 Claude 在 P3-03 审查其是否仍满足用户对零安装的定义。不得默默把它当作已验收的严格零安装路径。

#### 中断规则

- 连接中断时进入「正在重新连接」。
- 等待审批的 CLI 无法继续可靠绑定时，原审批按超时或 SessionEnded 处理。
- 原 SSH 已断且没有可靠的远端执行身份时进入 `lost`。
- 不在新 shell 中重新执行原命令。
- 无法确认的执行须显示「无法确认原任务是否仍在运行」，提供查看记录或用户明确发起的新运行入口。

#### P3-03 必测

- sshd 不允许反向转发。
- CLI 未安装或未登录。
- 临时配置目录不可写。
- 远端没有任何 AirTTY 可执行文件。
- 审批等待中断网。
- Mac 合盖超过审批期限。
- 重连后 shell 被替换。
- 两个远端并发审批，不串 Session、不串令牌。

### 7.5 远端托管程序

执行 P2-00 U4。

远端托管程序复用 netd 的进程管理和 `ptyhost` 组件，以 SSH exec 为接入方式。禁止维护另一套 PTY 帧、回放 ring 或输入仲裁。

`mesh/ptyhost/handle.go:3–11` 为接入边界。

按主机可关闭。部署前明确说明会在远端启动托管组件，并展示其运行范围。

必须具备：

- 远端程序来源与版本校验。
- 与现有设备或 SSH 用户身份绑定的访问控制。
- 原执行 ID、代次、连接重绑以及回放水位。
- 有界缓冲与明确的历史缺口。
- 重新连接后按原执行 ID 接管。
- 授权撤销和会话结束后的资源回收。
- 不修改系统网络配置。
- 不要求额外的云端服务。

#### 托管能力

| 能力 | 语义 |
|---|---|
| `hostedProcess` | SSH 断线、Mac 睡眠及 iPhone 被杀后，远端保留原进程和回放并允许接管 |
| `hostedApproval` | 远端拥有可验证的独立 Broker 身份，以及直接连接现有服务端的授权投递路径 |

两者是执行位置的运行时能力，不能仅根据本机控制协议支持 `agent.remoteHosted` 就推导两者均可用。

按 Q4，首版无独立远端 Broker 时：

- 远端程序可继续保持进程。
- 需要新审批时等待管理 Broker 恢复，或按期限安全拒绝。
- 不缓存无期限批准。
- 不能显示「Mac 离线仍可在手机审批」。

P3-03 单独验收部署、版本不匹配、受限账号、按主机关闭、远端暂存、断线、睡眠、iPhone 强退、同一执行重新接管以及等待审批期间的结果。

### 7.6 用户可见的中断状态

复用 `PLAN.md:261–271` 与 P2 终端状态。

| 实际情况 | 用户看到的状态 |
|---|---|
| 原执行已重新绑定 | 已恢复会话 |
| SSH 或 Mesh 临时中断 | 正在重新连接 |
| 依赖平台认证材料 | 需要重新认证 |
| 当前只有存档可看 | 上次画面 · 会话已结束 |
| P2 建立了替代 shell | 已建立新终端 |
| 仍由其他设备持有控制权 | 正在旁观 |
| 回放不完整 | 部分输出未能恢复 |
| 原 Agent 是否存活不明 | 无法确认原任务是否仍在运行 |
| 命令已提交但 Broker 离线 | 已提交，等待执行设备确认 |
| 托管进程仍运行，审批依赖 Mac | 等待管理设备恢复审批 |

从 Go 观察到状态变化到前台 UI 更新，P95 ≤500 ms。断线期间保留最后的可见输出，失去执行身份时立即禁止旧输入和旧审批继续生效。

---

## 8. 配额与续跑

**实现：P3-05，Go netd。P3-06 删除 Swift 计算与启动路径。验收：P3-05、P3-08。**

### 8.1 唯一配额计算

复用 `mesh/agent/quota.go`：

| 能力 | 代码 |
|---|---|
| 来源枚举 | `24–48` |
| 窗口模型 | `68–123` |
| 统一快照 | `133–147` |
| 快照合并 | `217–264` |
| Codex JSONL | `291、471` |
| Claude Hook | `559` |
| 终端文本 | `778` |

Swift 不再：

- 解析终端额度文本。
- 解析 Codex JSONL。
- 推断重置时间。
- 按自己的阈值决定暂停。
- 根据终端输出触发自动续跑。

配额键至少包含：

```text
ownerId
locationId
agentKind
credentialProfileId
providerId?
quotaBucketId?
```

当前 `mesh/netd/quota_control.go:38–46` 只有 `nodeID + agentKind`，不能区分账号和 profile。

### 8.2 QuotaSnapshot

扩展已有 `QuotaSnapshot`，保留 `fiveHour`、`weekly`、`remainingFraction`、`rateLimitResetAtUnixMs`、`contextUsedTokens`、`contextLimitTokens`、`sessionCostUSD` 等现有语义。

```text
QuotaSnapshot
  ownerId
  locationId
  agentKind
  credentialProfileId
  providerId?
  quotaBucketId?
  state                 known | limited | unknown | stale
  source
  sourceLabel
  observedAtUnixMs
  updatedAtUnixMs
  validUntilUnixMs?
  modelName?
  fiveHour?
  weekly?
  remainingFraction?
  rateLimitResetAtUnixMs?
  contextUsedTokens?
  contextLimitTokens?
  sessionCostUSD?
  exhausted
  autoResumeEligible
  reasonCode?
```

`QuotaWindow` 沿用：

```json
{
  "windowMinutes": 300,
  "remainingFraction": 0.25,
  "resetAtUnixMs": 1797134400000
}
```

- 剩余比例为 `[0,1]`。
- 未知字段省略，不使用零冒充未知。
- 上下文窗口、账号额度、Session 成本和临时限流分别表达。
- 不同账号、供应商、额度桶之间禁止合并。
- 同一桶的不同窗口分别比较观测时间和来源可信度。
- CLI 直接报告的限额与重置时间优先于启发式终端文字。
- 普通终端文字只能作为提示来源，未经可信信息确认不能直接触发自动执行。
- 额度耗尽使用原始值或权威限流事件判断，不使用四舍五入后的展示百分比。

`mesh/agent/quota.go:108–123` 当前通过展示百分比判断是否耗尽。必须增加剩余 `0.004` 等边界回归测试。

### 8.3 路由和事件

保留：

```text
GET  /v1/agent/quotas
GET  /v1/agent/autonomy/defaults
PUT  /v1/agent/autonomy/defaults
GET  /v1/agent/autonomy/sessions/{id}
PUT  /v1/agent/autonomy/sessions/{id}
DELETE /v1/agent/autonomy/sessions/{id}
GET  /v1/agent/resume/tasks
POST /v1/agent/resume/tasks/{id}/trigger
POST /v1/agent/resume/tasks/{id}/switch-engine
POST /v1/agent/resume/tasks/{id}/cancel
```

沿用 `mesh/netd/resume_control.go:21–24、56–60、347–434、447–588` 的设置、查询和用户动作入口。

提交配额耗尽和完成结果由 Go 执行层内部触发。现有允许任意客户端提交执行结果、`ResumeCommand` 或伪造可用引擎列表的接口必须移除或收紧到经过验证的内部生产者。

`POST /v1/agent/quotas/report` 当前处理原始终端和 hook 数据，见 `mesh/netd/quota_control.go:159–187、223–299`。P3-05 迁移所有来源到 Go 后删除其普通 App 控制面写入口。

配额初始视图由查询或 SSE 快照获得，后续通过 `quota.updated` 更新。禁止 Swift 轮询。

### 8.4 续跑状态与策略

保留 `mesh/agent/resume_scheduler.go:55–93、198–229、324–378` 的策略定义。

默认：

```text
approvalMode          balanced
quotaStrategy         same_engine_resume
defaultEngine         auto
fallbackOrder         claude, codex, gemini, agy, opencode
maxAutoRetries        5
fallbackBackoffSec    900
```

现有 `ScheduledResumeTask` 转为正式续跑计划的存储模型，保留原有策略含义，避免与 P4 编排 Task 混淆。

```text
ResumePlan
  resumePlanId
  ownerId
  sessionId
  sourceAttemptId
  sourceProcessGeneration
  runId?
  workspaceId?
  executionLocationId
  credentialProfileId
  agentKind
  reason
  strategy
  state
  resumeAtUnixMs?
  attemptCount
  maxAttempts
  launchRequestId?
  nextAttemptId?
  lastErrorCode?
  revision
```

```text
queued → dispatching → running → completed
   │          │            │
   ├──────────┴────────────┴──→ failed
   ├──→ pausedManual
   └──→ cancelled
```

- `same_engine_resume` 使用精确厂商引用恢复同一逻辑 Session。
- `manual` 仅建立待处理计划。
- `failover_chain` 必须是明确选择的策略。跨引擎切换创建新的引擎执行上下文，不把不同厂商会话引用互换。
- 跨引擎只交接用户允许的必要上下文。没有明确授权传递原任务内容时转人工确认。
- `scheduled`、`dispatching`、`running` 必须分别表达。

### 8.5 真正启动

现状：

- `mesh/agent/resume_scheduler.go:650–695` 先持久化 `dispatched`，再调用回调。
- `mesh/netd/resume_control.go:155–178` 的 `onResumeTaskDispatched` 只生成 `turn.working`，还将 TaskGoal 拼入摘要。

新流程：

```text
确认额度耗尽
 → 暂停对应逻辑任务
 → 持久化 ResumePlan
 → 等待真实重置条件
 → 重新检查额度、登录、授权、Workspace 和引擎能力
 → 事务分配 launchRequestId 与新 attemptId
 → SessionManager.Resume
 → 执行宿主确认进程实际启动
 → 持久化 running
 → 发布 resume.started
 → 依据真实 turn 结果完成计划
```

禁止使用合成思考事件冒充运行。

若旧进程仍然存活：

- 首先确认是否有已验证的原生继续命令。
- 有原生继续能力时在原 Attempt 内继续。
- 必须重启时先安全停止并确认旧进程结束。
- 无法确认时进入 `executionUnknown`，不启动替代进程。

### 8.6 调度器崩溃与幂等性

| 崩溃位置 | 重启后必须做什么 |
|---|---|
| 计划写入前 | 从已确认的耗尽状态重建或等待明确请求 |
| 计划已写，尚未派发 | 恢复原计划，不重复生成 |
| 已分配 launchRequestId，尚未启动 | 按原 ID 查询宿主，确认未启动后继续 |
| 进程已启动，尚未写 running | 通过原 ID 找回进程并补记 running |
| running 已写，事件未发布 | 从日志重放，不再次启动 |
| 实际启动状态不可确认 | 进入 `executionUnknown`，禁止自动重试 |
| 取消与派发同时发生 | 对同一计划事务仲裁，已启动时停止对应 Attempt |
| 重复触发、重复唤醒、重复 WS | 同一计划和派发身份只执行一次 |

复用 `ResumeScheduler` 的定时、回退、重试次数和策略选择。

将需要与启动意图原子更新的调度状态迁入 §1.7 的数据库。旧 JSON 中缺少完整身份和执行绑定的记录不得直接作为可执行命令恢复。

**P3-05 必须用真实进程证明**：在宿主成功启动、调度器尚未记录成功的窗口杀掉调度器并重建，最终存在一个有效执行实例，副作用只发生一次。

---

## 9. Swift 消费面与用户体验

**实现：P3-06a 负责共享客户端和首个启动入口，P3-07 负责审批体验，P3-06 负责全量迁移与删除。验收：对应卡、P3-08。**

### 9.1 分层

| 层 | 责任 |
|---|---|
| SSHMonCore | 共享 DTO、Agent 客户端协议、订阅与投影、动作状态、测试替身 |
| SSHMonSSHMac | netd socket 传输、平台凭据与既有 MeshIPC 接入 |
| iOS / MAS runtime | cbridge 传输、已授权远端代理、系统生命周期 |
| macOS App | 启动入口、终端附着、菜单栏、快捷操作、状态展示 |
| iOS App | 收件箱、锁屏通知动作、设备签名与完整审批页 |
| Watch | 按 Q7 使用配对通知或另行裁定的独立目标 |
| SwiftTerm | P2 字节解析、渲染与输入编码，不依赖 Agent 业务模型 |

### 9.2 公共 Swift protocol

```swift
public protocol AirTTYAgentService: Sendable {
    func discover(
        _ request: AirTTYAgentDiscoverRequest
    ) async throws -> AirTTYAgentDiscoverResponse

    func create(
        _ request: AirTTYAgentCreateRequest
    ) async throws -> AirTTYAgentSessionSnapshot

    func list(
        _ request: AirTTYAgentListRequest
    ) async throws -> AirTTYAgentSessionPage

    func session(
        _ ref: AirTTYAgentSessionRef
    ) async throws -> AirTTYAgentSessionSnapshot

    func attach(
        _ request: AirTTYAgentAttachRequest
    ) async throws -> AirTTYAgentAttachment

    func detach(
        _ request: AirTTYAgentDetachRequest
    ) async throws

    func send(
        _ request: AirTTYAgentSendRequest
    ) async throws -> AirTTYAgentSendReceipt

    func cancelTurn(
        _ request: AirTTYAgentCancelTurnRequest
    ) async throws

    func stop(
        _ request: AirTTYAgentStopRequest
    ) async throws -> AirTTYAgentSessionSnapshot

    func resume(
        _ request: AirTTYAgentResumeRequest
    ) async throws -> AirTTYAgentSessionSnapshot

    func updates(
        for scope: AirTTYAgentScope
    ) async -> AsyncStream<AirTTYAgentState>

    func approval(
        id: String
    ) async throws -> AirTTYApprovalDetail

    func submit(
        _ decision: AirTTYDecisionSubmission
    ) async throws -> AirTTYDecisionResult

    func quotas(
        _ request: AirTTYQuotaQuery
    ) async throws -> AirTTYQuotaResponse
}
```

现有 `CanonicalAgentEvent`、`CanonicalApprovalEnvelope` 等模型优先原位升级或迁移。最终仅保留一份公开结构及一份解码规则。

`AirTTYDecisionResult`：

```swift
public enum AirTTYDecisionResult: Sendable {
    case submitted(AirTTYSubmissionReceipt)
    case resolved(AirTTYBrokerReceipt)
    case alreadyDecided(AirTTYBrokerReceipt)
}
```

审批错误必须可区分过期、授权撤销、执行结束、提交未发送和等待 Broker 确认。

### 9.3 连接、握手和订阅

复用：

- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYControlNegotiator.swift:21–31、64–101、117–128、156–201`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYSSEReader.swift:9–27、39–46`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionService.swift:6–17、45–48`

当前 negotiator 只跟踪一个 `/v1/conn/events` 响应。P3-06a 扩展为可按流身份跟踪连接 SSE 和 Agent SSE。

- 继续共用单次并发握手。
- 实例变化时关闭失效实例所属的全部流。
- 保留已协商 `upgradeRequired` 的停止重试和显式 `renegotiate()` 行为。
- 不新增独立 daemon 保活循环、SSH 重连器或版本比较器。
- Agent SSE 的恢复使用已有连接状态与同一退避策略。只中断 Agent SSE 时允许恢复其自身订阅，不得影响仍正常的终端。
- 一次用户动作对应一个请求 ID。网络错误后按原请求 ID 查询与恢复。
- UI 不直接处理原始 SSE 帧或推导审批权限。

### 9.4 「启动 Agent」体验

启动界面至少提供：

- 位置。
- 工作目录或 Workspace。
- 引擎。
- 交互或 headless 用途。
- 当前运行保证以及适用的权限模式。
- 版本、登录状态、额度和不可用原因。

正常路径：

```text
选择位置与引擎
 → 创建受管 Session
 → 显示启动进度
 → 附着原 PTY 或展示结构化时间线
 → 显示运行、等待审批或需要认证
```

不重复要求用户填写已保存的主机、SSH 身份、工作目录和登录信息。

能力不足时，普通终端入口必须明确告知：

> 普通终端不提供 AirTTY 审批、跨设备接管和自动续跑保证。

普通终端不能继承受管标识。

### 9.5 审批卡

审批卡必须能回答以下五个问题：

1. 哪个 Agent 请求处理。
2. 在哪台机器、哪个工作区。
3. 准备执行什么动作。
4. 可能影响什么。
5. 决定是否已被采用，动作是否实际执行。

Mac 内联审批、菜单栏快速审批、iPhone 审批页与 Watch 通知使用同一业务字段和风险规则。

完整审批卡：

- 引擎名称与目标设备。
- Workspace 或已验证目录。
- 等宽命令原文或可展开的实际工具参数。
- 风险等级与解释。
- 截止倒计时。
- 当前审批状态。
- 允许本次、拒绝、本工作区总是允许。

只展示允许的动作。Workspace 授权不适用时不提供可点击的该项。

高风险操作需要完整上下文，无法读取时允许拒绝，禁止盲目批准。

审批成功后，其他端按 `approvalId` 定位并移除对应待办。不得按 `sessionId` 批量清除其他并发审批。

### 9.6 锁屏与 Watch

沿用 `App/iOS/PushNotificationCoordinator.swift:61–96、384–405、418–440` 的通知分类和动作分派。

| 风险 | 锁屏允许 | 锁屏拒绝 | Watch | 完整 App |
|---|---|---|---|---|
| 普通可单次审批 | 系统认证后可用 | 可用 | 单次允许、拒绝 | 完整详情 |
| Tier C / high / critical | 不提供 | 可用 | 查看提醒、拒绝或转手机 | 查看完整上下文后处理 |
| Workspace 授权 | 不提供 | 不适用 | 不提供 | 完整审批卡确认 |

锁屏动作流程：

```text
系统交付通知动作
 → 持久化待处理动作引用
 → 恢复当前认证身份
 → 查询审批最新状态
 → 校验风险、期限和可用动作
 → 使用已注册设备身份签名
 → 保存同一 submissionId 的待发送记录
 → 提交
 → 等待 BrokerReceipt 或明确显示暂未确认
```

- 不根据通知正文拼装一项新的待审批动作。
- 不使用匿名测试签名密钥代替已注册设备身份。
- 同一动作已有系统认证且会话凭据仍有效时，不再要求 App 内重新登录或进行第二次同类认证。
- 设备锁定导致密钥或受保护数据不可访问时明确要求打开 App，禁止降级为无签名决定。
- 系统给予的后台执行时间不足时，保存未完成状态。前台恢复后自动对账。
- 快速回复不能隐式变成拒绝。

必须消除以下现状：

- `App/iOS/Cockpit/CockpitInboxStore+DemoAndHelpers.swift:26–45、55–57、71–86` 从通知内容合成审批。
- `App/iOS/Cockpit/CockpitModels.swift:180–195` 将未知状态回退为 pending。
- `App/iOS/Cockpit/CockpitInboxStore.swift:157–177、234` 提交后过早移除待办。
- `App/iOS/Cockpit/MobileAppModel+Cockpit.swift:196–209` 将回复映射为拒绝。

### 9.7 可量化的体验指标

以下为建议冻结的 P3 指标。均要使用真实进程和设备记录时间点。

| 指标 | 目标 | 验收卡 |
|---|---|---|
| 本机审批卡出现 | Broker pending 事务提交到 Mac 首帧可操作，P95 ≤300 ms | 04、07 |
| 本机审批结果反馈 | 点击后进入提交状态 ≤100 ms，Broker 本机终态到撤卡 P95 ≤300 ms | 07 |
| 跨设备审批出现 | 正常网络下 Broker 建立审批到前台 iPhone 可操作，P95 ≤2 s | 04、07 |
| 服务端提醒入队 | 收到 ingest 到事务落盘并唤醒通知 outbox，P95 ≤500 ms | 04 |
| 跨设备撤卡 | 正常网络下 Broker 最终提交到其他在线前台设备撤卡，P95 ≤2 s | 04、07 |
| 锁屏动作提交 | 系统交付动作且认证完成到服务端可靠保存，P95 ≤3 s | 07 |
| Broker 在线时手机决定生效 | 服务端接收决定到 Broker 回执，P95 ≤2 s | 04 |
| 重连对账 | 控制面恢复且认证可用后，100 条未决项以内 P95 ≤3 s 完成快照 | 02、06a |
| 过期处理 | 前台审批操作在截止后 ≤1 s 禁用。Broker 不接受任何过期批准 | 04、07 |
| 重复审批卡 | 同一真实工具调用为 1 张，重复通知不增加数量 | 04、07 |
| 重复 SSH 认证 | 已认证连接有效期间，发现、启动、附着、配额读取新增认证提示为 0 | 03、06a |
| 断线状态更新 | Go 报告状态变化到前台 UI，P95 ≤500 ms | 03、06a |
| 账号切换 | 完成身份切换后的第一帧无旧账号审批、配额或 Session | 06、07 |

测量条件：

- 本机使用 Release 构建，每项至少 100 次。
- 跨设备使用真实 Mac、iPhone，记录设备、系统、网络、RTT 和服务端版本，正常网络路径至少 50 次。
- 锁屏至少验证 30 次动作，覆盖已运行、后台、冷启动、通知重复、网络中断和 App 在提交期间退出。
- Watch 使用真实配对设备，至少 10 次低风险决定，以及高风险不可直接允许的证据。
- 统计 P50、P95、最大值、失败数和未确认数。失败样本不能直接从分母删除。
- 跨机器计时需要校准时钟误差。无法保证时钟可比时分别报告各段耗时与同设备端到端耗时。

APNs 交付受平台和网络影响，不承诺固定最大送达时间。正常网络下另记录提醒送达率、P95 和未送达样本，建议目标为 50 次中至少 49 次在 10 秒内到达。

**可靠性硬指标**：

- 系统已经交付的锁屏审批动作，100% 有明确终态、可查询的已提交记录或可见的失败结果。
- 无重复执行、无错误批准、无静默丢失。
- 未收到推送时，前台打开或重新联网后 100% 恢复仍有效的待审批。
- 通知已处理但系统未及时移除时，点击旧通知不得产生新决定。

### 9.8 页面产出流程

P3-06a 的启动入口与 P3-07 审批卡遵守 `PLAN.md:124–144`。

- 先提交流程说明、错误与离线状态。
- SwiftUI 原型，假数据，导出本地 PNG。
- macOS、iPhone，必要时 iPad，浅色/深色与默认/大字号。
- 按仓库 Apple Design 技能审查五个维度，Critical、High 为 0。
- Claude 与用户批准原型后接入真实数据。
- 真机截图和原型对照，验证 VoiceOver、键盘、触控和减弱动效。
- Watch 镜像通知以平台允许的呈现方式验证信息、动作与风险限制。

---

## 10. Golden 与契约测试

**定义：P3-00，Claude。实现与维护：agy 各责任卡。验收：Claude 契约审查及 P3-08。**

### 10.1 唯一跨语言样本集

沿用 `P1-00-interface.md:117–119、142、182` 与 `P2-11-interface.md:95–103`。

```text
mesh/conn/testdata/contract/p3/
  catalog/
  sessions/
  events/
  approvals/
  inbox/
  quota/
  resume/
  peer/
  errors/
  signatures/
```

五引擎原始样本继续放在现有对应 Adapter 的 `testdata/` 下。厂商原始 JSON 不进入 Swift 生产模型。

规则：

1. 每条新增或变更的路由、每个方法至少一份代表请求与响应。
2. 无 body 和 204 的样本使用 JSON `null` 占位。
3. SSE 业务 payload 使用 JSON golden，另有完整帧样本验证 `id/event/data` 与空行。
4. Go 与 Swift 读取同一批仓库文件。
5. 结构比较忽略 JSON 对象键顺序，数组顺序和数值语义必须一致。
6. 签名输入按字节比较，包括 LF、UTF-8、空字段、大小写和是否存在尾换行。
7. 金样使用固定 UUID、固定时间、固定测试密钥和虚构路径，禁止使用真实 credential 或生产命令。
8. 新增、删除 golden 时，同一契约变更同步更新 Go 注册表、Swift 类型注册表、分类计数和总数。
9. 不通过放宽严格解码、删除数量断言或忽略未知枚举绕过契约。
10. 执行方不得自行批量重录 golden 使当前实现通过。变更需要 Claude 审核语义。

### 10.2 必需测试集合

| 目录 | 必须覆盖 |
|---|---|
| `catalog` | 五引擎顺序、未安装、未登录、未知版本、能力不足、RPC 与 PTY 不同能力 |
| `sessions` | Create、List、Get、Attach、Detach、Send、Stop、Resume、同 ID 重放、相同 ID 不同参数、旧 Attempt |
| `events` | 全部事件 kind、快照、快照中断、游标过旧、实例变化、重复事件、历史压缩、慢订阅 |
| `approvals` | 六种状态、允许、拒绝、自动决定、过期、撤销、并发工具、工作区授权、作用域收紧 |
| `inbox` | requested、submitted、resolved、命令 WS、pull、ACK、回执、迟到提交、重连超过 64 条 |
| `quota` | 已知、未知、限流、过期、双窗口、无重置时间、profile 隔离、显示舍入边界 |
| `resume` | 计划、派发、启动成功、崩溃恢复、取消、过期引用、无法确认执行 |
| `peer` | PEER_HELLO、PEER_AGENT、能力缺失、连接替换、越权拒绝、远端实例变化 |
| `errors` | §4.9 全部错误，三种升级目标，协议格式错误，未知状态 |
| `signatures` | 签名规范字节、已知公私钥、正确签名、每个绑定字段被篡改、错误设备、错误域、过期与重放 |

每个引擎至少提供：

```text
真实启动记录
真实结构化输出
工作轮次完成和失败
真实工具调用请求
允许后的厂商回复
拒绝后的厂商回复
超时或桥失联结果
恢复引用
配额读取或明确不可用原因
```

### 10.3 测试替身

接口冻结时同时确定以下替身的可测试行为：

| 替身 | 可控制行为 |
|---|---|
| FakeClock | 时间推进、截止、休眠唤醒、服务端与 Broker 时钟差 |
| FakeCommandRunner | 二进制、版本、help、登录状态、单项超时 |
| FakeProcessHost | 启动成功、未启动、启动后崩溃、原实例查找、未知状态 |
| FakePTYHandle | P2 原有附着、退出、回放缺口与代次变化 |
| FakeStructuredTransport | NDJSON 分片、RPC 请求、无效响应、取消、进程退出 |
| FakeEventStore | 事务失败、日志压缩、快照中断、重放 |
| FakeBrokerDelivery | WS 丢包、重复、乱序、ACK 丢失、回执丢失 |
| FakeNotificationDelivery | APNs 失败、重复、迟到、无设备、撤卡失败 |
| FakeAgentService | Swift UI 的确定性 Session、审批、配额和离线状态 |

接口卡给出契约与测试向量，执行卡第一个接口提交补齐可编译的替身和测试。未经审核不得先写完整后端再倒推接口。

### 10.4 安全结构测试

- 用特征字符串作为密码、私钥、hook token、厂商 secret、命令敏感参数。
- 扫描所有 IPC 响应、SSE、APNs、服务端投影、日志、错误、诊断、持久化 outbox。
- 受授权的完整审批详情属于单独白名单，仅允许指定接收方读取。
- 不允许在普通列表、通知或诊断中出现原文。
- 验证未知字段、重复关键字段、非规范 ID、缺失 `allow`、不合法时钟及错误签名全部失败关闭。
- 验证未协商能力时没有任何启动、审批、停止或授权副作用。
- 验证 Agent 子系统故障不破坏 P1/P2 已有连接与终端保证。

---

## 11. 删除清单

**实现：P3-01、02、03、04、05、06。最终验收：P3-08。**

以下清单覆盖生产代码及旧测试引用。迁移测试行为后再删除旧接口。文档中对删除目标的历史记录不参与生产符号检查。

### 11.1 Swift 必删符号

| 符号 | 现状证据 | 责任卡 |
|---|---|---|
| `AgentCLICatalog` | `SSHMonCore/Agent/AgentDiscoveryModels.swift:60–61、120–164` | 06 |
| `BotCLIInvocationBuilder` | `SSHMonCore/Bot/BotCLIInvocationBuilder.swift:30` | 06 |
| `BotCLIInvocation` | 同文件 `:5` | 06 |
| `BotCLIStreamParser` | `SSHMonCore/Bot/BotCLIStreamParser.swift:66、342` 及 `+Adapters`、`+FieldHelpers` | 06 |
| `BotCLIRunner` | `SSHMonSSHMac/Bot/BotCLIRunner.swift:10、182、247` 及 `+Process` | 06 |
| `LocalAgentDiscovery` | `SSHMonSSHMac/Quota/LocalAgentDiscovery.swift:24、66、127` | 06 |
| `RemoteAgentDiscovery` | `SSHMonSSHMac/Quota/RemoteAgentDiscovery.swift:14–20、58–85` | 06 |
| `AgentQuotaTextParser` | `SSHMonCore/Diff/AgentQuotaTextParser.swift:5` | 06 |
| `LocalCodexQuotaReader` | `SSHMonSSHMac/Quota/LocalCodexQuotaReader.swift:10` | 06 |
| `RemoteQuotaProbe` | `SSHMonSSHMac/Quota/RemoteQuotaProbe.swift:9、42` | 06 |
| `mergedPATHPrefix` | `SSHMonCore/Bot/BotCLIInvocationBuilder.swift:399` | 06 |
| `claudePermissionMode` | 同文件 `:334` | 06 |
| `codexExecApprovalArgs` | 同文件 `:342` | 06 |
| `codexResumeConfigArgs` | 同文件 `:350` | 06 |
| `geminiApprovalMode` | 同文件 `:361` | 06 |
| `agyMode` | 同文件 `:369` | 06 |
| `TerminalApprovalRegistry` | `App/macOS/Terminal/Session/TerminalApprovalRegistry.swift:10` | 06 |
| `workspaceAllowedRules` | `App/macOS/Workbench/WorkbenchState.swift:172` | 06 |
| `agentSessionEnv`、`fetchSessionEnv` | `SSHMonSSHMac/MeshIPC/MeshIPCClient+AgentBroker.swift:28、184–190`，`WorkbenchBrokerCoordinator.swift:155–159` | 06 |
| `agentPendingApprovals` | `SSHMonSSHMac/MeshIPC/MeshIPCClient+AgentBroker.swift:8、39、128` | 06 |
| `AgentSessionEnvRequest` | `SSHMonCore/Agent/AgentProtocolModels.swift:334` | 06 |
| `claudeSetupCommand`、`copyClaudeSetupCommand` | `App/macOS/Settings/General/AutonomyAndQuotaSettingsView.swift:110–123、180` | 06 |

表中 `SSHMonCore/` 和 `SSHMonSSHMac/` 均相对于 `Packages/SSHMonKit/Sources/`。

### 11.2 必须迁移的 Swift 调用方

| 当前代码 | 迁移要求 |
|---|---|
| `App/macOS/Workbench/WorkbenchBrokerCoordinator.swift:33、47–78` | 删除 1.2 秒轮询及 `sinceSeq` 手动推进，使用共享事件投影 |
| `App/macOS/Workbench/WorkbenchBrokerCoordinator.swift:171、189、212–221` | 删除任意业务 ID 到 UUID 的哈希转换 |
| `App/macOS/App/AppModel+WorkbenchSessions.swift:95–109` | 删除普通 PTY 自动注入 Hook 环境 |
| 同文件 `:246–279` | 删除 Swift 工作区授权和按 Session 清除全部审批 |
| `App/macOS/App/AppModel+Workbench.swift:269–275` | 屏幕提示不再合并为正式审批 |
| `App/macOS/Workbench/Bots/WorkbenchBotStore+Execution.swift:214–251` | 通过 SessionManager 运行 headless |
| `App/macOS/Workbench/Bots/WorkbenchBotStore+TerminalSync.swift:30–46` | 通过 SessionManager 创建交互会话 |
| `App/macOS/Workbench/Bots/WorkbenchBotStore+Resume.swift:81、191、326` | 删除 Swift 自行识别耗尽、调度与重启 |
| `App/macOS/Workbench/Quota/WorkbenchQuotaCoordinator.swift:197、257、288` | 只消费 Go 配额 |
| `App/macOS/Settings/General/AutonomyAndQuotaSettingsView.swift:24–32、77` | 删除客户端配额计算和手工修改全局配置路径 |
| `App/iOS/Cockpit/MobileServerAPIClient+Cockpit.swift:35–45、76–91、104–122` | 正确区分提交和终态，删除不存在的 autopilot 服务端调用 |
| `App/iOS/Cockpit/CockpitInboxStore+DemoAndHelpers.swift:89–120` | 删除服务端接口不存在时伪造已排队的处理 |

`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalHints.swift:5–58` 的 `ApprovalHint` 和 `QuotaHint` 保留为 P2 普通终端的只读提示。

不得通过改名保留原有 Swift 厂商解析、PATH、正式审批或续跑状态机。

### 11.3 Go 必删符号与路径

| 符号或路径 | 替代 | 责任卡 |
|---|---|---|
| `builtinTransportSpecs` 独立硬编码引擎表 | Registry 派生的唯一 Catalog | 01 |
| `ensurePluginDirs`、`ensureGitExcludeBlock` 及相关仓库插件安装链 | agy 会话级隔离或已验 ACP | 01b |
| `handleControlAgentLocalPTY`、`agentCreateLocalPTYRequest` | SessionManager.Create | 02、06 |
| `handleControlAgentSessionEnv` | Go 内部 Attempt 专属配置 | 02、06 |
| `handleControlAgentApprovalsPending` | EventBus 快照与增量 | 04、06 |
| `agentEventRingCapacity`、`agentEventSubBuffer` 旧 Agent 权威 ring | 持久化事件日志和有界订阅 | 02 |
| `runSubscriberPump` 的旧 Agent 事件复制链 | EventStore 提交后通知 | 02 |
| `snapshotM5Transcript` | 正式 Agent transcript 投影 | 02 |
| `onResumeTaskDispatched` | 调用 SessionManager.Resume 的真实执行流程 | 05 |
| `handleControlAgentQuotasReport` 的普通 App 上报入口 | Go 内部额度生产者 | 05 |
| `/v1/agent/local-pty` | `/v1/agent/sessions` | 02、06 |
| `/v1/agent/session-env` | Go 内部 Hook 绑定 | 02、06 |
| `/v1/agent/approvals/pending` | `/v1/agent/events` | 04、06 |
| `/v1/agent/quotas/report` | Go 内部额度采集 | 05、06 |

现有实现位置：

- `mesh/netd/agent_broker_control.go:25–28、205–235、566–574、693–775`
- `mesh/netd/agent_local_pty_control.go:13–26、62–140`
- `mesh/netd/resume_control.go:155–178`
- `mesh/netd/quota_control.go:159–161、223–265`
- `mesh/netd/m5_control.go:154–160、245–282`

保留 Go `PrepareSession`、`Registry.SelectTier`、`Broker`、`PolicyEngine`、`ResumeScheduler`、`path_resolver` 及五引擎已有可复用解析器。要求证明生产调用链已经接通。

### 11.4 P4 删除前必须迁出的能力

`mesh/netd/m5_control.go:154–160` 当前注册：

```text
/v1/agent/transports
/v1/agent/sessions/.../transcript
/v1/agent/quotas
/v1/agent/quotas/report
```

P3 内必须把需要保留的能力迁出 M5 生命周期。

| 能力 | 迁入位置 |
|---|---|
| Catalog 与 transport 描述 | Agent Catalog |
| Transcript 与统一条目 | Agent EventStore / transcript 投影 |
| 配额查询 | Agent quota 服务 |
| Agent IPC 注册 | 正式 Agent 控制路由 |
| Swift 结构化 transcript 类型及脱敏 | SSHMonCore/Agent 或其共享模型目录 |

Swift 当前 `SSHMonCore/Ecosystem/StructuredTranscriptModels.swift:5、19、99–119、190` 与 `StructuredTranscriptSanitizer.swift:7` 的有效能力迁出后再由 P4 删除 Ecosystem。

`mesh/cmd/airtty/ecosystem.go:328` 已有 transcript 调用，应迁到正式 Agent API，保留相应行为测试。

### 11.5 Git 验收

P3-08 在仓库根目录执行：

```sh
git grep -n -w -E \
'AgentCLICatalog|BotCLIInvocationBuilder|BotCLIInvocation|BotCLIStreamParser|BotCLIRunner|LocalAgentDiscovery|RemoteAgentDiscovery|AgentQuotaTextParser|LocalCodexQuotaReader|RemoteQuotaProbe|mergedPATHPrefix|claudePermissionMode|codexExecApprovalArgs|codexResumeConfigArgs|geminiApprovalMode|agyMode|TerminalApprovalRegistry|workspaceAllowedRules|agentSessionEnv|fetchSessionEnv|agentPendingApprovals|AgentSessionEnvRequest|claudeSetupCommand|copyClaudeSetupCommand' \
-- App Packages/SSHMonKit
```

```sh
git grep -n -w -E \
'builtinTransportSpecs|ensurePluginDirs|ensureGitExcludeBlock|handleControlAgentLocalPTY|agentCreateLocalPTYRequest|handleControlAgentSessionEnv|handleControlAgentApprovalsPending|agentEventRingCapacity|agentEventSubBuffer|runSubscriberPump|snapshotM5Transcript|onResumeTaskDispatched|handleControlAgentQuotasReport' \
-- mesh
```

```sh
git grep -n -F \
-e '/v1/agent/local-pty' \
-e '/v1/agent/session-env' \
-e '/v1/agent/approvals/pending' \
-e '/v1/agent/quotas/report' \
-- App Packages/SSHMonKit mesh
```

```sh
git grep -n -F '/api/v1/autopilot/runs' \
-- App/iOS Packages/SSHMonKit
```

以上均要求零匹配。若要保留旧路由拒绝测试，其旧路径样本集中放在明确登记的负向协议 fixture 中，由 Claude 审核后单独统计，不得残留生产调用。

检查 `scripts/unwired-allowlist.txt:18–21`：

- 删除 `onCustomTurnStream` 的生产注入路径。
- `onOpenAutonomySettings` 两处接通实际设置入口或删除。
- 删除 `onCopyClaudeSetupCommand` 及手工配置复制功能。

对应 allowlist 条目必须清零。其他阶段的既有条目按原卡处理。

```sh
./scripts/check-unwired-hooks.sh
```

必须通过。

不提前删除 `sendTextToActiveWorkbenchTerminal` 的全部非 P3 调用。P3 提供 `SessionManager.Send`，P4-01 完成替代契约后按 `PLAN.md:368` 和 P4 卡迁移剩余 Diff、CI、AIOps 调用。

---

## 12. 卡与契约对应

### 12.1 建议拆卡

建议保留现有主编号，仅增加 **P3-06a**。共 **9 张实现卡 + 1 张总验收卡**，P3-00 单独作为接口卡。

不按每个引擎、每条路由、每个数据库表或每个平台继续增加主卡。

| 卡 | 唯一目标 | 依赖 | 契约章节 | 验收核心 |
|---|---|---|---|---|
| P3-01 | 建立唯一 Catalog，完成 Claude Code Adapter | 00 | §2、§3 | Claude 真实发现、隔离配置、阻塞入口、结构化流、恢复引用 |
| P3-02 | 建立可持久恢复的本机 Agent 运行时 | 01 | §1、§4、§5 | SQLite、幂等启动、交互和 headless、EventBus、真实执行与重同步 |
| P3-04 | 建立唯一、可可靠投递的审批链 | 02 | §6 | Broker、服务端、签名、WS、ACK、回执、终态唯一性 |
| P3-06a | 打通首个引擎的共享客户端与启动入口 | 02 | §4、§5、§9 | Mac 创建、附着、订阅、恢复，Swift 客户端契约和真实界面 |
| P3-07 | 完成跨设备审批体验 | 04、06a | §6、§9 | Mac、iPhone、Watch、锁屏、并发决定和出现撤卡时延 |
| P3-03 | 完成三种远端运行保证 | 04、06a、07 | §4、§5、§7 | 远端 netd、零安装 SSH、远端托管程序及各自故障测试 |
| P3-01b | 将首个闭环验证过的能力扩展到其余四引擎 | 03、04、06a、07，且通过 G3 | §2、§3 | 四引擎逐维能力证据，无静默降级 |
| P3-05 | 统一配额与真实续跑 | 01b、02 | §8 | 五引擎额度来源、暂停、重启、崩溃不重复 |
| P3-06 | 完成所有 Swift Agent 调用方迁移和旧实现删除 | 01b、05、06a、07 | §9、§11 | Bot、发现、配额、旧 Broker 轮询、环境注入和 allowlist 清理 |
| P3-08 | 阶段 3 总验收 | 上述全部 | 全文 | 真实 CLI、真机、远端、故障矩阵、删除与完整门禁 |

全部实现卡由 agy 执行，Claude 审查。P3-08 由 Claude、agy 和用户按真实设备条件联合完成。

### 12.2 合并理由

1. Catalog、版本能力和 Claude Adapter 是同一个引擎接入目标。
2. SessionManager、执行身份和日志必须共享事务边界，合在一张运行时卡内验收。
3. Broker、inbox、命令重投和回执共同决定一次审批是否可靠，拆开容易出现各段通过但链路未通。
4. P3-06a 提前提供真实客户端和启动入口，避免等待四引擎迁移后才能验证手机审批。
5. P3-03 保留三种远端模式的独立测试矩阵，遵守 P2-00 U4 不额外增加主卡的裁定。
6. 四个后续 Adapter 使用冻结接口并行实施，共用一个一致性目标。
7. 配额和续跑必须以真实暂停、重新执行和重启对账共同验收。
8. P3-06 专门完成迁移与删除，避免把删除工作分散到无法追踪的后续阶段。

大卡可以分内部工作包与提交，不另增加总表任务号。每张跨模块卡建立独立 `progress.md`，明确文件归属、已完成测试及剩余调用链。

### 12.3 纵向验收门

验收门是前序卡的通过条件，不是新增任务卡。

#### G1 · 本机 Claude

P3-01、P3-02 完成后：

- 真实 Claude 交互 PTY 启动。
- 真实 headless 至少完成一轮。
- Hook 实际进入 Broker，明确阻塞与拒绝路径。
- Session、Attempt、PTY、厂商引用能分别定位。
- App 被杀后原进程与输出可重新附着。
- 同一启动请求并发和重放不产生第二个进程。
- 事件溢出和快照中断后可恢复。

#### G2 · 手机审批

P3-04、P3-06a、P3-07 完成后：

- Mac 发起真实工具调用。
- 手机锁屏允许后原 CLI 继续。
- 手机拒绝后实际副作用不存在。
- 手机离线时 Mac 可处理。
- 两端同时相反决定，只有一个生效。
- 已提交决定、最终回执和工具实际结果能区分。
- 回执丢失、重复通知、提交后 App 被杀均能够对账。
- Watch 实机验证符合 Q7 裁定。

#### G3 · Claude 完整纵向闭环

P3-03 完成后：

- 本机交互与 headless 已通过 G1、G2。
- 远端已有 netd 实际启动与审批。
- 严格零安装远端的 Claude 审批回到 Mac 和手机。
- 远端托管程序的断线、睡眠与重新接管独立通过。
- 远端执行未出现重复认证、错误 Agent 接管或旧审批进入新进程。

**G3 未通过，不开始其余四引擎的完整扩展。**

#### G4 · 五引擎与真实续跑

P3-01b、P3-05、P3-06 完成后：

- 五个引擎均有真实进程证据。
- 每项能力声明与证据一致。
- 自动续跑产生真实的新执行或经验证的原生继续。
- 调度器崩溃不重复启动。
- Swift 不再持有重复实现。
- P4-00 删除旧 M5 后不会破坏 Agent 的正式功能。

### 12.4 并行规则

- P3-02 期间可以并行开发 P3-06a 客户端测试替身、P3-07 原型和 P3-04 服务端独立测试，但不得提前宣告正式闭环。
- P3-03 内部按 Mesh、零安装 SSH、托管程序分文件执行。
- P3-01b 按四个 Adapter 目录并行，公共 ACP、transport 和协议类型由指定负责人独占。
- P3-05 开始前只允许定义配额字段和测试样本，不提前实现未经纵向验证的自动派发。
- 共享类型、协议错误、能力表、数据库迁移由主负责人统一整合。
- 检查 `cards/ACTIVE.md`，两个子任务不得并发修改同一文件。
- 每卡最多返工一轮，第二轮仍未通过时由 Claude 修订契约或重新拆卡。

---

## 13. 冻结条件与阶段验收

### 13.1 P3-00 冻结条件

以下全部满足，Claude 才可标记已冻结：

- [ ] 用户完成 Q1–Q9 裁定，或明确将某项授权 Claude 裁定。
- [ ] P2-08 满足 `TASKS.md:58` 的正式阶段依赖，或用户明确允许提前冻结。
- [ ] Workspace、Session、Run、ExecutionAttempt 身份与 P4-01 边界通过审查。
- [ ] 五引擎能力维度、版本范围表示法、降级规则通过审查。
- [ ] `AgentAdapter`、SessionManager、EventBus 和 Swift protocol 类型能够形成无循环依赖的实现。
- [ ] 审批状态机、签名字节、BrokerReceipt 和并发裁定流程通过失败场景审查。
- [ ] 四种运行模式的真实保证和不保证事项均已确认。
- [ ] P2-11 兼容性、能力增量、对端业务流和 cbridge 入口已确认。
- [ ] SQLite 事务边界、启动幂等和崩溃对账规则已确认。
- [ ] 真实审批、锁屏、Watch、断线和性能验收口径已确认。
- [ ] 跨语言 golden 目录、注册规则、负向样本和测试替身已确认。
- [ ] P3-06a 及其余依赖调整已经同步到 TASKS。
- [ ] P3-08 的实际设备、CLI 版本与远端测试环境有明确安排。
- [ ] P4-00 删除前需要迁出的能力已经列入对应实现卡。

冻结后，执行方只能在已明确的范围内补充实现细节。修改 wire 字段、动作授权范围、生命周期、能力名或安全降级规则时必须先提交契约质询。

### 13.2 全阶段真实冒烟

P3-08 交付 `scripts/agent-smoke.sh`。

阶段 3 最低真实冒烟矩阵：

| 引擎 | 交互启动 | Headless 一轮 | 需审批的真实命令 | 允许 | 拒绝 | 配额读取 | 恢复能力 |
|---|---|---|---|---|---|---|---|
| Claude Code | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 |
| Codex | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 |
| Gemini CLI | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 |
| agy | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 |
| OpenCode | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 | 必测 |

每次记录：

```text
agentKind
CLI version
executable fingerprint
executionMode
deploymentMode
selectedTier
capabilities
sessionId
attemptId
approvalId
真实副作用验证
exitCode
evidencePath
```

允许、拒绝、超时和断线都使用一次性测试目录中的安全标记文件或等价可观察行为。

- 允许后验证预期副作用发生一次。
- 拒绝后验证无副作用。
- 必须失败关闭的超时和断线验证无副作用。
- 不能以仅收到 JSON、仅看到审批卡或仅返回 200 作为审批通过证据。

不支持的能力必须准确报告。没有能力时的正确降级可以通过降级测试，但不能替代 PLAN 中对应的一等支持验收。受影响目标需明确记为未完成，由 Claude 与用户决定调整版本、接入路径或修订范围。

### 13.3 故障验收矩阵

| 故障 | 必须证明 | 责任卡 |
|---|---|---|
| 杀 Mac App，netd 存活 | 交互和 headless 保持原执行身份 | 02、06a |
| 杀 netd | 能区分退出、存活和未知，不伪造恢复 | 02、03 |
| Scheduler 初始化失败 | Broker 与无关终端仍可用 | 02、05 |
| 杀 bridge | 受管敏感动作未被自动执行 | 01、01b、04 |
| 关闭 Hook listener | 不静默失去审批保证 | 04 |
| 重复 Hook | 同一动作只有一个待裁定项 | 04 |
| 同一 Session 两个并发工具 | 两项独立审批，互不清除 | 04、07 |
| 手机与 Mac 同时批准和拒绝 | 唯一回执，工具只接受一个有效决定 | 04、07 |
| 手机提交后 App 被杀 | 按原提交 ID 对账 | 07 |
| 服务端掉线 | 本机依 Q2 工作，恢复后状态收敛 | 04 |
| ACK 丢失 | 重投不产生第二次裁定 | 04 |
| 回执丢失 | 对账得到原终态 | 04 |
| Broker 重启后重放旧批准 | 新 Attempt 不接受旧决定 | 04 |
| 审批过期或撤销 | 不产生迟到允许 | 04 |
| 订阅连续超过 512 项 | 未决审批与终态均可恢复 | 02 |
| 快照中断、实例变化 | 不提交半份投影，不丢增量 | 02、06a |
| inbox 超过 64 项 | 持续分页完成，无需再次重连 | 04 |
| 服务端使用假时钟 | HTTP、WS 与补发过期结果一致 | 04 |
| 磁盘写入失败 | 不放行未持久化审批，不误杀其他终端 | 02、04 |
| Workspace 同路径重建 | 原授权无效 | 02、04 |
| 切换账号 | 原账号审批、配额和 Session 不可见 | 06、07 |
| SSH 等待审批时断开 | 按各模式恢复或安全结束 | 03 |
| 托管主机睡眠、断网、iPhone 强退 | 原进程可重新接管，身份正确 | 03 |
| 额度耗尽后重置 | 真实暂停与恢复 | 05 |
| 宿主启动成功后调度器崩溃 | 一个有效执行，无重复副作用 | 05 |
| 热升级时只有 headless 活跃 | 不误认为空闲，不无提示终止 | 02、05、06 |
| 旧 Swift、Windows、旧对端 | 按 P2-11 明确升级，无未授权副作用 | 02、03、06a |
| 终端回放、代次替换、控制权变化 | 不重复触发审批、输入和额度续跑 | 02、03、06 |

阶段 3 继承 `PLAN.md:416–433` 的跨阶段故障保证及 P2-08 的已通过用例。

### 13.4 测试命令与证据

开发中可按范围运行：

```sh
cd mesh
go vet ./...
go test ./...
go test -race ./agent/... ./connsvc/... ./netd/... ./server/...
```

```sh
swift test --package-path Packages/SSHMonKit
```

阶段正式门禁从仓库根目录运行：

```sh
./scripts/check-unwired-hooks.sh
./scripts/agent-smoke.sh
./scripts/test-all.sh
./scripts/test-all.sh --track mas
```

- 全量门禁只有 `PASS` 才算通过。
- `PARTIAL`、外部进程夹具或跳过真实进程用例不能作为完整验收。
- 不设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR` 进行正式验收。
- 所有结果引用实际 `.build/test-all/<时间戳>/summary.txt`。
- 真实 CLI、iPhone、Watch、SSH 和故障注入证据分别记录，不能由单元测试替代。

建议证据目录：

```text
docs/refactor/phase-3-evidence/
  p3-01-claude/
  p3-02-runtime/
  p3-04-approval/
  p3-06a-client/
  p3-07-approval-ui/
  p3-03-remote/
  p3-01b-engines/
  p3-05-quota-resume/
  p3-06-migration/
  p3-08-acceptance/
```

每张卡交付 `docs/refactor/cards/<卡号>.result.md`，含完成项、删除项、真实测试输出摘要、证据、未完成项和待裁定问题。

Claude 完成阶段报告 `docs/refactor/phase-3-report.md`，逐项列出源码提交、五引擎能力结论、真实设备验收、故障矩阵、删除检查和进入 P4 的条件。

---

## 附录 A · 本草案相对 PLAN 的偏离与理由

| 编号 | 偏离或补充 | 理由 |
|---|---|---|
| D1 | 提前引入 ExecutionAttempt、启动请求持久化和最小 SQLite schema。 | 审批、续跑、迟到结果和崩溃对账必须绑定实际执行身份。P4 不再迁移这些主键。 |
| D2 | 普通目录会话允许 `workspaceId` 为空。 | 兼容直接启动 CLI 的使用方式，正式 Workspace 仍符合 P4 的 worktree 定义。待 Q1。 |
| D3 | 审批路由目标统一为 `brokerNodeId`。 | PLAN §3.3 与 TASKS 下文使用「运行 Agent 的节点」，在零安装 SSH 模式下不存在对应节点身份。采用更新、更明确的 PLAN §3.0。 |
| D4 | 本机 Broker 在服务端不可达时允许本机决定。 | 避免断网令本机工作完全不可继续，仍使用同一 Broker 事务。待 Q2。 |
| D5 | 远端进程持续托管与远端独立审批分别声明。 | 仅 SSH 托管程序没有独立设备身份，不能自然取得手机审批能力。待 Q4。 |
| D6 | 无法保证审批失败关闭的 CLI 组合不开放无人值守运行。 | 保障用户批准和拒绝确实能约束实际执行。待 Q5。 |
| D7 | Agent 业务格式拟升级为 2.0，控制面保持 1.0。 | 新审批状态、身份、签名及事件恢复存在不兼容变化。沿用 P2-11 的版本分离原则。 |
| D8 | 增补 Send、CancelTurn、Reconcile 和幂等启动契约。 | 避免 P4 再次依赖当前选中终端，提前解决恢复、取消和进程重复启动竞态。 |
| D9 | Watch 首版建议使用配对通知镜像。 | 当前工程门禁明确禁止独立 watchOS 目标。仍要求实机完成支持范围内的审批。待 Q7。 |
| D10 | 锁屏高风险审批必须打开完整界面，跨设备原文按需读取。 | 通知不携带敏感命令，用户必须能在充分上下文中完成高风险决定。待 Q8、Q9。 |
| D11 | 将 P3-06 分出 P3-06a，配额与续跑移至四引擎扩展之后。 | 遵守 PLAN §3.0 的 Claude 纵向闭环顺序，同时控制在 9 张实现卡。 |
| D12 | 增加审批时延、重连对账、锁屏可靠性及日志保留指标。 | 将用户体验和恢复保证转化为可复测的验收条件。数值尚待冻结。 |

---

## 附录 B · 需 Claude 复核的不确定点

以下项目在冻结前需区分「接口已经决定」与「目标 CLI 是否实际具备能力」。不能通过修改能力声明消除真实限制。

### B1. Claude Code 2.1.337 的真实失败关闭能力

现有 Manifest 声明 `fail_open`。需要确认该版本的 `PreToolUse` 在交互、headless、命令桥和 HTTP hook 下，分别如何处理：

- bridge 被杀。
- listener 不可达。
- 超时、空回复、无效 JSON。
- 用户已有宽松权限配置。
- 同一动作随后又触发 PermissionRequest。

若任一路径无法保证阻止执行，需要明确该版本是否仍能承担 G1、G3 的强制受管目标。

### B2. 严格零安装 SSH 的真实可行性

`ReverseHookTunnel` 提供回传通道，不能在远端创建不存在的 bridge。

须复核 Claude 原生 HTTP hook 是否能满足严格零安装、安全拒绝和不修改用户配置三项要求。若必须临时上传可执行文件，需要明确是否仍符合产品承诺。

### B3. 五引擎恢复与配额来源是否足够

- Gemini 的索引式恢复是否能验证唯一对话身份。
- agy 的 `--settings` 是否支持所需 hook 隔离，`--conversation` 能否跨进程精确恢复。
- Codex 当前版本的 hook 失败行为是否要求改用 app-server。
- OpenCode 的命令行 JSON、HTTP SSE 与权限 API 是否可靠关联同一个执行。
- 各引擎是否提供可验证的账号级窗口及重置时间。

不具备权威来源时，产品是否接受额度未知、仅显示明确限流状态，需要与「五引擎一等支持」的验收范围一同确认。

### B4. Agent 业务格式升级与旧消费者

`mesh/proto/agent_protocol.go` 的现有状态枚举还被 Adapter、hook bridge、服务端和 Swift 多处引用。

Claude 应确认 v2 的迁移提交顺序、现有测试向量保留方式，以及未迁移 Windows 客户端的拒绝行为。

还应复核 `mesh/agent/transport/acp.go:119–134` 使用 Agent 版本作为默认客户端版本的现状，防止升级 Agent 业务格式意外修改厂商协议版本。

### B5. 远端认证入口与 cbridge 路由装配

P2-09 与 P2-02b-1a 在本文起草时尚有未合入内容。

冻结前须以最终 P2 契约确认：

- Agent 使用已认证 SSH 连接的引用形式。
- 首次需要材料时采用哪个现有获准认证入口。
- `SMConn_Connect` 挂载 Agent handler 的方式。
- 多条 SSE 如何统一进行握手失效和恢复。
- P2 原有 shell 替换策略如何在受管 Session 中阻止错误的自动重新启动。

### B6. 离线撤销与授权新鲜度

服务端完全不可达时，Broker 无法即时获知其他设备刚刚发生的撤销。

Claude 需确认 Q2 下的本机审批范围、跨设备授权有效期、离线授权收紧规则，以及失去新鲜授权信息后哪些动作必须等待恢复。不得承诺离线期间能够即时感知云端撤销。

### B7. Watch 与后台签名

现有 iOS 签名使用已注册的节点身份文件，见 `App/iOS/Cockpit/ApprovalDecisionSigner.swift:100–118`。

应通过真实设备验证锁屏、冷启动、系统后台执行限制、受保护数据不可读及 Watch 镜像通知返回路径。若镜像通知无法达到要求，再决定是否修订 Q7 和现有工程门禁。

### B8. 配额与调度持久化迁移

需要复核既有 `resume_scheduler` JSON、quota store 与 SQLite 的迁移方式，特别是旧 `ResumeCommand`、缺失 Attempt 身份、已有计划重放以及跨引擎交接内容。

旧状态无法安全确认时应保留为可检查的历史记录，不能自动执行。

### B9. M5 删除与 P4-01 交接

P4-00 执行前，Claude 必须复核 Agent transport、transcript、quota、审批签名、工作区授权和对应 Swift 模型已经从待删 M5 模块迁出。

P4 的 Decision Gate、TaskAttempt 和长期 Bot 复用本阶段的执行、事件和可靠投递能力，但不得把编排决策门直接解释为 CLI 工具审批。

### B10. 工期与验收环境

原 PLAN 的 3–4 周作为初始估算保留。P3 新增了跨崩溃启动对账、持久化审批、远端托管、真实设备和五引擎失败语义验证。

建议 G2 通过后根据实测工作量重新估算剩余工期。不得通过合并验收场景、降低真实进程要求或把未验证能力标为支持来维持原估算。

---

**冻结原则：先证明一个真实 Agent 能被正确启动、正确拦截、正确决定、正确恢复，再把同一契约扩展到五个引擎。所有用户可见的「已运行」「已批准」「已恢复」「已续跑」，都必须有对应的执行事实和可重建的持久化证据。**